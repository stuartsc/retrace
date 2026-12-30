"""Compare measured model readings with Conversation in the fixed saved-preview replay."""

from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import sys
from unicodedata import normalize

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from speech_accuracy import saved_sentences as saved
from speech_accuracy.score import InputError, require, tokens


# The answer schema, model pins and byte limit come from RecordedPassRun.swift.
SMALL_SHA256 = "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
TURBO_SHA256 = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"
ANSWER_LIMIT = 131_072
RECORDING_SECONDS = 15
ANSWER_FIELDS = {"request", "modelSHA256", "text", "words", "coverage"}
REQUEST_FIELDS = {"index", "stage", "number", "input", "wordLevel"}
WORD_FIELDS = {"text", "start", "end"}
TIMING_COVERAGE = ("complete", "partial", "unavailable")
DECISIONS = (
    "improvements_held_back", "improvements_partially_retained", "regressions_prevented",
    "regressions_introduced", "raw_and_visible_regressions", "regressions_without_lexical_candidate",
)


def answer_receipt(log, count):
    lines = log.decode("utf-8").split("\n")
    receipts = [(i, line.removesuffix("\r")) for i, line in enumerate(lines)
                if line.lstrip(" \t").startswith("PUBLIC_ANSWERS")]
    require(len(receipts) == 1, "answer_receipt")
    position, line = receipts[0]
    replay = next(i for i, line in enumerate(lines) if line.startswith("SAVED_REPLAY "))
    projection = next(i for i, line in enumerate(lines) if line.startswith("CONVERSATION_PROJECTION "))
    match = re.fullmatch(rf"PUBLIC_ANSWERS count={count} sha256=({saved.SHA256.pattern})", line)
    require(replay < position < projection and match is not None, "answer_receipt")
    return match[1]


def validate_fields(row, required, optional, error):
    require(isinstance(row, dict) and required <= row.keys() <= required | optional, error)


def valid_string(value):
    if not isinstance(value, str):
        return False
    try:
        value.encode("utf-8")
    except UnicodeError:
        return False
    return True


def valid_double(value):
    return type(value) in (int, float) and -sys.float_info.max <= value <= sys.float_info.max


def decode_answer(data, index, stage):
    answer = saved.decode_json(data)
    validate_fields(answer, ANSWER_FIELDS, {"language", "duration"}, "answer_fields")
    request = answer["request"]
    validate_fields(request, REQUEST_FIELDS, {"prompt", "languageHint"}, "answer_request")
    require(all(type(request[name]) is int and request[name] == expected for name, expected in (
        ("index", index), ("stage", stage), ("number", 0),
    )), "answer_identity")
    require(isinstance(request["input"], str) and saved.SHA256.fullmatch(request["input"])
            and type(request["wordLevel"]) is bool, "answer_request")
    for key in ("prompt", "languageHint"):
        require(request.get(key) is None or valid_string(request[key]), "answer_request")
    require(answer["modelSHA256"] == (SMALL_SHA256 if stage == 1 else TURBO_SHA256), "answer_model")
    text, coverage, words = (answer[name] for name in ("text", "coverage", "words"))
    require(valid_string(text) and len(text) <= 8192 and coverage in TIMING_COVERAGE
            and isinstance(words, list), "answer_content")
    require(answer.get("language") is None or valid_string(answer["language"]), "answer_content")
    duration = answer.get("duration")
    require(duration is None or (valid_double(duration) and duration == RECORDING_SECONDS), "answer_content")
    require((coverage == "unavailable") == (not words) and (request["wordLevel"] or not words), "answer_coverage")
    previous_end = 0
    timed_words = []
    for word in words:
        validate_fields(word, WORD_FIELDS, {"confidence"}, "answer_word")
        word_text, start, end = (word[name] for name in ("text", "start", "end"))
        confidence = word.get("confidence")
        require(valid_string(word_text) and word_text.split() == [word_text]
                and valid_double(start) and valid_double(end) and previous_end <= start < end <= RECORDING_SECONDS
                and (confidence is None or (valid_double(confidence) and 0 <= confidence <= 1)), "answer_word")
        timed_words.append(normalize("NFC", word_text))
        previous_end = end
    require(coverage != "complete" or timed_words == normalize("NFC", text).split(), "answer_coverage")
    return text, coverage


def load_answers(directory, results, log):
    positions = []
    for index in range(saved.CLIPS):
        for stage in saved.STAGES:
            calls = results[index, stage]["modelCalls"]
            require(calls <= 1, "multiple_model_calls")
            if calls:
                positions.append((index, stage))
    expected_sha256 = answer_receipt(log, len(positions))
    combined = hashlib.sha256()
    raw_answers = {}
    for index, stage in positions:
        raw = saved.read_bounded(directory / f"{index}-{stage}-0.answer", ANSWER_LIMIT)
        combined.update(hashlib.sha256(raw).digest())
        raw_answers[index, stage] = raw
    require(combined.hexdigest() == expected_sha256, "answers_digest")
    answers = {key: decode_answer(raw, *key) for key, raw in raw_answers.items()}
    return answers, {"count": len(positions), "sha256": expected_sha256}


def comparison(references, previous, current):
    totals = saved.compare(references, previous, current)
    return {
        "clips": len(references),
        "reference_words": sum(map(len, references)),
        "better": totals.get("improved", 0),
        "equal": totals.get("equal", 0),
        "worse": totals.get("worse", 0),
        "previous_visible_edit_errors": sum(entry.errors for entry in previous),
        "edit_errors": sum(entry.errors for entry in current),
        **{edit: sum(entry.counts[edit] for entry in current) for edit in saved.EDITS},
        "correct_words_lost": totals.get("correct_words_lost", 0),
        "correct_words_recovered": totals.get("correct_words_recovered", 0),
    }


def report(references, results, answers):
    stage_reports = {}
    visible_words = {key: tokens(row["words"]) for key, row in results.items()}
    visible = {key: saved.measure(references[key[0]], row["words"]) for key, row in results.items()}
    raw_words = {key: tokens(text) for key, (text, _) in answers.items()}
    raw = {key: saved.measure(references[key[0]], text) for key, (text, _) in answers.items()}
    for stage in saved.STAGES:
        coverage = Counter(dict.fromkeys(TIMING_COVERAGE, 0))
        decisions = Counter(dict.fromkeys(DECISIONS, 0))
        attempted = no_call = unchanged = changed_at_same_score = 0
        before, after = [], []
        called, non_abstaining = [], []
        for index in range(saved.CLIPS):
            earlier, current = (index, stage - 1), (index, stage)
            row = results[current]
            previous, projected = visible[earlier], visible[current]
            before.append(previous)
            after.append(projected)
            attempted += row["attempts"]
            no_call += bool(row["attempts"] and not row["modelCalls"])
            same_words = visible_words[earlier] == visible_words[current]
            unchanged += same_words
            changed_at_same_score += not same_words and projected.errors == previous.errors
            if current in answers:
                called.append(index)
                coverage[answers[current][1]] += 1
            if not raw_words.get(current):
                decisions["regressions_without_lexical_candidate"] += projected.errors > previous.errors
                continue

            non_abstaining.append(index)
            baseline, proposed, outcome = previous.errors, raw[current].errors, projected.errors
            decisions.update(
                improvements_held_back=proposed < baseline <= outcome,
                improvements_partially_retained=proposed < outcome < baseline,
                regressions_prevented=proposed > baseline >= outcome,
                regressions_introduced=proposed <= baseline < outcome,
                raw_and_visible_regressions=proposed > baseline and outcome > baseline,
            )
        called_references = [references[index] for index in called]
        called_baselines = [before[index] for index in called]
        stage_reports[stage] = {
            "attempted": attempted,
            "not_attempted": saved.CLIPS - attempted,
            "unchanged_words": unchanged,
            "model_calls": len(called),
            "attempted_without_model_call": no_call,
            "abstentions": len(called) - len(non_abstaining),
            "declared_timing_coverage": dict(coverage),
            "called_clips": {
                "clips": len(called),
                "reference_words": sum(map(len, called_references)),
                "raw_vs_previous_visible": comparison(called_references, called_baselines,
                                                      [raw[index, stage] for index in called]),
                "visible_vs_previous_visible": comparison(called_references, called_baselines,
                                                          [after[index] for index in called]),
            },
            "non_abstaining_raw_vs_previous_visible": comparison(
                [references[index] for index in non_abstaining], [before[index] for index in non_abstaining],
                [raw[index, stage] for index in non_abstaining],
            ),
            "visible_vs_previous_visible": comparison(references, before, after) | {
                "changed_at_same_score": changed_at_same_score,
            },
            "decisions": dict(decisions),
        }

    comparable = agree = agree_with_errors = 0
    for index, reference in enumerate(references):
        first, second = raw_words.get((index, 1)), raw_words.get((index, 2))
        if first and second:
            comparable += 1
            agree += first == second
            agree_with_errors += first == second and first != reference
    return {
        "inventory_sha256": saved.INVENTORY_SHA256,
        "clips": saved.CLIPS,
        "reference_words": sum(map(len, references)),
        "stages": stage_reports,
        "first_second_full_reading_agreement": {
            "comparable_clips": comparable, "agree": agree, "differ": comparable - agree,
            "agree_with_errors": agree_with_errors,
            "unpaired_or_abstaining": saved.CLIPS - comparable,
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", type=Path, required=True)
    parser.add_argument("--results", type=Path, required=True)
    parser.add_argument("--log", type=Path, required=True, help="direct XCTest log with the consumed answers receipt")
    parser.add_argument("--preview-input", type=Path, required=True)
    parser.add_argument("--preview-sha256", required=True)
    parser.add_argument("--answers-dir", type=Path, required=True, help="directory of replay .answer files")
    args = parser.parse_args()
    try:
        preview = saved.load_preview(args.preview_input, args.preview_sha256, args.inventory)
        raw = saved.read_bounded(args.results, 1024 * 1024)
        results_sha256 = hashlib.sha256(raw).hexdigest()
        log = saved.read_bounded(args.log, saved.REPLAY_LOG_LIMIT)
        replay = saved.validate_replay_log(log, results_sha256, preview_sha256=args.preview_sha256)
        results = saved.validate_results(saved.decode_json(raw), preview=preview)
        answers, receipt = load_answers(args.answers_dir, results, log)
        summary = report(saved.load_references(args.inventory), results, answers)
    except InputError as error:
        parser.exit(2, f"Reading-choice report rejected ({error}).\n")
    except (OSError, ValueError, RecursionError):
        parser.exit(2, "Reading-choice report rejected (unreadable_input).\n")
    summary.update(results_sha256=results_sha256, replay_receipt=replay, answer_receipt=receipt)
    print(json.dumps(summary, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
