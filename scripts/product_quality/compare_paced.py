"""Compare two public paced speech replays using their original test receipts."""

from __future__ import annotations

import json
from pathlib import Path
import struct
import sys

if __package__:
    from . import paced_report as paced
else:
    import paced_report as paced


RECEIPTS = ("replay_log", "presentation", "replay_stderr", "presentation_stderr")
SAVED_STAGES = ("draft", "processed", "reviewed")


def change(baseline, candidate):
    return {"baseline": baseline, "candidate": candidate, "delta": candidate - baseline}


def compare_first_pages(baseline, baseline_matches, candidate, candidate_matches):
    changes, reasons = {}, []
    for stage in SAVED_STAGES:
        layer = f"{stage}_first_page"
        old = baseline["stages"][stage].get("first_page_reading", {}).get("word_accuracy")
        new = candidate["stages"][stage].get("first_page_reading", {}).get("word_accuracy")
        if old is None or new is None:
            reasons.append(f"{layer}_comparison_unavailable")
            continue
        paced.require(all(layer in matches.positions and layer in matches.literal_counts
                          for matches in (baseline_matches, candidate_matches)), "comparison_first_page_matches_required")
        errors = change(old["errors"], new["errors"])
        losses = paced.definite_word_losses(layer, baseline_matches, candidate_matches)
        gains = paced.definite_word_losses(layer, candidate_matches, baseline_matches)
        changes[stage] = {
            "errors": errors,
            "word_error_rate": change(old["word_error_rate"], new["word_error_rate"]),
            "definite_reference_word_losses": losses,
            "definite_reference_word_gains": gains,
        }
        if errors["delta"] > 0:
            reasons.append(f"{layer}_more_errors")
        if losses:
            reasons.append(f"{layer}_definite_reference_word_loss")
    return changes, {"passed": not reasons, "blocking_reasons": reasons}


def compare_runs(baseline, baseline_matches, candidate, candidate_matches):
    paced.require(baseline["receipt_linkage"] == candidate["receipt_linkage"] == "verified", "comparison_linkage")
    paced.require(all(baseline[key] == candidate[key] for key in ("reference_set", "reference_words")),
                  "comparison_reference")
    paced.require(baseline["spacing"] == candidate["spacing"], "comparison_spacing")

    scores = []
    reviews = {}
    for name, run in (("baseline", baseline), ("candidate", candidate)):
        review = run.get("automatic_quality_replay")
        paced.require(review is not None, "comparison_review_required")
        stages = review["stages"]
        paced.require(all("overlap_verified_reading" in stages[stage] for stage in SAVED_STAGES),
                      "comparison_overlap_review_required")
        reviews[name] = review
        scores.append({
            **{stage: run["layers"][stage] for stage in ("live", "live_and_history")},
            **{stage: stages[stage]["word_accuracy"] for stage in SAVED_STAGES},
            **{f"{stage}_verified": stages[stage]["overlap_verified_reading"]["word_accuracy"]
               for stage in SAVED_STAGES},
        })

    before, after = scores
    for score, evidence in zip(scores, (baseline_matches, candidate_matches)):
        paced.require(evidence is not None and score.keys() <= evidence.positions.keys()
                      and score.keys() <= evidence.literal_counts.keys(), "comparison_matches_required")
    paced.require(baseline_matches.reference == candidate_matches.reference, "comparison_reference")
    reasons = []
    stage_changes = {}
    for stage in before:
        errors = change(before[stage]["errors"], after[stage]["errors"])
        losses = paced.definite_word_losses(stage, baseline_matches, candidate_matches)
        gains = paced.definite_word_losses(stage, candidate_matches, baseline_matches)
        stage_changes[stage] = {
            "errors": errors,
            "definite_reference_word_losses": losses,
            "definite_reference_word_gains": gains,
        }
        if errors["delta"] > 0:
            reasons.append(f"{stage}_more_errors")
        if losses:
            reasons.append(f"{stage}_definite_reference_word_loss")

    old_review, new_review = reviews["baseline"], reviews["candidate"]
    recovery = change(old_review["first_pass"]["recovery_recordings"], new_review["first_pass"]["recovery_recordings"])
    coverage = {"recovery_recordings": recovery}
    if recovery["delta"] < 0:
        reasons.append("fewer_recovery_recordings")

    for stage in SAVED_STAGES:
        old_stage, new_stage = old_review["stages"][stage], new_review["stages"][stage]
        counts = {key: change(old_stage[key], new_stage[key]) for key in ("recordings", "indexed_rows", "checked_anchors")}
        coverage[stage] = counts
        reasons.extend(f"{stage}_fewer_{key}" for key in ("indexed_rows", "checked_anchors") if counts[key]["delta"] < 0)

    within_run = {name: report["quality_gate"] for name, report in reviews.items()}
    first_pages = {name: review["first_page_gate"] for name, review in reviews.items() if "first_page_gate" in review}
    result = {
        "reference_set": baseline["reference_set"],
        "reference_words": baseline["reference_words"],
        "spacing": baseline["spacing"],
        "stages": stage_changes,
        "coverage": coverage,
        "within_run": within_run,
        "matched_gate": {"passed": not reasons, "blocking_reasons": reasons},
        "passed": not reasons and within_run["candidate"]["passed"],
    }
    if first_pages:
        if first_pages.keys() == reviews.keys():
            stage_changes, gate = compare_first_pages(old_review, baseline_matches, new_review, candidate_matches)
            result["first_page_stages"] = stage_changes
            result["first_page_matched_gate"] = gate
            result["passed"] = result["passed"] and gate["passed"]
        candidate_page = first_pages.setdefault("candidate", {
            "passed": False, "blocking_reasons": ["first_page_receipts_missing"],
        })
        result["first_page_gates"] = first_pages
        result["passed"] = result["passed"] and candidate_page["passed"]
    return result


def evaluate_run(args, name):
    receipts = {key: getattr(args, f"{name}_{key}") for key in RECEIPTS}
    evidence = []
    report = paced.evaluate(args.inventory, args.pcm, **receipts, match_observer=evidence.append,
                            require_bound_pcm=True, require_first_pages=name == "candidate" and args.require_first_pages)
    return report, evidence[0] if evidence else None


def main(argv=None):
    parser = paced.PrivateArgumentParser(description=__doc__, allow_abbrev=False)
    for field in ("inventory", "pcm"):
        parser.add_argument(f"--{field}", type=Path, required=True)
    for name in ("baseline", "candidate"):
        for receipt in RECEIPTS:
            parser.add_argument(f"--{name}-{receipt.replace('_', '-')}", type=Path, required=True)
    parser.add_argument("--require-first-pages", action="store_true",
                        help="Require all three first-page receipts from the candidate.")
    args = parser.parse_args(argv)
    try:
        report = compare_runs(*evaluate_run(args, "baseline"), *evaluate_run(args, "candidate"))
    except paced.InputError as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 2
    except (OSError, ValueError, TypeError, KeyError, RecursionError, OverflowError, struct.error):
        print('{"error":"unreadable_input"}', file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0 if report["passed"] else 3


if __name__ == "__main__":
    raise SystemExit(main())
