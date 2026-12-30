"""Score the public paced replay and its matching dashboard projection."""

from __future__ import annotations

import base64
from collections import defaultdict
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import re
import struct
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from speech_accuracy.prepare_sentences import PCM_SHA256, PCM_SIZE
from speech_accuracy.saved_sentences import (
    EDITS, XCTEST_INTERRUPTION, XCTEST_STAMP, XCTEST_SUMMARY, XCTEST_TIME,
    decode_json, load_inventory, read_bounded,
)
from speech_accuracy.score import InputError, PrivateArgumentParser, align, require, tokens

RATE = 16_000
REFERENCE_WORDS = 218
JOIN_FRAMES = {"adjacent": 0, "room": 6_400}
MARKER = re.compile(r"PACED_([A-Z_]+) ")
PROOF = re.compile(r"indexed=([0-9]+) verified=([0-9]+) recovery=([0-9]+) covered=([0-9]+)")
ROW_COUNTS = re.compile(r"([0-9]+) PENDING ([0-9]+)")
SHA256 = re.compile(r"[0-9a-f]{64}")
SEQUENCE = re.compile(rf"([1-9][0-9]{{0,3}}) ({SHA256.pattern})")
START_OF_LOG_LINE = re.compile(r"^\[\d{4}-\d\d-\d\dT[^\]]+\]")
OPTIONAL_PASSAGE = {"rowID", "trace", "originalRecordingWording", "earlierDraftEnding"}
REPLAY_TEST = ("AppTests", "PublicStreamReplayTests", "testPublicContinuousStream")
PRESENTATION_TEST = ("RetraceTests", "PublicStreamPresentationTests", "testPublicConversationPresentation")
FIXTURE_LIMIT = 16
REPLAY_LIMIT = 8 * 1024 * 1024
WIRE_LIMIT = 64_000


def load_reference(inventory, pcm):
    pack = read_bounded(pcm, PCM_SIZE)
    require(len(pack) == PCM_SIZE and hashlib.sha256(pack).hexdigest() == PCM_SHA256, "pcm_digest")
    words = []
    offset = 0
    samples = 0
    rows = load_inventory(inventory)
    for name, _, reference_sha, _, frames, word_count, record_sha in rows:
        reference = read_bounded(inventory.parent / ("decoded-" + Path(name).name), 4096)
        require(hashlib.sha256(reference).hexdigest() == reference_sha, "reference_digest")
        clip_words = tokens(reference.decode("utf-8"))
        require(len(clip_words) == word_count, "reference_word_count")
        words.extend(clip_words)
        end = offset + 4 + 2 * frames
        require(end <= len(pack) and struct.unpack_from("<I", pack, offset)[0] == frames
                and hashlib.sha256(pack[offset:end]).hexdigest() == record_sha, "pcm_record")
        samples += frames
        offset = end
    require(offset == len(pack) and len(words) == REFERENCE_WORDS, "reference_coverage")
    totals = {spacing: samples + 6_400 + (len(rows) - 1) * join + 48_000
              for spacing, join in JOIN_FRAMES.items()}
    return words, totals


def wire_bytes(payload):
    require(0 < len(payload) <= WIRE_LIMIT, "receipt_size")
    return base64.b64decode(payload, validate=True)


def wire(payload):
    return decode_json(wire_bytes(payload))


def fields(obj, required, optional=frozenset()):
    require(isinstance(obj, dict) and required <= obj.keys() <= required | optional, "receipt_fields")
    return obj


def integer(value, *, least=0, most=2**63 - 1):
    require(type(value) is int and least <= value <= most, "receipt_integer")
    return value


def sample_range(value, limit):
    require(isinstance(value, list) and len(value) == 2, "sample_range")
    start = integer(value[0], most=limit)
    return start, integer(value[1], least=start + 1, most=limit)


def non_overlapping(ranges):
    return all(a[1] <= b[0] for a, b in zip(ranges, ranges[1:]))


def word_text(value):
    require(isinstance(value, str) and 0 < len(value.encode("utf-8")) <= 4096
            and bool(tokens(value)), "receipt_text")
    return value


@dataclass(frozen=True)
class Span:
    start: int
    end: int
    text: str

    @classmethod
    def from_wire(cls, value, limit):
        obj = fields(value, {"start", "end", "text"})
        start, end = sample_range([obj["start"], obj["end"]], limit)
        return cls(start, end, word_text(obj["text"]))


def reconstruct_live(changes, limit):
    require(2 <= len(changes) <= 2048, "snapshot_count")
    archived = []
    previous = []
    seen = 0
    for index, change in enumerate(changes):
        fields(change, {"seenFrames", "spans"})
        seen = integer(change["seenFrames"], least=seen + 1, most=limit + 10 * RATE)
        spans = change["spans"]
        require(isinstance(spans, list) and len(spans) <= FIXTURE_LIMIT, "snapshot_spans")
        require(bool(spans) == (index > 0), "snapshot_baseline")
        current = [Span.from_wire(span, min(limit, seen)) for span in spans]
        require(non_overlapping([(span.start, span.end) for span in current]), "snapshot_overlap")
        if index > 1:
            require(current != previous, "snapshot_order")
            archived.extend(span for span in previous if span.end <= current[0].start)
        if archived:
            require(archived[-1].end <= current[0].start, "evicted_span_overlap")
        previous = current
    return archived + previous, previous


def replay_records(log):
    records = defaultdict(list)
    positions = defaultdict(list)
    allowed = {"PUBLIC", "SAVED", "PRESENTATION_INPUT", "METRICS", "DELAY_NS", "ROWS", "PROOF"}
    allowed.add("SEQUENCE")
    metrics_prefix = None
    for index, line in enumerate(log.decode("utf-8").splitlines()):
        stripped = line.lstrip()
        require(not re.search(r"\*\* TEST FAILED|^Test (?:Suite|Case) .* (?:failed|skipped)\b", stripped),
                "test_failure")
        if stripped.startswith("Executed "):
            require(re.match(r"Executed 1 test, with 0 failures \(0 unexpected\)", stripped) is not None,
                    "test_failure")
        if stripped.startswith("RETRACE_XCTEST_EXIT"):
            require(stripped == "RETRACE_XCTEST_EXIT status=0", "test_failure")
        if metrics_prefix is not None and not line.startswith(("PACED_PUBLIC ", "PACED_SEQUENCE ")):
            require("PACED_" not in line, "replay_marker")
            restored = metrics_prefix + line
            require(isinstance(decode_json(restored.encode("utf-8")), dict), "replay_metrics")
            records["METRICS"].append(restored)
            metrics_prefix = None
            continue
        if "PACED_" not in line:
            continue
        matches = list(MARKER.finditer(line))
        require(bool(matches) and len(matches) <= 2, "replay_marker")
        match = matches[-1]
        spliced_metrics = len(matches) == 2
        if spliced_metrics:
            prefix = matches[0]
            require(prefix.start() == 0 and prefix[1] == "METRICS" and match[1] == "PUBLIC"
                    and not records["METRICS"] and not records["PUBLIC"], "replay_marker")
            metrics_prefix = line[prefix.end():match.start()]
        label = match[1]
        # The replay writes its snapshot block directly to stdout. In a combined
        # capture its first line can share a timestamped prefix or split the
        # metrics JSON, whose remaining bytes follow the entire snapshot block.
        require(label in allowed and (match.start() == 0 or spliced_metrics or
                (label == "PUBLIC" and not records["PUBLIC"] and START_OF_LOG_LINE.match(line))),
                "replay_marker")
        records[label].append(line[match.end():])
        positions[label].append(index)
    require(metrics_prefix is None, "replay_metrics")
    require(all(len(records[label]) == 1 for label in allowed - {"PUBLIC", "SAVED", "SEQUENCE"}),
            "replay_receipt_count")
    require(bool(records["PUBLIC"]) and bool(records["SAVED"]), "replay_receipt_count")
    if positions["SEQUENCE"]:
        require(positions["SEQUENCE"] == [positions["PUBLIC"][-1] + 1]
                and positions["SEQUENCE"][0] < positions["ROWS"][0], "sequence_receipt_order")
    require(positions["PUBLIC"][-1] < positions["ROWS"][0] < positions["SAVED"][0]
            <= positions["SAVED"][-1] < positions["PROOF"][0] < positions["PRESENTATION_INPUT"][0],
            "replay_receipt_order")
    return records


@dataclass(frozen=True)
class DraftWindow:
    start: int
    grant: int
    words: tuple[str, ...]


@dataclass(frozen=True)
class SavedRow:
    text: str
    windows: tuple[DraftWindow, ...] = ()


def draft_windows(text, ranges, lengths, grant):
    data = text.encode("utf-8")
    offset = 0
    output = []
    for index, ((start, _), length) in enumerate(zip(ranges, lengths)):
        end = offset + integer(length, least=1, most=4096)
        require(end <= len(data), "excerpt_text_lengths")
        fragment = word_text(data[offset:end].decode("utf-8"))
        output.append(DraftWindow(start, grant, tuple(fragment.split())))
        offset = end
        if index + 1 < len(ranges):
            require(data[offset:offset + 1] == b" ", "excerpt_text_lengths")
            offset += 1
    require(offset == len(data), "excerpt_text_lengths")
    return tuple(output)


def validate_recordings(rows, saved, limit):
    require(isinstance(rows, list) and 1 <= len(rows) <= FIXTURE_LIMIT, "recording_count")
    recordings = []
    cleaned = {}
    saved_rows = {}
    clock = None
    for row in rows:
        fields(row, {"id", "text", "startTime", "endTime", "createdAt", "path", "status", "original"},
               {"excerpt", "qualityFlags"})
        row_id = integer(row["id"], least=1)
        require(row_id not in saved_rows and row["status"] == "pending", "recording_identity")
        original = fields(row["original"],
                          {"recordingGeneration", "continuityID", "startSample", "sampleCount",
                           "sampleRate", "approximateOrigin"})
        origin = [original[k] for k in ("recordingGeneration", "continuityID", "approximateOrigin")]
        require(original["sampleRate"] == RATE and (clock is None or origin == clock), "recording_clock")
        clock = origin
        lo = integer(original["startSample"], most=limit - 1)
        hi = lo + integer(original["sampleCount"], least=1, most=limit - lo)
        excerpt = row.get("excerpt")
        require(isinstance(row["text"], str), "receipt_text")
        saved_rows[row_id] = SavedRow(row["text"])
        windows = []
        if excerpt is None:
            require(not row["text"].strip(), "missing_excerpt")
        else:
            fields(excerpt, {"samples", "windows", "lengths", "grant"})
            grant = integer(excerpt["grant"])
            text = word_text(row["text"])
            start, end = sample_range(excerpt["samples"], hi)
            windows = excerpt["windows"]
            lengths = excerpt["lengths"]
            require(isinstance(windows, list) and 0 < len(windows) <= FIXTURE_LIMIT
                    and isinstance(lengths, list) and len(lengths) == len(windows), "excerpt_windows")
            ranges = [sample_range(window, end) for window in windows]
            require(lo <= start == ranges[0][0] and ranges[-1][1] == end
                    and non_overlapping(ranges), "excerpt_coverage")
            saved_rows[row_id] = SavedRow(text, draft_windows(text, ranges, lengths, grant))
            cleaned[row_id] = Span(start, end, text)
        recordings.append({"rowID": row_id, "fileSamples": [lo, hi], "recognisedWindows": windows})
    recordings.sort(key=lambda row: row["fileSamples"][0])
    covered = 0
    for row in recordings:
        lo, hi = row["fileSamples"]
        require(lo <= covered < hi, "recording_coverage")
        covered = hi
    require(covered == limit and list(saved) == [cleaned[row["rowID"]] for row in recordings
            if row["rowID"] in cleaned], "saved_receipt_mismatch")
    return recordings, saved_rows, clock


def validate_preview(preview, final, clock, limit):
    require(isinstance(preview, list) and len(preview) == len(final), "preview_count")
    by_trace = {}
    for item, span in zip(preview, final):
        fields(item, {"span", "source", "final"}, {"trace", "tap", "grant"})
        require(span == Span.from_wire(item["span"], limit) and type(item["final"]) is bool,
                "preview_snapshot_mismatch")
        source = fields(item["source"],
                        {"recordingGeneration", "continuityID", "startSample", "sampleCount",
                         "sampleRate", "approximateOrigin"})
        origin = [source[k] for k in ("recordingGeneration", "continuityID", "approximateOrigin")]
        require(source["sampleRate"] == RATE and origin == clock, "preview_clock")
        if "trace" in item:
            trace = item["trace"]
            require(isinstance(trace, str) and trace not in by_trace, "preview_trace")
            by_trace[trace] = span.text
    return by_trace


def equivalent_words(words):
    # Mirror the reader's comparison of a growing input. Keep minus signs,
    # percentages and spelling intact, and ignore closing prose marks.
    return tuple((word.rstrip(".,;:?!…") or word).lower() for word in words)


def omitted_fragment_proven(saved_rows, row_id, start, end, *, earlier_ending):
    windows = saved_rows[row_id].windows
    others = [window for other_id, other in saved_rows.items() if other_id != row_id
              for window in other.windows]
    offset = 0
    for window in windows:
        lo = max(0, start - offset)
        hi = min(len(window.words), end - offset)
        if lo < hi:
            omitted = equivalent_words(window.words[lo:hi])
            allow_old_end = earlier_ending and offset + hi == end and len(omitted) > 1
            eligible = [equivalent_words(other.words[lo:hi]) for other in others
                        if other.start == window.start and other.grant == window.grant
                        and len(other.words) >= hi]
            if not any(candidate == omitted or (allow_old_end and candidate[:-1] == omitted[:-1])
                       for candidate in eligible):
                return False
        offset += len(window.words)
    return end <= offset


def validate_saved_passage(passage, text, row_id, saved_rows, *, legacy_unlinked):
    require(row_id is not None, "passage_saved_text")
    original = saved_rows[row_id].text.strip()
    if "originalRecordingWording" not in passage:
        require(text == original and "earlierDraftEnding" not in passage, "passage_saved_text")
        return 0
    require(passage["originalRecordingWording"] == original, "passage_saved_text")
    original_words, visible = original.split(), text.split()
    earlier_ending = "earlierDraftEnding" in passage
    if earlier_ending:
        require(passage["earlierDraftEnding"] == original_words[-1], "earlier_draft_ending")
    trims = [(start, start + len(visible)) for start in range(len(original_words) - len(visible) + 1)
             if original_words[start:start + len(visible)] == visible]
    require(bool(trims), "passage_fabricated_wording")
    for lo, hi in trims:
        if earlier_ending and hi == len(original_words):
            continue
        prefix_proven = omitted_fragment_proven(saved_rows, row_id, 0, lo, earlier_ending=False)
        if not prefix_proven:
            continue
        raw_end = len(original_words)
        if omitted_fragment_proven(saved_rows, row_id, hi, raw_end, earlier_ending=earlier_ending):
            return 0
        if legacy_unlinked and not earlier_ending and omitted_fragment_proven(
                saved_rows, row_id, hi, raw_end, earlier_ending=True):
            # Legacy projections can hide the earlier final word of a proven
            # shared input. Preserve the original score and count the omission.
            return 1
    raise InputError("passage_unproven_trim")


@dataclass(frozen=True)
class ProjectedReading:
    texts: list[str]
    earlier_endings: int
    hidden_endings: int


def passage_texts(passages, saved_rows, preview, *, live_allowed, legacy_unlinked=False):
    require(isinstance(passages, list) and 0 < len(passages) <= 2 * FIXTURE_LIMIT, "passage_count")
    result = []
    seen_rows = set()
    seen_live_traces = set()
    earlier_endings = 0
    hidden_endings = 0
    for passage in passages:
        fields(passage, {"live", "text", "alternatives"}, OPTIONAL_PASSAGE)
        text = word_text(passage["text"])
        row_id = passage.get("rowID")
        live = passage["live"]
        require(type(live) is bool and (live_allowed or not live), "passage_source")
        if row_id is not None:
            row_id = integer(row_id, least=1)
            require(row_id in saved_rows and row_id not in seen_rows and bool(saved_rows[row_id].text.strip()),
                    "passage_recording")
            seen_rows.add(row_id)
        if live:
            trace = passage.get("trace")
            require(isinstance(trace, str) and trace in preview and trace not in seen_live_traces
                    and preview[trace].strip() == text and "earlierDraftEnding" not in passage,
                    "passage_preview")
            seen_live_traces.add(trace)
        else:
            hidden_endings += validate_saved_passage(passage, text, row_id, saved_rows,
                                                      legacy_unlinked=legacy_unlinked)
            earlier_endings += "earlierDraftEnding" in passage
        alternatives = passage["alternatives"]
        require(isinstance(alternatives, list) and len(alternatives) <= FIXTURE_LIMIT, "passage_alternatives")
        for alternative in alternatives:
            fields(alternative, {"text"}, {"otherEnding", "rowID"})
            alternative_text = word_text(alternative["text"])
            if "rowID" in alternative:
                alternative_id = integer(alternative["rowID"], least=1)
                require(alternative_id in saved_rows and saved_rows[alternative_id].text.strip() == alternative_text,
                        "alternative_recording")
            if "otherEnding" in alternative:
                word_text(alternative["otherEnding"])
        result.append(text)
    return ProjectedReading(result, earlier_endings, hidden_endings)


def presentation_receipt(presentation):
    lines = presentation.decode("utf-8").splitlines()
    require(len(lines) == 1 and lines[0].startswith("PACED_PRESENTATION "), "presentation_receipt")
    view = wire(lines[0].removeprefix("PACED_PRESENTATION "))
    return fields(view, {"spacing", "recordings", "history", "liveAndHistory", "unverifiedOverlapCandidates"},
                  {"inputSHA256"})


def verify_linkage(records, handoff, handoff_bytes, view):
    sequence = records.get("SEQUENCE", [])
    present = (bool(sequence), "sequenceSHA256" in handoff, "inputSHA256" in view)
    if not any(present):
        return "legacy_unlinked"
    require(all(present) and len(sequence) == 1, "receipt_linkage_incomplete")
    receipt = SEQUENCE.fullmatch(sequence[0])
    snapshots = records["PUBLIC"]
    require(receipt is not None and int(receipt[1]) == len(snapshots), "sequence_receipt_count")
    digest = hashlib.sha256()
    for payload in snapshots:
        digest.update(("PACED_PUBLIC " + payload + "\n").encode("utf-8"))
    require(receipt[2] == digest.hexdigest() == handoff["sequenceSHA256"], "sequence_digest")
    require(hashlib.sha256(handoff_bytes).hexdigest() == view["inputSHA256"], "presentation_input_digest")
    return "verified"


def verify_xctest(stderr, test):
    module, suite, method = test
    lines = stderr.decode("utf-8").splitlines()
    records = []
    exits = []
    for index, line in enumerate(lines):
        stripped = line.lstrip(" \t")
        require(not XCTEST_INTERRUPTION.match(stripped), "xctest_interrupted")
        if stripped.startswith(("Test Suite ", "Test Case ", "Executed ")):
            records.append(stripped)
        if stripped.startswith("PACED_EXIT"):
            exits.append((index, line))
    require(exits == [(len(lines) - 1, "PACED_EXIT 0")], "xctest_exit")
    bundle = "RetracePackageTests.xctest"
    suites = ("Selected tests", bundle, suite)
    case = re.escape(f"-[{module}.{suite} {method}]")
    expected = (
        *(rf"Test Suite '{re.escape(name)}' started at {XCTEST_STAMP}\." for name in suites),
        rf"Test Case '{case}' started\.",
        rf"Test Case '{case}' passed \({XCTEST_TIME} seconds\)\.",
        *(pattern for name in reversed(suites)
          for pattern in (rf"Test Suite '{re.escape(name)}' passed at {XCTEST_STAMP}\.", XCTEST_SUMMARY)),
    )
    require(len(records) == len(expected)
            and all(re.fullmatch(pattern, record) for pattern, record in zip(expected, records)), "xctest_result")


def verify_test_receipts(linkage, replay_stderr, presentation_stderr):
    if replay_stderr is None and presentation_stderr is None:
        require(linkage == "legacy_unlinked", "xctest_receipts_required")
        return
    require(replay_stderr is not None and presentation_stderr is not None, "xctest_receipts_required")
    verify_xctest(read_bounded(replay_stderr, REPLAY_LIMIT), REPLAY_TEST)
    verify_xctest(read_bounded(presentation_stderr, REPLAY_LIMIT), PRESENTATION_TEST)


def projection(view, *, spacing, recordings, saved_rows, preview, limit, legacy_unlinked):
    require(view["spacing"] == spacing and view["recordings"] == recordings, "presentation_recordings")
    overlaps = view["unverifiedOverlapCandidates"]
    require(isinstance(overlaps, list) and len(overlaps) <= FIXTURE_LIMIT**2, "presentation_overlaps")
    for overlap in overlaps:
        fields(overlap, {"earlierRowID", "laterRowID", "samples", "words"})
        earlier = integer(overlap["earlierRowID"], least=1)
        later = integer(overlap["laterRowID"], least=1)
        require(earlier != later and earlier in saved_rows and later in saved_rows, "overlap_recordings")
        sample_range(overlap["samples"], limit)
        require(isinstance(overlap["words"], list), "overlap_words")
        for word in overlap["words"]:
            word_text(word)
    return {
        "history": passage_texts(view["history"], saved_rows, preview, live_allowed=False,
                                 legacy_unlinked=legacy_unlinked),
        "live_and_history": passage_texts(view["liveAndHistory"], saved_rows, preview, live_allowed=True,
                                          legacy_unlinked=legacy_unlinked),
    }


def score_layers(reference, layers):
    scores = {}
    matches = {}
    for key, texts in layers.items():
        candidate = [word for text in texts for word in tokens(text)]
        counts, alignment = align(reference, candidate)
        errors = sum(counts[edit] for edit in EDITS)
        scores[key] = {
            "candidate_words": len(candidate),
            "matching_words": counts["correct"],
            **{edit: counts[edit] for edit in EDITS},
            "errors": errors,
            "word_error_rate": errors / len(reference),
        }
        matches[key] = set(alignment)
    for key in ("raw_saved", "history", "live_and_history"):
        scores[key]["correct_live_words_lost"] = len(matches["live"] - matches[key])
    return scores


def evaluate(inventory, pcm, replay_log, presentation, *, replay_stderr=None, presentation_stderr=None):
    reference, totals = load_reference(inventory, pcm)
    records = replay_records(read_bounded(replay_log, REPLAY_LIMIT))
    handoff_bytes = wire_bytes(records["PRESENTATION_INPUT"][0])
    handoff = decode_json(handoff_bytes)
    fields(handoff, {"spacing", "storeID", "start", "end", "rows", "preview"}, {"sequenceSHA256"})
    view = presentation_receipt(read_bounded(presentation, WIRE_LIMIT + 32))
    linkage = verify_linkage(records, handoff, handoff_bytes, view)
    verify_test_receipts(linkage, replay_stderr, presentation_stderr)
    spacing = handoff["spacing"]
    require(isinstance(spacing, str) and spacing in totals, "spacing")
    limit = totals[spacing]
    for value in (handoff["start"], handoff["end"]):
        require(type(value) in (int, float) and math.isfinite(value), "replay_interval")
    require(abs(handoff["end"] - handoff["start"] - (limit / RATE + 2)) < 0.001, "replay_interval")
    saved = [Span.from_wire(wire(payload), limit) for payload in records["SAVED"]]
    count = ROW_COUNTS.fullmatch(records["ROWS"][0])
    proof = PROOF.fullmatch(records["PROOF"][0])
    require(count is not None and proof is not None, "replay_completion")
    rows, pending = map(int, count.groups())
    indexed, verified, originals, covered = map(int, proof.groups())
    require(rows == pending == verified and 1 <= rows <= FIXTURE_LIMIT and
            0 <= originals <= rows and indexed == len(saved) and covered == limit, "replay_completion")
    delay = records["DELAY_NS"][0]
    require(re.fullmatch(r"[0-9]{1,20}", delay) is not None, "replay_delay")
    metrics = decode_json(records["METRICS"][0].encode("utf-8"))
    require(isinstance(metrics, dict), "replay_metrics")
    submitted = integer(metrics.get("submittedResults"), least=1)
    completed = integer(metrics.get("inferenceCompleted"), least=submitted)
    integer(metrics.get("inferenceStarted"), least=completed)
    live, final = reconstruct_live([wire(payload) for payload in records["PUBLIC"]], limit)
    recordings, saved_rows, clock = validate_recordings(handoff["rows"], saved, limit)
    require(rows == len(recordings), "recording_count")
    preview = validate_preview(handoff["preview"], final, clock, limit)
    projected = projection(view, spacing=spacing, recordings=recordings, saved_rows=saved_rows,
                           preview=preview, limit=limit, legacy_unlinked=linkage == "legacy_unlinked")
    layers = {
        "live": [span.text for span in live],
        "raw_saved": [span.text for span in saved],
        **{name: reading.texts for name, reading in projected.items()},
    }
    scores = score_layers(reference, layers)
    for name, reading in projected.items():
        scores[name]["visible_earlier_draft_endings"] = reading.earlier_endings
        scores[name]["hidden_earlier_draft_endings"] = reading.hidden_endings
    return {
        "spacing": spacing,
        "receipt_linkage": linkage,
        "reference_words": len(reference),
        "layers": scores,
    }


def main():
    parser = PrivateArgumentParser(description=__doc__, allow_abbrev=False)
    for name in ("inventory", "pcm", "replay-log", "presentation"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--replay-stderr", type=Path)
    parser.add_argument("--presentation-stderr", type=Path)
    args = parser.parse_args()
    try:
        report = evaluate(args.inventory, args.pcm, args.replay_log, args.presentation,
                          replay_stderr=args.replay_stderr, presentation_stderr=args.presentation_stderr)
    except InputError as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 2
    except (OSError, ValueError, TypeError, KeyError, RecursionError, OverflowError, struct.error):
        print('{"error":"unreadable_input"}', file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
