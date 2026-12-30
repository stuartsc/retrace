"""Score complete saved-sentence progression on the fixed public holdout23 clips."""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from speech_accuracy.score import InputError, NEGATIONS, align, require, tokens, unique_fields


INVENTORY_SHA256 = "ce9f2d41246bf1f00c34cf11148be1edf3b94431094b14ad8ff2d42ff2b7ed6c"
CLIPS = 24
STAGES = (1, 2, 3)
COUNTS = ("attempts", "kept", "refined", "skipped", "failed", "deferred", "modelCalls")
RESULT_FIELDS = {"index", "stage", "words", "aacSHA256", *COUNTS}
PREVIEW_FIELDS = {"index", "samples", "text"}
EDITS = ("substitutions", "deletions", "insertions")
SHA256 = re.compile(r"[0-9a-f]{64}")
REPLAY_LOG_LIMIT = 8 * 1024 * 1024
REPLAY_CASE = "-[RetraceTests.RecordedSentenceReplayTests testOrdinarySavedSentenceThroughAutomaticReview]"
PREVIEW_CASE = "-[RetraceTests.RecordedSentenceReplayTests testSavedPreviewThroughAutomaticReview]"
REPLAY_CLASS = "RecordedSentenceReplayTests"
XCTEST_TIME = r"[0-9]+(?:\.[0-9]+)?"
XCTEST_STAMP = r"[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+"
XCTEST_SUMMARY = rf"Executed 1 test, with 0 failures \(0 unexpected\) in {XCTEST_TIME} \({XCTEST_TIME}\) seconds"
XCTEST_INTERRUPTION = re.compile(
    r"^(?:PUBLIC_REQUESTS |◇ Test run started|[✔✘] Test run with |\*\* TEST FAILED|"
    r"\*\*\* (?:Terminating app|Program crashed|Signal [0-9])|error: Exited with unexpected signal|"
    r"(?:[^:]+: )?(?i:abort trap|aborted|segmentation fault|illegal instruction|killed|"
    r"trace/bpt trap|test crashed|test aborted)(?:[\s:(.]|$))"
)


def read_bounded(path, limit):
    with open(path, "rb", opener=lambda p, flags: os.open(p, flags | os.O_NONBLOCK | os.O_NOFOLLOW)) as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode), "regular_file")
        data = stream.read(limit + 1)
    require(len(data) <= limit, "input_size")
    return data


def validate_replay_log(log, results_sha256, *, preview_sha256=None):
    """Require a single passing Darwin XCTest trace bound to these exact result bytes."""
    records, previews, replay, projection, exits = [], [], [], [], []
    lines = log.decode("utf-8").removesuffix("\n").split("\n")
    for position, line in enumerate(lines):
        line = line.removesuffix("\r")
        stripped = line.lstrip(" \t")
        require(not XCTEST_INTERRUPTION.match(stripped), "replay_interrupted")
        if stripped.startswith(("Test Suite ", "Test Case ", "Executed ")):
            records.append(stripped)
            require(len(records) <= 11, "replay_xctest")
        elif stripped.startswith("PREVIEW_INPUT"):
            previews.append((position, len(records), line))
        elif stripped.startswith("SAVED_REPLAY"):
            replay.append((position, len(records), line))
        elif stripped.startswith("CONVERSATION_PROJECTION"):
            projection.append((position, len(records), line))
        elif stripped.startswith("RETRACE_XCTEST_EXIT"):
            exits.append((position, line))

    require(len(records) == 11, "replay_xctest")
    bundle = re.fullmatch(r"Test Suite '([A-Za-z0-9_.-]+\.xctest)' started at " + XCTEST_STAMP + r"\.",
                          records[1])
    require(bundle is not None, "replay_xctest")
    outer, inner = "Selected tests", re.escape(bundle[1])
    case = re.escape(PREVIEW_CASE if preview_sha256 is not None else REPLAY_CASE)
    expected = (
        *(rf"Test Suite '{suite}' started at {XCTEST_STAMP}\." for suite in (outer, inner, REPLAY_CLASS)),
        rf"Test Case '{case}' started\.",
        rf"Test Case '{case}' passed \({XCTEST_TIME} seconds\)\.",
        *(pattern for suite in (REPLAY_CLASS, inner, outer)
          for pattern in (rf"Test Suite '{suite}' passed at {XCTEST_STAMP}\.", XCTEST_SUMMARY)),
    )
    require(all(re.fullmatch(pattern, record) for pattern, record in zip(expected, records)), "replay_xctest")

    # Standard output may flush after XCTest prints the final suite summary.
    stage_count = CLIPS * (len(STAGES) + (preview_sha256 is not None))
    require(len(replay) == 1 and replay[0][1] >= 4
            and replay[0][2] == f"SAVED_REPLAY stages={stage_count} awaiting=0", "replay_completion")
    require(len(projection) == 1 and projection[0][1] >= 4, "replay_projection")
    receipt = re.fullmatch(rf"CONVERSATION_PROJECTION stages={stage_count} sha256=({SHA256.pattern})",
                           projection[0][2])
    require(receipt is not None, "replay_projection")
    require(receipt[1] == results_sha256, "replay_results_digest")
    require(exits == [(len(lines) - 1, "RETRACE_XCTEST_EXIT status=0")], "replay_exit")
    summary = {"xctest_passed": True, "stages": stage_count, "awaiting": 0}
    if preview_sha256 is None:
        require(not previews, "unexpected_preview")
    else:
        require(SHA256.fullmatch(preview_sha256) and len(previews) == 1 and previews[0][1] >= 4
                and previews[0][0] < replay[0][0] < projection[0][0], "replay_preview_order")
        require(previews[0][2] == f"PREVIEW_INPUT clips={CLIPS} sha256={preview_sha256}", "replay_preview_digest")
        summary["preview_input_sha256"] = preview_sha256
    return summary


def decode_json(data):
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique_fields)


def load_inventory(path):
    data = read_bounded(path, 64 * 1024)
    require(hashlib.sha256(data).hexdigest() == INVENTORY_SHA256, "inventory_digest")
    rows = decode_json(data)
    require(isinstance(rows, list) and len(rows) == CLIPS, "inventory_count")
    return rows


def load_references(path):
    references = []
    for text, audio, text_sha, audio_sha, _, word_count, _ in load_inventory(path):
        reference = read_bounded(path.parent / ("decoded-" + Path(text).name), 4096)
        require(hashlib.sha256(reference).hexdigest() == text_sha, "reference_digest")
        source = read_bounded(path.parent / ("decoded-" + Path(audio).name), 1024 * 1024)
        require(hashlib.sha256(source).hexdigest() == audio_sha, "audio_digest")
        words = tokens(reference.decode("utf-8"))
        require(bool(words) and len(words) == word_count, "reference_word_count")
        references.append(words)
    return references


def load_preview(path, expected_sha256, inventory):
    require(SHA256.fullmatch(expected_sha256), "preview_expected_digest")
    data = read_bounded(path, 1024 * 1024)
    require(hashlib.sha256(data).hexdigest() == expected_sha256, "preview_input_digest")
    rows = decode_json(data)
    require(isinstance(rows, list) and len(rows) == CLIPS, "preview_count")
    texts = []
    for index, (row, source) in enumerate(zip(rows, load_inventory(inventory))):
        require(isinstance(row, dict) and row.keys() == PREVIEW_FIELDS, "preview_fields")
        require(type(row["index"]) is int and row["index"] == index, "preview_position")
        samples = row["samples"]
        require(type(samples) is int and 1 <= samples <= 80_000 and samples == source[4], "preview_samples")
        text = row["text"]
        require(isinstance(text, str) and text == text.strip() and text.splitlines() == [text]
                and "\0" not in text, "preview_text")
        try:
            size = len(text.encode("utf-8"))
        except UnicodeError:
            raise InputError("preview_text") from None
        require(0 < size <= 4096, "preview_text")
        texts.append(text)
    return texts


def validate_results(rows, *, preview=None):
    stages = (0, *STAGES) if preview is not None else STAGES
    grid = [(index, stage) for index in range(CLIPS) for stage in stages]
    expected = set(grid)
    require(isinstance(rows, list) and len(rows) == len(expected), "result_count")
    results = {}
    for position, row in enumerate(rows):
        require(isinstance(row, dict) and row.keys() == RESULT_FIELDS, "result_fields")
        index, stage, words, digest = (row[key] for key in ("index", "stage", "words", "aacSHA256"))
        key = (index, stage)
        require(type(index) is int and type(stage) is int and key in expected, "result_position")
        require(key not in results, "result_duplicate")
        if preview is not None:
            require(key == grid[position], "result_order")
        require(isinstance(words, str) and len(words) <= 8192, "result_transcript")
        try:
            words.encode("utf-8")
        except UnicodeError:
            raise InputError("result_transcript") from None
        require(isinstance(digest, str) and SHA256.fullmatch(digest), "result_audio_digest")
        require(all(type(row[name]) is int and row[name] >= 0 for name in COUNTS), "result_counters")
        require(row["failed"] == row["deferred"] == 0, "unfinished_stage")
        require(row["modelCalls"] <= 4 and row["attempts"] <= 1, "result_limits")
        require(row["kept"] + row["skipped"] + row["refined"] == row["attempts"], "missing_outcome")
        if stage == 0:
            require(not any(row[name] for name in COUNTS), "preview_counters")
            require(bool(words) and words == preview[index], "preview_projection")
        elif stage == 1:
            require(row["attempts"] == 1 and not row["refined"], "first_attempt")
            require(row["modelCalls"] > 0, "first_reading")
        elif not row["attempts"]:
            require(not row["modelCalls"], "unattributed_call")
        results[key] = row

    unique_audio = set()
    for index in range(CLIPS):
        hashes = {results[index, stage]["aacSHA256"] for stage in stages}
        require(len(hashes) == 1, "result_audio_changed")
        unique_audio.update(hashes)
        if preview is not None and results[index, 1]["skipped"]:
            require(results[index, 1]["words"] == results[index, 0]["words"], "preview_not_preserved")
        for stage in STAGES[1:]:
            current = results[index, stage]
            previous_words = results[index, stage - 1]["words"]
            if not current["attempts"]:
                require(current["words"] == previous_words, "unattributed_update")
            elif preview is not None:
                if current["kept"]:
                    require(current["words"] == previous_words, "kept_words_changed")
                elif current["refined"]:
                    require(current["modelCalls"] > 0, "missing_refinement_call")
                else:
                    # Retirement can hide existing text. Count that loss,
                    # but never award new words to a skipped review.
                    require(current["words"] in ("", previous_words), "skipped_words_added")
    require(len(unique_audio) == CLIPS, "repeated_clip")
    return results


def alignment_costs(reference, words, edit):
    """Use the same minimum edits and exact-match tiebreak as score.align."""
    costs = [[j * edit for j in range(len(words) + 1)]]
    for i, ref in enumerate(reference, 1):
        previous, current = costs[-1], [i * edit]
        for j, word in enumerate(words):
            current.append(min(previous[j] + (-1 if ref == word else edit),
                               previous[j + 1] + edit, current[j] + edit))
        costs.append(current)
    return costs


@dataclass
class Measurement:
    counts: Counter
    errors: int
    matched_words: int
    certain: set[int]
    possible: set[int]


def measure(reference, words):
    """Match reference positions in all or any optimal in-order exact alignments."""
    words = tokens(words)
    counts, _ = align(reference, words)
    counts.update(empty_outputs=not words, first_word_mismatches=not words or words[0] != reference[0])
    n, m = len(reference), len(words)
    edit = min(n, m) + 1
    front = alignment_costs(reference, words, edit)
    back = alignment_costs(reference[::-1], words[::-1], edit)
    best = front[n][m]
    errors = sum(counts[name] for name in EDITS)
    require(best == edit * errors - counts["correct"], "alignment_mismatch")
    certain, possible = set(), set()
    for i, ref in enumerate(reference):
        # Inspect every optimal edge consuming this occurrence, so an ambiguous
        # repeated word cannot become a confident loss, recovery or negation.
        following = back[n - i - 1]
        if any(ref == word and front[i][j] - 1 + following[m - j - 1] == best for j, word in enumerate(words)):
            possible.add(i)
            can_delete = any(front[i][j] + edit + following[m - j] == best for j in range(m + 1))
            can_replace = any(ref != word and front[i][j] + edit + following[m - j - 1] == best
                              for j, word in enumerate(words))
            if not can_delete and not can_replace:
                certain.add(i)
    counts.update(unmatched_opening_words=0 not in possible)
    return Measurement(counts, errors, counts["correct"], certain, possible)


def negation_positions(reference):
    return {i for i, word in enumerate(reference) if word in NEGATIONS or word.endswith("n't")}


def compare(references, previous, current):
    totals = Counter()
    for reference, before, after in zip(references, previous, current):
        lost = before.certain - after.possible
        recovered = after.certain - before.possible
        negations = negation_positions(reference)
        totals.update(improved=after.errors < before.errors, worse=after.errors > before.errors,
                      equal=after.errors == before.errors, correct_words_lost=len(lost),
                      correct_words_recovered=len(recovered), correct_negations_lost=len(lost & negations),
                      correct_negations_recovered=len(recovered & negations),
                      aligned_word_count_decrease=max(0, before.matched_words - after.matched_words),
                      aligned_word_count_increase=max(0, after.matched_words - before.matched_words))
    return dict(totals)


def report(references, results):
    denominator = sum(map(len, references))
    negations = [negation_positions(reference) for reference in references]
    measurements, stages = {}, {}
    preview = (0, 0) in results
    for stage in ((0, *STAGES) if preview else STAGES):
        rows = [results[index, stage] for index in range(CLIPS)]
        measured = [measure(ref, row["words"]) for ref, row in zip(references, rows)]
        measurements[stage] = measured
        counts = Counter()
        for entry in measured:
            counts.update(entry.counts)
        edits = sum(entry.errors for entry in measured)
        stages[stage] = {
            **{name: counts[name] for name in ("correct", *EDITS, "empty_outputs",
                                               "first_word_mismatches", "unmatched_opening_words")},
            "edit_errors": edits,
            "wer_percent": round(100 * edits / denominator, 2),
            "certain_aligned_reference_words": sum(len(entry.certain) for entry in measured),
            "ambiguous_reference_words": sum(len(entry.possible - entry.certain) for entry in measured),
            "certain_negations": sum(len(entry.certain & mask) for entry, mask in zip(measured, negations)),
            "possible_negations": sum(len(entry.possible & mask) for entry, mask in zip(measured, negations)),
            "not_selected": sum(row["attempts"] == 0 for row in rows),
            "clips_with_inference": sum(row["modelCalls"] > 0 for row in rows),
            "counters": {name: sum(row[name] for row in rows) for name in COUNTS},
        }
    comparisons = ((1, 2), (2, 3), (1, 3))
    if preview:
        del stages[0]["not_selected"]
        stages[0]["source"] = "controlled previously measured preview"
        stages[1]["outcomes"] = {"kept": "full first reading published", "skipped": "original preview retained"}
        comparisons = (*comparisons, (0, 1), (0, 2), (0, 3))
    changes = {
        f"{earlier}_to_{later}": compare(references, measurements[earlier], measurements[later])
        for earlier, later in comparisons
    }
    if preview:
        stage_words = {
            stage: [tokens(results[index, stage]["words"]) for index in range(CLIPS)]
            for stage in stages
        }
        for earlier, later in comparisons:
            changes[f"{earlier}_to_{later}"]["clips_with_word_changes"] = sum(
                before != after for before, after in zip(stage_words[earlier], stage_words[later])
            )
    return {
        "inventory_sha256": INVENTORY_SHA256,
        "scope": "fixed public clips only",
        "clips": CLIPS,
        "reference_words": denominator,
        "reference_negations": sum(map(len, negations)),
        "stages": stages,
        "comparisons": changes,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", type=Path, required=True)
    parser.add_argument("--results", type=Path, required=True)
    parser.add_argument("--log", type=Path, required=True, help="log from the single passing direct XCTest replay")
    parser.add_argument("--preview-input", type=Path, help="private JSON of previously measured preview text")
    parser.add_argument("--preview-sha256", help="trusted expected SHA-256 of the preview input bytes")
    args = parser.parse_args()
    try:
        require((args.preview_input is None) == (args.preview_sha256 is None), "preview_options")
        preview = None
        if args.preview_input is not None:
            preview = load_preview(args.preview_input, args.preview_sha256, args.inventory)
        raw = read_bounded(args.results, 1024 * 1024)
        results_sha256 = hashlib.sha256(raw).hexdigest()
        receipt = validate_replay_log(read_bounded(args.log, REPLAY_LOG_LIMIT), results_sha256,
                                      preview_sha256=args.preview_sha256)
        references = load_references(args.inventory)
        results = validate_results(decode_json(raw), preview=preview)
        summary = report(references, results)
    except InputError as error:
        parser.exit(2, f"Saved-sentence report rejected ({error}).\n")
    except (OSError, ValueError, RecursionError):
        parser.exit(2, "Saved-sentence report rejected (unreadable_input).\n")
    summary["results_sha256"] = results_sha256
    summary["replay_receipt"] = receipt
    print(json.dumps(summary, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
