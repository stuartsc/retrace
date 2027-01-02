"""Measure offline read patterns on the pinned 23-clip public VCTK replay."""

from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
from dataclasses import dataclass
import hashlib
import json
import math
import os
import re
from pathlib import Path
import shutil
import struct
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from product_quality import paced_report as paced, public_windows as windows
from product_quality.public_aac import SECOND_ROOM_WINDOWS as BOUNDS, load_second_aac
from speech_accuracy.public_passes import SAMPLE_COUNTS
from speech_accuracy.saved_sentences import decode_json
from speech_accuracy.score import InputError, PrivateArgumentParser, require, tokens

SOURCE = Path(__file__).resolve().parents[3] / "au20261229"
INVENTORY_SHA256 = "62bca2c6a68b7f7a352cc6dffdb7a31ebf1c38963c342d1b1fe673fa254e3125"
DRAFT = Path(__file__).resolve().with_name("public_second_pack_baseline.json")
DRAFT_SHA256 = "fceca254bec00d3663f2c42c00115a4cb6d58eecb9915078a9d1f950dcb7ad16"
REPLAY = SOURCE.with_name("paced261") / "replay.log"
REPLAY_SIZE = 202_292
REPLAY_SHA256 = "246612b60527d61cb5e9ea0939d4cee861d10858beb0393b3099c22c971e4b54"
REFERENCE_SET = "vctk-23"
SPACING = "room"
RECORDINGS = len(BOUNDS)
FRAMES = BOUNDS[-1][1]
TIMING_MODES = {"overlap_midpoint", "pair_midpoint"}


@dataclass(frozen=True)
class Draft:
    bounds: tuple[tuple[int, int], ...]
    accuracy: windows.Accuracy


def load_pack():
    """Load the fixed companion inventory and its selected public clips."""
    require(SOURCE.is_dir() and SOURCE.resolve() == SOURCE, "public_pack_directory")
    inventory = decode_json(windows.file_bytes(SOURCE / "inventory.json", 16 * 1024,
                                               INVENTORY_SHA256, "public_inventory_digest"))
    count = paced.ADDITIONAL_REFERENCE_CLIPS
    entries = inventory[:count]
    rows = [[name, text, frames] for (_, _, text, name, _), frames in
            zip(entries, SAMPLE_COUNTS[:count], strict=True)]
    reference_data = json.dumps(rows).encode("utf-8")
    require(len(reference_data) == paced.ADDITIONAL_REFERENCE_SIZE
            and hashlib.sha256(reference_data).hexdigest() == paced.ADDITIONAL_REFERENCE_SHA256,
            "reference_digest")

    clips = []
    packed = hashlib.sha256()
    packed_size = 0
    for (_, _, _, name, digest), frames in zip(entries, SAMPLE_COUNTS[:count], strict=True):
        raw = windows.file_bytes(SOURCE / name, 4 * frames, digest, "public_clip_digest")
        require(len(raw) == 4 * frames, "public_clip_frames")
        pcm = bytearray(2 * frames)
        for index, (sample,) in enumerate(struct.iter_unpack("<f", raw)):
            require(math.isfinite(sample), "public_clip_sample")
            struct.pack_into("<h", pcm, 2 * index, max(-32768, min(32767, round(sample * 32768))))
        packed.update(struct.pack("<I", frames))
        packed.update(pcm)
        packed_size += 4 + len(pcm)
        clips.append(pcm)
    require(packed_size == paced.ADDITIONAL_PCM_SIZE and packed.hexdigest() == paced.ADDITIONAL_PCM_SHA256,
            "pcm_digest")
    pcm = bytes(2 * paced.LEADING_FRAMES) + bytes(2 * paced.JOIN_FRAMES[SPACING]).join(clips)
    pcm += bytes(2 * paced.TRAILING_FRAMES)
    references = tuple(tuple(tokens(text)) for _, text, _ in rows)
    require(len(pcm) == 2 * FRAMES and all(references)
            and sum(map(len, references)) == paced.ADDITIONAL_REFERENCE_WORDS, "reference_coverage")
    return pcm, references


def load_draft():
    payload = decode_json(windows.file_bytes(DRAFT, windows.DRAFT_SIZE_LIMIT, DRAFT_SHA256, "draft_digest"))
    fields = paced.fields(payload, {"version", "reference_set", "spacing", "pcm_sha256",
                                    "reference_sha256", "windows", "draft"})
    require(type(fields["version"]) is int and fields["version"] == 1
            and fields["reference_set"] == REFERENCE_SET and fields["spacing"] == SPACING
            and fields["pcm_sha256"] == paced.ADDITIONAL_PCM_SHA256
            and fields["reference_sha256"] == paced.ADDITIONAL_REFERENCE_SHA256, "draft_pack")
    supplied = fields["windows"]
    require(isinstance(supplied, list) and len(supplied) == RECORDINGS, "draft_windows")
    bounds = tuple(paced.sample_range(item, FRAMES) for item in supplied)
    require(bounds == BOUNDS, "draft_windows")

    raw = paced.fields(fields["draft"], {"candidate_words", *paced.EDITS, "chosen", "definite", "possible"})
    total = paced.ADDITIONAL_REFERENCE_WORDS
    counts = [paced.integer(raw[key], most=windows.MODEL_OUTPUT_WORD_LIMIT)
              for key in ("candidate_words", *paced.EDITS)]
    positions = [windows.positions(raw[key], total) for key in ("chosen", "definite", "possible")]
    accuracy = windows.Accuracy(*counts, *positions)
    correct = len(accuracy.chosen)
    require(accuracy.definite <= accuracy.chosen <= accuracy.possible
            and correct + accuracy.substitutions + accuracy.deletions == total
            and correct + accuracy.substitutions + accuracy.insertions == accuracy.candidate_words,
            "draft_baseline")
    return Draft(bounds, accuracy)


def verify_draft(reference_clips, draft):
    """Recompute the text-free baseline from the pinned ordinary replay reading."""
    require(REPLAY.parent.resolve() == REPLAY.parent, "public_replay_directory")
    data = windows.file_bytes(REPLAY, REPLAY_SIZE, REPLAY_SHA256, "replay_digest")
    records = paced.replay_records(data)
    handoff = paced.wire(records["PRESENTATION_INPUT"][0])
    require(handoff["spacing"] == SPACING and handoff["pcmSHA256"] == paced.ADDITIONAL_PCM_SHA256,
            "replay_pack")
    require(len(records["SEQUENCE"]) == 1, "replay_sequence")
    sequence = paced.SEQUENCE.fullmatch(records["SEQUENCE"][0])
    snapshots = "".join("PACED_PUBLIC " + value + "\n" for value in records["PUBLIC"]).encode("utf-8")
    require(sequence is not None and int(sequence[1]) == len(records["PUBLIC"])
            and sequence[2] == hashlib.sha256(snapshots).hexdigest() == handoff["sequenceSHA256"],
            "replay_sequence")

    saved = [paced.Span.from_wire(paced.wire(value), FRAMES) for value in records["SAVED"]]
    recordings, _, _ = paced.validate_recordings(handoff["rows"], saved, FRAMES)
    require(tuple(tuple(record["fileSamples"]) for record in recordings) == draft.bounds, "replay_windows")
    readings, _ = paced.review_reading(records["REVIEW"][0], "draft", sequence[2], len(recordings))
    reference = [word for clip in reference_clips for word in clip]
    candidate = [word for _, text, _ in readings for word in tokens(text)]
    require(windows.accuracy(reference, candidate) == draft.accuracy, "replay_draft")


def score_candidates(reference_clips, draft, candidates):
    """Score in-memory outputs from verified public PCM or admitted AAC."""
    require(set(candidates) <= {*windows.MODES, "timed_join"}, "read_mode")
    reference = [word for clip in reference_clips for word in clip]
    total = len(reference)
    clip_sizes = tuple(map(len, reference_clips))
    accuracy = {"draft": draft}
    report = {mode: {"accuracy_status": "unscorable"} for mode, words in candidates.items() if words is None}
    for mode, words in candidates.items():
        if words is not None:
            accuracy[mode] = windows.accuracy(reference, words)
    for mode, reading in accuracy.items():
        scores = reading.counts(total)
        scores["missing_runs"] = windows.missing_runs(reading, clip_sizes)
        if mode != "draft":
            comparisons = ("draft", "pair_midpoint") if mode != "pair_midpoint" else ("draft",)
            scores["paired_reference_positions"] = {
                base: {**windows.paired_positions(accuracy[base], reading),
                       "error_delta": scores["errors"] - accuracy[base].counts(total)["errors"]}
                for base in comparisons if base in accuracy
            }
        report[mode] = scores
    return report


def measure_candidate(audio, bounds, mode, decode, guard):
    plan = windows.read_plan(bounds, mode)
    words, measurements = windows.run_mode(audio, plan, decode, guard)
    if words is None:
        measurements["accuracy_status"] = "unscorable_timed_text_mismatch"
    elif mode in TIMING_MODES and measurements["timing_diagnostics"]["timed_tokens_with_invalid_spans"]:
        words = None
        measurements["accuracy_status"] = "unscorable_invalid_word_timing"
        measurements["serial_paced_model_seconds"]["first_nonempty_result"] = None
    return words, measurements


def compare_validated_aac(inputs, bounds, decode, guard):
    """Reuse each admitted PCM result for both midpoint and native timed join."""
    plan = windows.read_plan(bounds, "pair_midpoint")
    require(len(inputs) == len(plan), "aac_pair_coverage")
    for item, read in zip(inputs, plan, strict=True):
        require((item.job.start_sample, item.job.sample_count) == (read.start, read.end - read.start)
                and (item.keep_start, item.keep_end) == (read.keep_start, read.keep_end)
                and len(item.pcm) == 2 * item.job.sample_count, "aac_pair_bounds")
    candidates, measurements = windows.compare_joins(inputs, decode, guard)
    middle = measurements["pair_midpoint"]
    diagnostics = middle["timing_diagnostics"]
    if diagnostics["unscorable_trimmed_reads"]:
        middle["accuracy_status"] = "unscorable_timed_text_mismatch"
    elif diagnostics["timed_tokens_with_invalid_spans"]:
        candidates["pair_midpoint"] = None
        middle["accuracy_status"] = "unscorable_invalid_word_timing"
    return candidates, measurements


def run(*, aac_root=None, aac_receipt_sha256=None):
    require((aac_root is None) == (aac_receipt_sha256 is None), "aac_arguments")
    require(aac_root is None or (aac_receipt_sha256 != "0" * 64 and re.fullmatch("[0-9a-f]{64}", aac_receipt_sha256)),
            "aac_receipt_digest")
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                      DO_NOT_TRACK="1")
    paths = (SOURCE, Path(tempfile.gettempdir()), DRAFT.parent, Path.home())
    if aac_root is not None:
        paths += (aac_root,)
    minimum_free = windows.free_reserve(paths)

    def guard():
        nonlocal minimum_free
        minimum_free = min(minimum_free, windows.free_reserve(paths))

    pcm, reference = load_pack()
    draft = load_draft()
    model, revision = windows.checked_model()
    paths += (model,)
    guard()
    candidates, measurements = {}, {}
    scope = {"scope": "public_pcm_asr_only"}
    with open(os.devnull, "w", encoding="utf-8") as quiet, redirect_stdout(quiet), redirect_stderr(quiet):
        import numpy as np

        def vector(data):
            return np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768

        decode = windows._decoder(model)
        if aac_root is None:
            audio = vector(pcm)
            start, end = draft.bounds[0]
            _, warmup = windows.run_mode(audio, (windows.Read(start, end, start, end),), decode, guard)
            for mode in windows.MODES:
                candidates[mode], measurements[mode] = measure_candidate(audio, draft.bounds, mode, decode, guard)
        else:
            ffmpeg = shutil.which("ffmpeg")
            require(ffmpeg is not None, "aac_decoder")
            decoder_hash = windows.file_sha(Path(ffmpeg))
            with tempfile.TemporaryDirectory() as scratch:
                inputs = load_second_aac(aac_root, aac_receipt_sha256, ffmpeg, Path(scratch), guard)
                require(windows.file_sha(Path(ffmpeg)) == decoder_hash, "decoder_changed")
            samples = vector(inputs[0].pcm)
            start, end = 0, len(samples)
            _, warmup = windows.run_mode(samples, (windows.Read(start, end, start, end),), decode, guard)
            candidates, measurements = compare_validated_aac(inputs, draft.bounds,
                                                               lambda data: decode(vector(data)), guard)
            scope = {"scope": "public_aac_asr_only", "aac_receipt_sha256": aac_receipt_sha256,
                     "ffmpeg_sha256": decoder_hash}

    scores = score_candidates(reference, draft.accuracy, candidates)
    for mode, measurement in measurements.items():
        scores[mode].update(measurement)
    guard()
    return {**scope, "reference_set": REFERENCE_SET, "spacing": SPACING,
            "reference_words": sum(map(len, reference)), "reference_clips": len(reference),
            "model_revision": revision, "random_seed_per_read": windows.SEED,
            "minimum_observed_free_bytes": minimum_free, "automatic_promotion": False,
            "model_warmup": {"input_frames": end - start,
                             "inference_wall_seconds": warmup["inference_wall_seconds"]["total"]},
            "modes": scores}


def main(argv=None):
    parser = PrivateArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("verify-draft", allow_abbrev=False)
    score = commands.add_parser("score", allow_abbrev=False)
    score.add_argument("--aac-root", type=Path)
    score.add_argument("--aac-receipt-sha256")
    args = parser.parse_args(argv)
    try:
        if args.command == "verify-draft":
            windows.free_reserve((SOURCE, REPLAY.parent, DRAFT.parent))
            _, reference = load_pack()
            verify_draft(reference, load_draft())
            report = {"draft_verified": True, "reference_set": REFERENCE_SET,
                      "reference_words": sum(map(len, reference)), "recordings": RECORDINGS}
            status = 0
        else:
            report = run(aac_root=args.aac_root, aac_receipt_sha256=args.aac_receipt_sha256)
            status = 3 if any("accuracy_status" in score for score in report["modes"].values()) else 0
        print(json.dumps(report, indent=2, allow_nan=False))
        return status
    except InputError as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
    except (ImportError, OSError, RuntimeError, ValueError, TypeError, KeyError, IndexError,
            AttributeError, RecursionError, OverflowError, struct.error):
        print('{"error":"benchmark_input_or_runtime_unavailable"}', file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
