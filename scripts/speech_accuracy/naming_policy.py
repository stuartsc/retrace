"""Build a release naming policy from a fixed threshold and independent human references."""

import argparse
import json
from pathlib import Path

from audio_worker.contract import JobError
from speech_accuracy.score import InputError, evaluate, require

# Existing saved jobs record their source, but not a reliable physical route.
# Only a source that also passes on independently labelled, route-unreported audio can use that cohort.
TRACK_ROUTES = {"microphone": ("wideband_microphone", "narrowband_bluetooth", "unreported"),
                "system": ("voip", "unreported")}


def make_policy(report):
    require(report["reference_kind"] == "human-held-out", "independent_human_references_required")
    fingerprint = report["model_and_enrolment_fingerprint"]
    require(isinstance(fingerprint, str) and len(fingerprint) == 64, "missing_or_mixed_acoustic_provenance")
    threshold = report["name_threshold"]
    require(report["name_basis"] == "offline_fixed_threshold" and threshold is not None, "fixed_threshold_required")
    profiles = []
    for source, required in TRACK_ROUTES.items():
        rows = report["capture_routes"][source]
        # Include every additional observed cohort. A failed or empty required cohort cannot be hidden by pooling.
        if not set(required) <= set(rows):
            continue
        observations = []
        for route, data in sorted(rows.items()):
            precision = data["names"]["open_set_precision"]
            recall = data["names"]["enrolled_recall"]
            supported = data["names"]["supported_turn_recall"]
            false_claims = data["names"]["unknown_false_claim_rate"]
            if (data["missing_results"] or not precision["denominator"] or not recall["denominator"]
                    or not false_claims["denominator"] or precision["numerator"] * 100 < 98 * precision["denominator"]
                    or recall["numerator"] * 100 < 75 * recall["denominator"]
                    or supported["denominator"] != recall["denominator"]
                    or not 0 <= supported["numerator"] <= recall["numerator"]
                    or supported["numerator"] * 100 < 75 * supported["denominator"]):
                break
            observations.append({"route": route, "correct": precision["numerator"],
                                 "predictions": precision["denominator"], "eligible": recall["denominator"],
                                 "supportedTurns": supported["numerator"], "scoredTurns": supported["denominator"],
                                 "unknownFalseNames": false_claims["numerator"], "unknown": false_claims["denominator"]})
        else:
            profiles.append({"source": source, "fingerprint": fingerprint, "threshold": threshold, "cohorts": observations})
    return {"version": 1, "profiles": profiles}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("reference", "jobs", "results"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--fixed-threshold", type=float, required=True)
    args = parser.parse_args()
    try:
        policy = make_policy(evaluate(args.reference, args.jobs, args.results, args.fixed_threshold))
    except (InputError, JobError, OSError, ValueError, TypeError, KeyError):
        parser.exit(2, "No eligible held-out calibration.\n")
    print(json.dumps(policy, sort_keys=True, allow_nan=False))
    return 0 if policy["profiles"] else 2


if __name__ == "__main__":
    raise SystemExit(main())
