"""Compare five offline speech read patterns on the pinned public paced replay."""

from __future__ import annotations

from collections import Counter
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import dataclass
import hashlib
from importlib.metadata import version
import json
import math
from numbers import Real
import os
from pathlib import Path
import platform
import re
import shutil
import stat
from statistics import median
import struct
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from product_quality import paced_report as paced
from speech_accuracy.prepare_sentences import PCM_SHA256, PCM_SIZE
from speech_accuracy.saved_sentences import decode_json, load_inventory, read_bounded
from speech_accuracy.score import InputError, PrivateArgumentParser, align, require, tokens

WORKER = Path(__file__).resolve().parents[1] / "audio_worker"
MODEL_NAME = "mlx-community/whisper-large-v3-mlx"
LOCK_SHA256 = "b1f63aa1023502223f90d11cb140bbd0ac2638b7ff984ca870dc606a6deb86ad"
PACKAGES = ("mlx-whisper", "mlx", "mlx-metal", "numpy", "tiktoken")
MIN_FREE = 20 * 1024**3
DRAFT_SIZE_LIMIT = 16 * 1024
MODEL_OUTPUT_WORD_LIMIT = 2048
RATE = paced.RATE
SEED = 0
# These sample ranges are the observed recording bounds, including capture
# packet rounding and the shorter final recording.
SHARED_WINDOWS = ((0, 240480), (160480, 400800), (320800, 561120), (481120, 721440),
                  (641440, 881760), (801760, 1042080), (962080, 1202400),
                  (1122400, 1362720), (1282720, 1523040))
WINDOWS = {
    "adjacent": (*SHARED_WINDOWS, (1443040, 1672319)),
    "room": (*SHARED_WINDOWS, (1443040, 1683360), (1603360, 1819519)),
}
DRAFT_ERRORS = {"adjacent": 35, "room": 22}
# Pin only the prefix through the first ordinary reading. Later automatic
# review may keep writing to the same log and is outside this experiment.
REPLAY_PREFIXES = {
    "adjacent": (119080, "f8d64d205a66bb740716485822a538558c3713cd3f8911035b93fa1f88287133"),
    "room": (123274, "6fa0039b142c6f5c93f2e39c2bfb50435d560db35f94614c2c615426ff15e3f0"),
}
DEFAULT_DRAFT = Path(__file__).resolve().with_name("public_windows_baseline.json")
DRAFT_SHA256 = "bf68e1c0a54a79751714977d0376cf50956c93801c0d6954c46c496607322cdc"
MODES = (
    "whole", "overlap_midpoint", "pair_midpoint", "nonoverlap_oldest", "nonoverlap_newest",
)


def file_bytes(path, limit, digest, category):
    data = read_bounded(path, limit)
    require(hashlib.sha256(data).hexdigest() == digest, category)
    return data


def load_pack(directory):
    """Load only the pinned PCM and its individually pinned reference text files."""
    data = file_bytes(directory / "holdout.bin", PCM_SIZE, PCM_SHA256, "pcm_digest")
    entries = load_inventory(directory / "holdout.json")
    clips, references, offset = [], [], 0
    for source, _, reference_sha, _, frames, word_count, record_sha in entries:
        end = offset + 4 + 2 * frames
        require(end <= len(data) and struct.unpack_from("<I", data, offset)[0] == frames
                and hashlib.sha256(data[offset:end]).hexdigest() == record_sha, "pcm_record")
        reference = file_bytes(directory / ("decoded-" + Path(source).name),
                               4096, reference_sha, "reference_digest")
        words = tokens(reference.decode("utf-8"))
        require(len(words) == word_count, "reference_word_count")
        references.append(words)
        clips.append(data[offset + 4:end])
        offset = end
    require(offset == len(data) and sum(map(len, references)) == paced.REFERENCE_WORDS, "reference_coverage")
    return clips, references


def audio_for(clips, spacing):
    silence = bytes(2 * paced.JOIN_FRAMES[spacing])
    pcm = bytes(2 * paced.LEADING_FRAMES) + silence.join(clips) + bytes(2 * paced.TRAILING_FRAMES)
    require(len(pcm) == 2 * WINDOWS[spacing][-1][1], "recording_coverage")
    return pcm


@dataclass(frozen=True)
class Accuracy:
    candidate_words: int
    substitutions: int
    deletions: int
    insertions: int
    chosen: set[int]
    definite: set[int]
    possible: set[int]

    def counts(self, reference_length):
        errors = self.substitutions + self.deletions + self.insertions
        return {"candidate_words": self.candidate_words, "matching_words": len(self.chosen),
                "substitutions": self.substitutions, "deletions": self.deletions,
                "insertions": self.insertions, "errors": errors, "word_error_rate": errors / reference_length}


def accuracy(reference, words):
    counts, matches = align(reference, words)
    definite, possible = paced.minimum_edit_matches(reference, words)
    return Accuracy(len(words), *(counts[edit] for edit in paced.EDITS), set(matches), definite, possible)


def position_mask(positions):
    return format(sum(1 << position for position in positions), "x")


def positions(mask, reference_length):
    require(isinstance(mask, str)
            and re.fullmatch(rf"0|[1-9a-f][0-9a-f]{{0,{(reference_length - 1) // 4}}}", mask),
            "draft_match_mask")
    bits = int(mask, 16)
    require(bits.bit_length() <= reference_length, "draft_match_mask")
    return {index for index in range(reference_length) if bits & 1 << index}


def draft_summary(value):
    return {"candidate_words": value.candidate_words, "substitutions": value.substitutions,
            "deletions": value.deletions, "insertions": value.insertions,
            "chosen": position_mask(value.chosen), "definite": position_mask(value.definite),
            "possible": position_mask(value.possible)}


def check_draft(payload, reference_length):
    """Validate the text-free receipt and its exact public replay scope."""
    require(reference_length == paced.REFERENCE_WORDS, "reference_word_count")
    obj = paced.fields(payload, {"version", "pcm_sha256", "cohorts"})
    require(type(obj["version"]) is int and obj["version"] == 1 and obj["pcm_sha256"] == PCM_SHA256,
            "draft_pack")
    cohorts = paced.fields(obj["cohorts"], set(WINDOWS))
    drafts = {}
    for spacing, windows in WINDOWS.items():
        item = paced.fields(cohorts[spacing], {"windows", "draft"})
        supplied = item["windows"]
        require(isinstance(supplied, list) and len(supplied) == len(windows)
                and tuple(paced.sample_range(value, windows[-1][1]) for value in supplied) == windows,
                "draft_windows")
        raw = paced.fields(item["draft"], {"candidate_words", *paced.EDITS, "chosen", "definite", "possible"})
        counts = [paced.integer(raw[name], most=MODEL_OUTPUT_WORD_LIMIT)
                  for name in ("candidate_words", *paced.EDITS)]
        matches = [positions(raw[name], reference_length) for name in ("chosen", "definite", "possible")]
        draft = Accuracy(*counts, *matches)
        correct = len(draft.chosen)
        require(draft.definite <= draft.chosen <= draft.possible
                and correct + draft.substitutions + draft.deletions == reference_length
                and correct + draft.substitutions + draft.insertions == draft.candidate_words
                and draft.counts(reference_length)["errors"] == DRAFT_ERRORS[spacing], "draft_baseline")
        drafts[spacing] = draft
    return drafts


def replay_prefix(path, spacing):
    length, digest = REPLAY_PREFIXES[spacing]

    def open_regular(name, flags):
        return os.open(name, flags | os.O_NONBLOCK | os.O_NOFOLLOW)

    with open(path, "rb", buffering=0, opener=open_regular) as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode), "regular_file")
        data = stream.read(length)
    require(len(data) == length and hashlib.sha256(data).hexdigest() == digest, "replay_digest")
    return data


def load_draft(path, reference_length):
    data = file_bytes(path, DRAFT_SIZE_LIMIT, DRAFT_SHA256, "draft_digest")
    return check_draft(decode_json(data), reference_length)


def draft_from_replay(path, spacing, reference):
    data = replay_prefix(path, spacing)
    records = paced.replay_records(data)
    handoff = paced.wire(records["PRESENTATION_INPUT"][0])
    require(handoff["spacing"] == spacing and len(records["SEQUENCE"]) == 1, "replay_spacing")
    sequence = paced.SEQUENCE.fullmatch(records["SEQUENCE"][0])
    require(sequence is not None and int(sequence[1]) == len(records["PUBLIC"]), "sequence_receipt_count")
    snapshot_bytes = "".join("PACED_PUBLIC " + value + "\n" for value in records["PUBLIC"]).encode("utf-8")
    require(sequence[2] == hashlib.sha256(snapshot_bytes).hexdigest() == handoff["sequenceSHA256"],
            "sequence_digest")
    windows = WINDOWS[spacing]
    limit = windows[-1][1]
    saved = [paced.Span.from_wire(paced.wire(value), limit) for value in records["SAVED"]]
    recordings, _, _ = paced.validate_recordings(handoff["rows"], saved, limit)
    require([record["fileSamples"] for record in recordings] == [list(window) for window in windows],
            "replay_window_bounds")
    require(len(records["REVIEW"]) == 1, "replay_draft_scope")
    reading, _ = paced.review_reading(records["REVIEW"][0], "draft", sequence[2], len(windows))
    words = [word for _, text, _ in reading for word in tokens(text)]
    return {"windows": [list(window) for window in windows], "draft": draft_summary(accuracy(reference, words))}


def draft_bytes(replays, reference):
    obj = {"version": 1, "pcm_sha256": PCM_SHA256, "cohorts": {
        spacing: draft_from_replay(replays / f"{spacing}151.log", spacing, reference) for spacing in WINDOWS
    }}
    check_draft(obj, len(reference))
    return (json.dumps(obj, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


def free_reserve(paths):
    free = min(shutil.disk_usage(path).free for path in paths)
    require(free >= MIN_FREE, "free_space_below_20_gib")
    return free


def file_sha(path):
    with path.open("rb") as stream:
        result = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
        return result.hexdigest()


def checked_model():
    """Check the project lock, runtime versions and local model before model import."""
    lock = decode_json(file_bytes(WORKER / "runtime-lock.json", 128 * 1024, LOCK_SHA256, "runtime_lock_digest"))
    pins = decode_json(file_bytes(WORKER / "runtime-pins.json", 16 * 1024,
                                  lock["modelPinsSHA256"], "model_pins_digest"))
    require(platform.python_version() == lock["python"], "python_version")
    require(all(version(name) == lock["packages"][name]["version"] for name in PACKAGES), "package_version")
    pin = pins["models"][MODEL_NAME]
    model = Path.home() / ".cache/huggingface/hub" / ("models--" + MODEL_NAME.replace("/", "--")) / "snapshots" / pin["revision"]
    require(model.is_dir(), "model_files")
    entries = {path.name: path for path in model.iterdir()}
    metadata = entries.keys() - pin["files"].keys()
    require(pin["files"].keys() <= entries.keys()
            and metadata <= {"README.md", ".gitattributes"}
            and all(entries[name].is_file() for name in metadata), "model_files")
    for name, digest in pin["files"].items():
        path = model / name
        require(path.is_file() and file_sha(path) == digest, "model_digest")
    return model, pin["revision"]


@dataclass(frozen=True)
class Read:
    start: int
    end: int
    keep_start: int
    keep_end: int


def read_plan(windows, mode):
    require(mode in MODES, "read_mode")
    if mode == "whole":
        start, end = windows[0][0], windows[-1][1]
        return (Read(start, end, start, end),)
    if mode in ("nonoverlap_oldest", "nonoverlap_newest"):
        cuts = [windows[0][0], *(end if mode == "nonoverlap_oldest" else next_start
                                for (_, end), (next_start, _) in zip(windows, windows[1:])), windows[-1][1]]
        return tuple(Read(start, end, start, end) for start, end in zip(cuts, cuts[1:]))
    group_size = 2 if mode == "pair_midpoint" else 1
    groups = [(windows[i][0], windows[min(i + group_size, len(windows)) - 1][1])
              for i in range(0, len(windows), group_size)]
    cuts = [groups[0][0], *((end + start) // 2 for (_, end), (start, _) in zip(groups, groups[1:])),
            groups[-1][1]]
    return tuple(Read(start, end, keep_start, keep_end)
                 for (start, end), keep_start, keep_end in zip(groups, cuts, cuts[1:]))


def observation(value, read):
    """Retain word centres in the assigned interval and count timing exclusions."""
    text = value.get("text")
    rows = value.get("segments")
    require(isinstance(text, str) and len(text) <= 32_768 and isinstance(rows, list)
            and len(rows) <= MODEL_OUTPUT_WORD_LIMIT, "model_output")
    candidate = tokens(text)
    require(len(candidate) <= MODEL_OUTPUT_WORD_LIMIT, "model_output_words")
    timed_tokens, centres = [], []
    invalid, words = 0, 0
    previous = (0, 0)
    for segment in rows:
        if not isinstance(segment, dict):
            raise InputError("model_segments")
        timing = segment.get("words", [])
        require(isinstance(timing, list) and words + len(timing) <= MODEL_OUTPUT_WORD_LIMIT, "model_timing_rows")
        words += len(timing)
        for word in timing:
            require(isinstance(word, dict) and isinstance(word.get("word"), str)
                    and len(word["word"]) <= 256, "model_timing_word")
            term = tokens(word["word"])
            start, end = word.get("start"), word.get("end")
            # Match the worker's in-process MLX boundary. Timings may be
            # NumPy scalars. Wire-format receipts still require JSON numbers.
            start, end = (float(t) if isinstance(t, Real) and not isinstance(t, bool) else math.nan
                          for t in (start, end))
            valid = (math.isfinite(start) and math.isfinite(end)
                     and previous[0] <= start < end <= (read.end - read.start) / RATE
                     and previous[1] <= end)
            centre = read.start + (round(start * RATE) + round(end * RATE)) / 2 if valid else None
            if valid:
                previous = start, end
            elif term:
                invalid += 1
            timed_tokens.extend(term)
            centres.extend([centre] * len(term))
            require(len(timed_tokens) <= MODEL_OUTPUT_WORD_LIMIT, "model_timing_tokens")
    trimmed = (read.start, read.end) != (read.keep_start, read.keep_end)
    identical = candidate == timed_tokens
    # An edit alignment can choose either instance of a repeated timed word,
    # potentially changing the side of a seam. A trimmed score requires exact
    # positional correspondence between the two model outputs.
    matched = len(candidate) if identical else len(align(candidate, timed_tokens)[1])
    kept = []
    outside = 0
    if trimmed and identical:
        for word, centre in zip(candidate, centres, strict=True):
            if centre is None:
                continue
            if read.keep_start <= centre < read.keep_end:
                kept.append(word)
            else:
                outside += 1
    diagnostics = {
        "invalid_word_timing_rows": invalid,
        "timed_tokens_with_invalid_spans": centres.count(None),
        "text_tokens_without_matching_timing_row": len(candidate) - matched,
        "unmatched_timing_tokens": len(timed_tokens) - matched,
        "reads_with_text_timing_mismatch": int(not identical),
        "unscorable_trimmed_reads": int(trimmed and not identical),
        "tokens_outside_kept_overlap_interval": outside,
    }
    if not trimmed:
        return candidate, diagnostics
    return (kept if identical else None), diagnostics


def warm_up(audio, decode, guard):
    """Load and exercise the model before any paired wall-time comparison."""
    start, end = WINDOWS["adjacent"][0]
    guard()
    started = time.monotonic()
    value = decode(audio[start:end])
    elapsed = time.monotonic() - started
    observation(value, Read(start, end, start, end))
    return {"input_frames": end - start, "inference_wall_seconds": round(elapsed, 3)}


def run_mode(audio, plan, decode, guard):
    words, timings, wall_seconds = [], Counter(), []
    first_result = None
    eligible = 0
    for read in plan:
        guard()
        started = time.monotonic()
        result = decode(audio[read.start:read.end])
        elapsed = time.monotonic() - started
        reading, diagnostic = observation(result, read)
        wall_seconds.append(elapsed)
        eligible = max(eligible, read.end / RATE) + elapsed
        if reading and first_result is None:
            first_result = eligible
        if reading is not None:
            words.extend(reading)
        timings.update(diagnostic)
    scorable = timings["unscorable_trimmed_reads"] == 0
    return (words if scorable else None), {
        "timing_diagnostics": dict(timings),
        "inference_wall_seconds": {
            "calls": len(plan), "first": round(wall_seconds[0], 3), "total": round(sum(wall_seconds), 3),
            "median": round(median(wall_seconds), 3), "max": round(max(wall_seconds), 3),
        },
        "serial_paced_model_seconds": {
            "audio_required_before_first_read": round(plan[0].end / RATE, 3),
            "first_nonempty_result": round(first_result, 3) if scorable and first_result is not None else None,
            "last_result": round(eligible, 3),
        },
    }


def missing_runs(value, clip_sizes):
    def summarize(present):
        lengths = []
        run = 0
        for index in range(sum(clip_sizes)):
            if index not in present:
                run += 1
            elif run:
                lengths.append(run)
                run = 0
        if run:
            lengths.append(run)
        offset = 0
        clips_missing = 0
        for size in clip_sizes:
            clips_missing += not any(index in present for index in range(offset, offset + size))
            offset += size
        return {"longest_unmatched_words": max(lengths, default=0),
                "runs_of_3_or_more": sum(length >= 3 for length in lengths),
                "entire_reference_clips_unmatched": clips_missing}

    return {"selected_alignment": summarize(value.chosen), "definitely_unmatched": summarize(value.possible)}


def paired_positions(draft, candidate):
    losses = len(draft.chosen - candidate.chosen)
    gains = len(candidate.chosen - draft.chosen)
    definite_losses = len(draft.definite - candidate.possible)
    definite_gains = len(candidate.definite - draft.possible)
    return {"definite_gains": definite_gains, "definite_losses": definite_losses,
            "alignment_dependent_gains": gains - definite_gains,
            "alignment_dependent_losses": losses - definite_losses}


def score_cohort(reference_clips, draft, candidates, measurements):
    reference = [word for clip in reference_clips for word in clip]
    clip_sizes = list(map(len, reference_clips))
    scores = {"draft": {**draft.counts(len(reference)), "missing_runs": missing_runs(draft, clip_sizes)}}
    for mode, words in candidates.items():
        if words is None:
            scores[mode] = {"accuracy_status": "unscorable_timed_text_mismatch", **measurements[mode]}
            continue
        candidate = accuracy(reference, words)
        counts = candidate.counts(len(reference))
        scores[mode] = {**counts, **measurements.get(mode, {}),
                        "paired_reference_positions": {"draft": paired_positions(draft, candidate)},
                        "error_delta_vs_draft": counts["errors"] - scores["draft"]["errors"],
                        "missing_runs": missing_runs(candidate, clip_sizes)}
    return scores


def _validate_word_mapping(proposal, inputs):
    """Every word must seek to exactly the PCM accepted by the full-file checks."""
    sources, pcm = {}, {}
    for item in inputs:
        pcm[item.job.identifier] = (item.job.start_sample, item.pcm)
        cursor = 0
        for span in item.job.media:
            key = (span.media_id, span.sha256)
            require(key not in sources, "ambiguous_playback")
            sources[key] = (item.job.identifier, cursor, span.offset, item.pcm[2*cursor:2*(cursor + span.count)])
            cursor += span.count
    for entry in proposal.words:
        start, data = pcm[entry.job_id]
        lo, hi = entry.word.start - start, entry.word.end - start
        require(0 <= lo < hi <= len(data) // 2, "playback_bounds")
        cursor = lo
        for part in entry.parts:
            source = sources.get((part.media_id, part.sha256))
            require(source is not None and source[0] == entry.job_id, "wrong_media")
            _, position, offset, segment = source
            begin = part.offset - offset
            require(0 <= begin < begin+part.count <= len(segment) // 2 and position + begin == cursor,
                    "media_bounds")
            require(segment[2*begin:2*(begin+part.count)] == data[2*cursor:2*(cursor+part.count)], "playback_mismatch")
            cursor += part.count
        require(cursor == hi, "playback_coverage")


def compare_joins(inputs, decode, guard):
    """One call per pair, feeding the same unedited response to both methods."""
    from audio_worker.contract import JobError
    from product_quality.word_join import Read as WorkerRead, assemble

    midpoint, captures, seconds = [], [], []
    diagnostics = Counter()
    failures = 0
    for item in inputs:
        guard()
        started = time.monotonic()
        value = decode(item.pcm)
        seconds.append(time.monotonic() - started)
        start = item.job.start_sample
        plan = Read(start, start+item.job.sample_count, item.keep_start, item.keep_end)
        middle, counts = observation(value, plan)
        diagnostics.update(counts)
        if middle is None:
            failures += 1
        else:
            midpoint.extend(middle)
        captures.append(WorkerRead(item.job, item.pcm, item.keep_start, item.keep_end, value))
    audit = {"unscorable_reads": failures, "timing_diagnostics": dict(diagnostics)}
    shared = {"calls_shared_with_midpoint": len(inputs), "inference_seconds": round(sum(seconds), 4)}
    # An unsupported join is a failed comparison. Never discard a difficult
    # window and silently score a shorter list as the candidate.
    guard()
    started = time.monotonic()
    try:
        proposal = assemble(captures)
    except JobError as error:
        if str(error) not in ("unproven_word_join", "unproven_word_placement"):
            raise
        return {"pair_midpoint": None if failures else midpoint, "timed_join": None}, {
            "pair_midpoint": audit,
            "timed_join": {**shared, "accuracy_status": str(error),
                           "join_seconds": round(time.monotonic() - started, 6)},
        }
    join_seconds = time.monotonic() - started
    _validate_word_mapping(proposal, inputs)
    require(not failures, "word_token_agreement")
    words = [token for entry in proposal.words for token in tokens(entry.word.text)]
    require(len(words) <= MODEL_OUTPUT_WORD_LIMIT * len(inputs), "join_word_limit")
    return {"pair_midpoint": None if failures else midpoint, "timed_join": words}, {
        "pair_midpoint": audit,
        "timed_join": {**shared, "join_seconds": round(join_seconds, 6),
                       "words_with_verified_source_ranges": len(proposal.words),
                       "disputed_edge_labels": proposal.disputed_edge_labels,
                       "uncertain_time_matches": proposal.uncertain_time_matches,
                       "boundaries_fully_accounted_for": proposal.boundaries_fully_accounted_for,
                       "words_crossing_media": sum(len(entry.parts) > 1 for entry in proposal.words),
                       "unplaced_labels_in_context": proposal.unplaced_in_context,
                       "joins": dict(Counter(entry.kind for entry in proposal.seams))},
    }


def _decoder(model):
    import mlx.core as mx
    import mlx_whisper

    def decode(samples):
        mx.random.seed(SEED)
        return mlx_whisper.transcribe(
            samples, path_or_hf_repo=str(model), language=None, task="transcribe",
            verbose=None, word_timestamps=True, condition_on_previous_text=False,
            hallucination_silence_threshold=2.0,
        )
    return decode


def run(pack_dir, draft_path, *, aac_root=None, receipt_sha256=None):
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                      DO_NOT_TRACK="1")
    paths = (Path(tempfile.gettempdir()), pack_dir, draft_path.parent, Path.home())
    minimum_free = free_reserve(paths)
    model, revision = checked_model()
    clips, reference_clips = load_pack(pack_dir)
    reference = [word for clip in reference_clips for word in clip]
    drafts = load_draft(draft_path, len(reference))

    def guard():
        nonlocal minimum_free
        minimum_free = min(minimum_free, free_reserve(paths))

    # Keep third-party diagnostics out of the aggregate CLI output.
    with open(os.devnull, "w", encoding="utf-8") as quiet, redirect_stdout(quiet), redirect_stderr(quiet):
        import numpy as np

        decode = _decoder(model)
        if aac_root is not None:
            from product_quality.public_aac import load_aac
            ffmpeg = shutil.which("ffmpeg")
            require(ffmpeg is not None, "aac_decoder")
            decoder_hash = file_sha(Path(ffmpeg))
            with tempfile.TemporaryDirectory() as scratch:
                material = load_aac(aac_root, receipt_sha256, ffmpeg, Path(scratch), guard)

            def vector(data):
                return np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768

            warmup = warm_up(vector(material["adjacent"][0].pcm), decode, guard)
            cohorts = {}
            for spacing in WINDOWS:
                candidates, measurements = compare_joins(material[spacing], lambda data: decode(vector(data)), guard)
                cohorts[spacing] = score_cohort(reference_clips, drafts[spacing], candidates, measurements)
            guard()
            require(file_sha(Path(ffmpeg)) == decoder_hash, "decoder_changed")
            return {"reference_words_per_cohort": len(reference), "model_revision": revision,
                    "ffmpeg_sha256": decoder_hash, "automatic_promotion": False,
                    "minimum_observed_free_bytes": minimum_free, "random_seed_per_read": SEED,
                    "scope": "public_aac_asr_only", "aac_receipt": receipt_sha256,
                    "model_warmup": warmup, "cohorts": cohorts}

        audio = {spacing: np.frombuffer(audio_for(clips, spacing), dtype="<i2").astype(np.float32) / 32768
                 for spacing in WINDOWS}
        warmup = warm_up(audio["adjacent"], decode, guard)
        cohorts = {}
        for spacing, windows in WINDOWS.items():
            candidates, measurements = {}, {}
            for mode in MODES:
                plan = read_plan(windows, mode)
                candidates[mode], measurements[mode] = run_mode(audio[spacing], plan, decode, guard)
            cohorts[spacing] = score_cohort(reference_clips, drafts[spacing], candidates, measurements)
    guard()
    return {"reference_words_per_cohort": len(reference), "model_revision": revision,
            "minimum_observed_free_bytes": minimum_free, "random_seed_per_read": SEED,
            "model_warmup": warmup, "cohorts": cohorts}


def main(argv=None):
    parser = PrivateArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("export-draft", "score", "score-aac"):
        sub = commands.add_parser(command, allow_abbrev=False)
        sub.add_argument("--pack-dir", type=Path, required=True)
        sub.add_argument("--draft", type=Path, required=command == "export-draft", default=DEFAULT_DRAFT)
        if command == "score-aac":
            sub.add_argument("--aac-root", type=Path, required=True)
            sub.add_argument("--receipt-sha256", required=True)
        if command == "export-draft":
            sub.add_argument("--replay-dir", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "export-draft":
            free_reserve((args.pack_dir, args.draft.parent, args.replay_dir))
            _, clips = load_pack(args.pack_dir)
            data = draft_bytes(args.replay_dir, [word for clip in clips for word in clip])
            require(hashlib.sha256(data).hexdigest() == DRAFT_SHA256, "draft_digest")
            with os.fdopen(os.open(args.draft, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as stream:
                stream.write(data)
            report = {"exported": True, "cohorts": len(WINDOWS)}
        elif args.command == "score-aac":
            report = run(args.pack_dir, args.draft, aac_root=args.aac_root, receipt_sha256=args.receipt_sha256)
        else:
            report = run(args.pack_dir, args.draft)
        print(json.dumps(report, indent=2, allow_nan=False))
        if args.command == "score-aac" and any(
            "accuracy_status" in scores["timed_join"] for scores in report["cohorts"].values()
        ):
            return 3
        return 0
    except InputError as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
    except (ImportError, OSError, RuntimeError, ValueError, TypeError, KeyError, IndexError,
            RecursionError, OverflowError, struct.error):
        print('{"error":"benchmark_input_or_runtime_unavailable"}', file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
