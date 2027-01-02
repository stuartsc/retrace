from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import unittest
from unittest.mock import patch

from compare_paced import compare_runs, main
from paced_report import InputError, score_layers


STAGES = ("live", "live_and_history", "draft", "processed", "reviewed",
          "draft_verified", "processed_verified", "reviewed_verified")


def run(errors=22, *, spacing="room", corpus="vctk-24", reason=None, indexed=11, recovered=11):
    accuracy = {"errors": errors, "candidate_words": 207, "matching_words": 196}
    return {
        "spacing": spacing,
        "reference_set": corpus,
        "reference_words": 218,
        "receipt_linkage": "verified",
        "layers": {"live": accuracy, "live_and_history": accuracy},
        "automatic_quality_replay": {
            "quality_gate": {"passed": reason is None, "blocking_reasons": [reason] if reason else []},
            "first_pass": {"recovery_recordings": recovered},
            "stages": {
                stage: {
                    "recordings": 11,
                    "indexed_rows": indexed,
                    "checked_anchors": indexed,
                    "word_accuracy": accuracy if stage == "draft" else {**accuracy, "errors": errors - 1},
                    "overlap_verified_reading": {"word_accuracy": {**accuracy, "errors": errors - 1}},
                }
                for stage in ("draft", "processed", "reviewed")
            },
        },
    }


def scored_stages(reference, default, **overrides):
    evidence = []
    readings = {stage: [overrides.get(stage, default)] for stage in STAGES}
    scores = score_layers(reference.split(), readings, {}, match_observer=evidence.append)
    return scores, evidence[0]


def matches(reference="lanterns", candidate="lanterns"):
    return scored_stages(reference, candidate)[1]


def run_from_words(reference, default, **overrides):
    scores, evidence = scored_stages(reference, default, **overrides)
    report = run()
    report["reference_words"] = len(reference.split())
    for key in ("live", "live_and_history"):
        report["layers"][key] = scores[key]
    for stage, result in report["automatic_quality_replay"]["stages"].items():
        result["word_accuracy"] = scores[stage]
        result["overlap_verified_reading"]["word_accuracy"] = scores[f"{stage}_verified"]
    return report, evidence


class PacedComparisonTests(unittest.TestCase):
    def test_equal_verified_runs_pass(self):
        report = compare_runs(run(), matches(), run(), matches())
        self.assertTrue(report["passed"])
        self.assertTrue(report["matched_gate"]["passed"])
        self.assertEqual(set(report["stages"]), set(STAGES))

    def test_review_improvement_does_not_hide_regression_between_builds(self):
        report = compare_runs(run(), matches(), run(29), matches())
        self.assertTrue(report["within_run"]["candidate"]["passed"])
        self.assertFalse(report["passed"])
        self.assertEqual(report["stages"]["live"]["errors"], {"baseline": 22, "candidate": 29, "delta": 7})
        self.assertEqual(report["stages"]["reviewed_verified"]["errors"]["delta"], 7)
        self.assertIn("reviewed_verified_more_errors", report["matched_gate"]["blocking_reasons"])

    def test_equal_failed_runs_keep_within_run_failure(self):
        failed = run(reason="reviewed_more_errors_than_draft")
        report = compare_runs(failed, matches(), failed, matches())
        self.assertTrue(report["matched_gate"]["passed"])
        self.assertFalse(report["passed"])
        self.assertEqual(report["within_run"]["candidate"]["blocking_reasons"],
                         ["reviewed_more_errors_than_draft"])

    def test_a_matching_candidate_can_fix_the_baseline_gate(self):
        report = compare_runs(run(reason="reviewed_no_error_reduction_from_draft"), matches(), run(), matches())
        self.assertFalse(report["within_run"]["baseline"]["passed"])
        self.assertTrue(report["passed"])

    def test_definite_word_loss_blocks_a_net_improvement(self):
        before = matches("violet lanterns travel", "violet lanterns")
        after = matches("violet lanterns travel", "violet travel")
        report = compare_runs(run(), before, run(21), after)
        self.assertFalse(report["matched_gate"]["passed"])
        self.assertIn("live_definite_reference_word_loss", report["matched_gate"]["blocking_reasons"])
        self.assertEqual(report["stages"]["live"]["definite_reference_word_losses"], 1)
        self.assertEqual(report["stages"]["live"]["definite_reference_word_gains"], 1)
        self.assertNotIn("lanterns", str(report))

    def test_alignment_ties_do_not_count_as_definite_loss(self):
        before = matches("go go quickly", "go quickly")
        after = matches("go go quickly", "go quickly")
        report = compare_runs(run(), before, run(), after)
        self.assertTrue(report["matched_gate"]["passed"])
        self.assertEqual(report["stages"]["live"]["definite_reference_word_losses"], 0)

    def test_combined_presented_reading_can_block_a_candidate_on_its_own(self):
        reference = "violet lanterns travel home"
        baseline = run_from_words(reference, reference)
        candidate = run_from_words(reference, reference, live_and_history="violet travel home")
        report = compare_runs(*baseline, *candidate)
        self.assertFalse(report["passed"])
        self.assertEqual(report["matched_gate"]["blocking_reasons"],
                         ["live_and_history_more_errors", "live_and_history_definite_reference_word_loss"])

    def test_each_overlap_checked_reading_can_block_a_candidate_on_its_own(self):
        reference = "violet lanterns travel home"
        baseline = run_from_words(reference, reference)
        for stage in ("draft_verified", "processed_verified", "reviewed_verified"):
            with self.subTest(stage=stage):
                candidate = run_from_words(reference, reference, **{stage: "violet travel home"})
                report = compare_runs(*baseline, *candidate)
                self.assertFalse(report["passed"])
                self.assertEqual(report["matched_gate"]["blocking_reasons"],
                                 [f"{stage}_more_errors", f"{stage}_definite_reference_word_loss"])

    def test_repeated_word_is_definitely_lost_despite_fewer_edits(self):
        reference = "go go quickly now"
        baseline = run_from_words(reference, "go go slowly later")
        candidate = run_from_words(reference, "go quickly now")
        report = compare_runs(*baseline, *candidate)
        self.assertFalse(report["matched_gate"]["passed"])
        live = report["stages"]["live"]
        self.assertEqual(live["errors"], {"baseline": 2, "candidate": 1, "delta": -1})
        self.assertEqual(live["definite_reference_word_losses"], 1)

    def test_counts_distinct_losses_once_across_position_and_occurrence_checks(self):
        reference = "go go lanterns now"
        report = compare_runs(*run_from_words(reference, reference), *run_from_words(reference, "go now"))
        self.assertEqual(report["stages"]["live"]["definite_reference_word_losses"], 2)

    def test_indexed_and_recovered_coverage_cannot_decline(self):
        report = compare_runs(run(), matches(), run(indexed=10, recovered=9), matches())
        reasons = report["matched_gate"]["blocking_reasons"]
        self.assertIn("draft_fewer_indexed_rows", reasons)
        self.assertIn("reviewed_fewer_checked_anchors", reasons)
        self.assertIn("fewer_recovery_recordings", reasons)
        self.assertEqual(report["coverage"]["recovery_recordings"]["delta"], -2)
        self.assertFalse(report["passed"])

    def test_incompatible_or_incomplete_reports_fail(self):
        for candidate, status in (
            (run(spacing="adjacent"), "comparison_spacing"),
            (run(corpus="vctk-23"), "comparison_reference"),
            ({"receipt_linkage": "legacy_unlinked"}, "comparison_linkage"),
            ({**run(), "automatic_quality_replay": None}, "comparison_review_required"),
        ):
            with self.subTest(status=status), self.assertRaisesRegex(InputError, status):
                compare_runs(run(), matches(), candidate, matches())

        candidate = run()
        del candidate["automatic_quality_replay"]["stages"]["reviewed"]["overlap_verified_reading"]
        with self.assertRaisesRegex(InputError, "comparison_overlap_review_required"):
            compare_runs(run(), matches(), candidate, matches())

    def test_cli_uses_original_receipts_and_requires_bound_pcm(self):
        args = ["--inventory", "inventory", "--pcm", "pcm"]
        for label in ("baseline", "candidate"):
            for name in ("replay-log", "presentation", "replay-stderr", "presentation-stderr"):
                args.extend((f"--{label}-{name}", f"{label}-{name}"))

        def evaluate(inventory, pcm, replay_log, presentation, *,
                     replay_stderr, presentation_stderr, match_observer, require_bound_pcm):
            label = replay_log.name.removesuffix("-replay-log")
            self.assertEqual((inventory, pcm, presentation),
                             (Path("inventory"), Path("pcm"), Path(f"{label}-presentation")))
            self.assertEqual(replay_stderr, Path(f"{label}-replay-stderr"))
            self.assertEqual(presentation_stderr, Path(f"{label}-presentation-stderr"))
            self.assertTrue(require_bound_pcm)
            match_observer(matches())
            return run()

        with patch("compare_paced.paced.evaluate", side_effect=evaluate) as scorer:
            with redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                self.assertEqual(main(args), 0)
                with self.assertRaises(SystemExit) as missing:
                    main(args[:-2])
            self.assertEqual(missing.exception.code, 2)
            self.assertEqual(scorer.call_count, 2)


if __name__ == "__main__":
    unittest.main()
