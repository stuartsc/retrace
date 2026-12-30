"""Check paired visible speech readings on the fixed saved-preview replays."""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from speech_accuracy import reading_choices as choices
from speech_accuracy import saved_sentences as saved
from speech_accuracy.score import InputError, PrivateArgumentParser, require


METRICS = ("correct", *saved.EDITS, "first_word_mismatches", "unmatched_opening_words", "empty_outputs")
REGRESSIONS = (
    "worse", "correct_words_lost", "aligned_word_count_decrease", "correct_negations_lost",
    "new_first_word_mismatches", "new_unmatched_opening_words",
)


@dataclass
class Replay:
    results: dict
    log: bytes
    receipt: dict


def load_replay(directory, preview, preview_sha256):
    raw = saved.read_bounded(directory / "results.json", 1024 * 1024)
    digest = hashlib.sha256(raw).hexdigest()
    log = saved.read_bounded(directory / "direct.log", saved.REPLAY_LOG_LIMIT)
    replay = saved.validate_replay_log(log, digest, preview_sha256=preview_sha256)
    results = saved.validate_results(saved.decode_json(raw), preview=preview)
    return Replay(results, log, replay | {
        "results_sha256": digest,
        "log_sha256": hashlib.sha256(log).hexdigest(),
    })


def validate_answers(replays, directory):
    # Read a shared slot once. Both receipts must bind to those exact bytes.
    digests = {}
    for replay in replays:
        slots = []
        for index in range(saved.CLIPS):
            for stage in saved.STAGES:
                calls = replay.results[index, stage]["modelCalls"]
                require(calls <= 1, "multiple_model_calls")
                if calls:
                    slots.append((index, stage))
        expected = choices.answer_receipt(replay.log, len(slots))
        combined = hashlib.sha256()
        for index, stage in slots:
            key = index, stage
            if key not in digests:
                raw = saved.read_bounded(directory / f"{index}-{stage}-0.answer", choices.ANSWER_LIMIT)
                choices.decode_answer(raw, index, stage)
                digests[key] = hashlib.sha256(raw).digest()
            combined.update(digests[key])
        require(combined.hexdigest() == expected, "answers_digest")
        replay.receipt["answers"] = {"count": len(slots), "sha256": expected}


def validate_pair(baseline, candidate):
    require(any(baseline[index, 3]["modelCalls"] for index in range(saved.CLIPS)),
            "baseline_stage_three_incomplete_coverage")
    for index in range(saved.CLIPS):
        require(baseline[index, 0]["aacSHA256"] == candidate[index, 0]["aacSHA256"], "paired_audio_digest")
        for stage in saved.STAGES[:2]:
            require(all(baseline[index, stage][field] == candidate[index, stage][field]
                        for field in ("attempts", "modelCalls")), "paired_early_opportunities")
            require(baseline[index, stage]["attempts"] == baseline[index, stage]["modelCalls"] == 1,
                    "early_stage_incomplete_coverage")
        require(all(candidate[index, 3][field] <= baseline[index, 3][field]
                    for field in ("attempts", "modelCalls")), "stage_three_added_opportunity")


def stage_three_omissions(baseline, candidate, baseline_scores, candidate_scores):
    omitted = set()
    for index in range(saved.CLIPS):
        if any(candidate[index, 3][field] < baseline[index, 3][field] for field in ("attempts", "modelCalls")):
            require(candidate_scores[index, 2].errors < baseline_scores[index, 2].errors,
                    "stage_three_incomplete_coverage")
            omitted.add(index)
    return omitted


def metrics(measurements, reference_words):
    counts = Counter()
    for entry in measurements:
        counts.update(entry.counts)
    errors = sum(counts[name] for name in saved.EDITS)
    return {name: counts[name] for name in METRICS} | {
        "edit_errors": errors,
        "wer_percent": round(100 * errors / reference_words, 2),
    }


def comparison(reference, before, after):
    changes = saved.compare([reference], [before], [after])
    changes["unchanged"] = changes.pop("equal")
    for kind in ("first_word_mismatches", "unmatched_opening_words"):
        changes[f"new_{kind}"] = int(after.counts[kind] and not before.counts[kind])
    return changes


def report(references, baseline, candidate):
    validate_pair(baseline.results, candidate.results)
    base_scores, new_scores = (
        {key: saved.measure(references[key[0]], row["words"]) for key, row in run.results.items()}
        for run in (baseline, candidate)
    )
    omitted = stage_three_omissions(baseline.results, candidate.results, base_scores, new_scores)
    denominator = sum(map(len, references))
    stages = {}
    for stage in saved.STAGES:
        clips = []
        paired_totals, progression_totals = Counter(), Counter()
        for index, reference in enumerate(references):
            key = index, stage
            before, after = base_scores[key], new_scores[key]
            previous = new_scores[index, stage - 1]
            paired = comparison(reference, before, after)
            progression = comparison(reference, previous, after)
            paired_totals.update(paired)
            progression_totals.update(progression)
            clips.append({
                "index": index,
                "reference_words": len(reference),
                "baseline": metrics([before], len(reference)),
                "candidate": metrics([after], len(reference)),
                "candidate_previous": metrics([previous], len(reference)),
                "paired": paired,
                "candidate_progression": progression,
            })
        stage_report = {"clips": clips, "paired": dict(paired_totals),
                        "candidate_progression": dict(progression_totals)}
        for label, run, scores in (("baseline", baseline, base_scores), ("candidate", candidate, new_scores)):
            stage_report[label] = metrics([scores[index, stage] for index in range(saved.CLIPS)], denominator)
            stage_report[label].update({
                "attempts": sum(run.results[index, stage]["attempts"] for index in range(saved.CLIPS)),
                "model_calls": sum(run.results[index, stage]["modelCalls"] for index in range(saved.CLIPS)),
            })
        stages[stage] = stage_report
    regression = any(stage[direction][metric] for stage in stages.values()
                     for direction in ("paired", "candidate_progression") for metric in REGRESSIONS)
    improvement = any(stage["paired"]["improved"] for stage in stages.values())
    status = "regression" if regression else "improved" if improvement else "no_improvement"
    return {
        "scope": "fixed public saved-preview replay diagnostic",
        "status": status,
        "inventory_sha256": saved.INVENTORY_SHA256,
        "reference_clips": saved.CLIPS,
        "reference_words": denominator,
        "reference_negations": sum(len(saved.negation_positions(ref)) for ref in references),
        "preview": metrics([new_scores[index, 0] for index in range(saved.CLIPS)], denominator),
        "baseline": baseline.receipt,
        "candidate": candidate.receipt,
        "stage_three_omissions_after_early_improvement": sorted(omitted),
        "stage_three_omission_count": len(omitted),
        "stages": stages,
    }


def main():
    parser = PrivateArgumentParser(prog="speech_accuracy.compare_saved_readings", description=__doc__,
                                   allow_abbrev=False)
    for name in ("inventory", "preview-input", "answers-dir", "baseline", "candidate"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--preview-sha256", required=True)
    args = parser.parse_args()
    try:
        require(not args.baseline.samefile(args.candidate), "distinct_replay_directories")
        preview = saved.load_preview(args.preview_input, args.preview_sha256, args.inventory)
        references = saved.load_references(args.inventory)
        baseline, candidate = (
            load_replay(directory, preview, args.preview_sha256) for directory in (args.baseline, args.candidate)
        )
        validate_answers((baseline, candidate), args.answers_dir)
        summary = report(references, baseline, candidate)
    except InputError as error:
        parser.exit(2, f"Paired saved-reading check rejected ({error}).\n")
    except (OSError, ValueError, RecursionError):
        parser.exit(2, "Paired saved-reading check rejected (unreadable_input).\n")
    print(json.dumps(summary, indent=2, sort_keys=True))
    return int(summary["status"] == "regression")


if __name__ == "__main__":
    sys.exit(main())
