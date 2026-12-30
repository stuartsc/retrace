import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

from replay_report import BACKLOG_RECEIPT, CASES, COLD_CASE, COLD_RECEIPT, COLD_SUITE, SUITE, WRAPPERS, make_report


def replay_log(index, *, outcome="passed", mic="1.25", system="1.5", startup_metal="false", append=200,
               cold=False, mic_feed_late=15, system_feed_late=15):
    stamp = f"2026-12-29 18:24:{index:02d}.123."
    failed = outcome == "failed"
    skipped = "1 test skipped and " if outcome == "skipped" else ""
    count = "1 test" if cold else "2 tests"
    summary = f"\t Executed {count}, with {skipped}{int(failed)} failures (0 unexpected) in 9.05 (9.1) seconds"
    suite = COLD_SUITE if cold else SUITE
    wrappers = (*WRAPPERS[:-1], suite)
    replay = COLD_CASE if cold else CASES[1]
    warm_case = (
        f"Test Case '-[AppTests.{SUITE} {CASES[0]}]' started.",
        f"Test Case '-[AppTests.{SUITE} {CASES[0]}]' passed (0.551 seconds).",
    )
    warm_receipts = (
        "PREVIEW_STARTUP requests_metal=false required_words=3/3 elapsed=0.5 seconds",
        f"PREVIEW_STARTUP requests_metal={startup_metal} required_words=3/3 elapsed=0.55 seconds",
    )
    return "\n".join((
        *(f"Test Suite '{name}' started at {stamp}" for name in wrappers),
        *(() if cold else warm_case),
        f"Test Case '-[AppTests.{suite} {replay}]' started.",
        f"Test Case '-[AppTests.{suite} {replay}]' {outcome} (8.5 seconds).",
        *(line for name in reversed(wrappers) for line in (
            f"Test Suite '{name}' {'failed' if failed else 'passed'} at {stamp}", summary
        )),
        *((COLD_RECEIPT,) if cold else warm_receipts),
        "TAIL_DELIVERY source=microphone target=86274 at_feed_end=76800 measured=96000 drain_ms=137",
        "TAIL_DELIVERY source=system target=78047 at_feed_end=79920 measured=79920 drain_ms=137",
        "PREVIEW_SERVICE source=microphone starts=6 completed=6 results=6 displaced=0 deferred=0 max_inference_ms=201",
        "PREVIEW_SERVICE source=system starts=6 completed=6 results=6 displaced=0 deferred=0 max_inference_ms=186",
        f"AUTHORED_TIMING source=microphone append_ms={append} inference_ms=800 max_feed_late_ms={mic_feed_late}",
        f"AUTHORED_TIMING source=system append_ms=100 inference_ms=1000 max_feed_late_ms={system_feed_late}",
        BACKLOG_RECEIPT,
        f"PREVIEW_INPUT binary={'a' * 64} fixtures=pinned model=tiny_c26419bb requests_metal={startup_metal}",
        f"PREVIEW_REPLAY source=microphone expected=14 recall=0.7857142857142857 ending=true opening=true first_controller={mic if mic == 'nil' else f'Optional({mic} seconds)'}",
        f"PREVIEW_REPLAY source=system expected=14 recall=1.0 ending=true opening=true first_controller=Optional({system} seconds)",
        "",
    ))


class ReplayReportTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.completed = self.directory / "completed"

    def write_trial(self, index, **kwargs):
        path = self.directory / f"trial-{index}.log"
        path.write_text(replay_log(index, **kwargs), encoding="utf-8")
        return path

    def test_nearest_rank_and_failed_timings_use_every_trial(self):
        for index in range(1, 19):
            self.write_trial(index)
        self.write_trial(19, outcome="failed", mic="2.000", append=300)
        self.write_trial(20, outcome="failed", mic="2.75", system="2.8", append=400)
        self.completed.write_text("".join(f"{index} {int(index >= 19)}\n" for index in range(1, 21)))

        report = make_report(self.directory, 20)

        self.assertFalse(report["passed"])
        self.assertEqual(report["gate_failures"], ["failed_trials", "microphone_controller_p95_limit"])
        self.assertEqual(report["trials"]["failed_and_measured"], 2)
        self.assertEqual(report["trials"]["measured"], 20)
        self.assertEqual(report["tracks"]["microphone"]["controller_seconds_p95_nearest_rank"], 2.0)
        self.assertEqual(report["tracks"]["system"]["controller_seconds_p95_nearest_rank"], 1.5)
        self.assertEqual(report["tracks"]["microphone"]["median_word_recall"], 11 / 14)
        self.assertEqual(report["tracks"]["microphone"]["authored_stage_p95_nearest_rank"], {
            "append_ms": 300, "inference_ms": 800, "max_feed_late_ms": 15,
        })
        self.assertEqual(report["tracks"]["microphone"]["failed_trials_with_controller_timing"], 2)

    def test_feed_delay_threshold_gates_entire_mixed_timing_cohort(self):
        self.completed.write_text("".join(f"{index} 0\n" for index in range(1, 21)))
        for index in range(1, 21):
            self.write_trial(index)
        for mic_delay, system_delay, gates in (
            (199, 199, []),
            (200, 199, ["microphone_authored_feed_too_late"]),
            (199, 201, ["system_authored_feed_too_late"]),
            (201, 200, ["microphone_authored_feed_too_late", "system_authored_feed_too_late"]),
        ):
            with self.subTest(microphone=mic_delay, system=system_delay):
                self.write_trial(20, mic_feed_late=mic_delay, system_feed_late=system_delay)
                report = make_report(self.directory, 20)

                self.assertEqual(report["gate_failures"], gates)
                self.assertEqual(report["passed"], not gates)
                self.assertEqual(report["diagnostic_only"], bool(gates))
                self.assertEqual(report["timing_aggregates_withheld_for_late_feed"], bool(gates))
                self.assertFalse(report["timing_aggregates_withheld_for_incomplete_feed_evidence"])
                self.assertEqual(report["trials"]["measured"], 20)
                for source, delay, p95 in (("microphone", mic_delay, 1.25), ("system", system_delay, 1.5)):
                    track = report["tracks"][source]
                    self.assertEqual(track["authored_feed_late_trials"], int(delay >= 200))
                    self.assertEqual(track["max_authored_feed_late_ms"], delay)
                    self.assertEqual(track["authored_feed_late_threshold_ms"], 200)
                    self.assertEqual(track["measured_controller_trials"], 20)
                    self.assertEqual(track["controller_seconds_p95_nearest_rank"], None if gates else p95)
                    if gates:
                        self.assertTrue(all(value is None for value in track["authored_stage_p95_nearest_rank"].values()))
                    else:
                        self.assertEqual(track["authored_stage_p95_nearest_rank"]["max_feed_late_ms"], 15)

    def test_late_cold_repetitions_keep_accuracy_and_delivery_failures(self):
        self.completed.write_text("1 0\n2 1\n")
        self.write_trial(1, cold=True, system_feed_late=200)
        failed = self.write_trial(2, cold=True, outcome="failed", system_feed_late=201)
        failed.write_text(failed.read_text().replace("measured=96000", "measured=76800").replace(
            "recall=1.0 ending=true opening=true", "recall=0.5 ending=false opening=false"
        ))

        report = make_report(self.directory, 2, cold=True)

        self.assertEqual(report["gate_failures"], [
            "failed_trials", "fixture_quality_shortfall", "microphone_tail_not_delivered", "system_authored_feed_too_late",
        ])
        self.assertTrue(report["timing_aggregates_withheld_for_late_feed"])
        self.assertEqual(report["trials"]["failed_and_measured"], 1)
        self.assertEqual(report["tracks"]["microphone"]["tail_not_delivered_trials"], 1)
        system = report["tracks"]["system"]
        self.assertEqual(system["authored_feed_late_trials"], 2)
        self.assertEqual(system["max_authored_feed_late_ms"], 201)
        self.assertEqual(system["minimum_word_recall"], 0.5)
        self.assertEqual(system["correct_opening_trials"], 1)
        self.assertEqual(system["tail_coverage"], 0.5)

    def test_feed_delay_above_stage_limit_preserves_track_and_delivery(self):
        self.completed.write_text("1 0\n")
        for delay in (60_001, 18_446_744_073_709):
            with self.subTest(delay=delay):
                self.write_trial(1, mic_feed_late=delay)
                report = make_report(self.directory, 1)

                self.assertEqual(report["gate_failures"], ["microphone_authored_feed_too_late"])
                self.assertEqual(report["input_problems"], {})
                microphone = report["tracks"]["microphone"]
                self.assertEqual(microphone["max_authored_feed_late_ms"], delay)
                self.assertEqual(microphone["minimum_word_recall"], 11 / 14)
                self.assertEqual(microphone["tail_ready_after_bounded_drain_trials"], 1)

        self.write_trial(1, mic_feed_late=18_446_744_073_710)
        oversized = make_report(self.directory, 1)
        self.assertEqual(oversized["input_problems"], {"invalid_trial_logs": 1})
        self.assertFalse(oversized["timing_aggregates_withheld_for_late_feed"])
        self.assertTrue(oversized["timing_aggregates_withheld_for_incomplete_feed_evidence"])

    def test_incomplete_feed_evidence_withholds_both_sources_percentiles(self):
        self.write_trial(1)
        second = self.write_trial(2)
        baseline = second.read_text()
        without_system_track = "\n".join(
            line for line in baseline.splitlines() if not line.startswith("PREVIEW_REPLAY source=system")
        )
        for log, completed, missing_sources in (
            (None, "1 0\n2 0\n", ("microphone", "system")),
            (baseline.replace("max_feed_late_ms=15", "max_feed_late_ms=bad"), "1 0\n2 0\n", ("microphone", "system")),
            (baseline.replace("Selected tests' passed", "Selected tests' failed"), "1 0\n2 0\n", ("microphone", "system")),
            (baseline, "1 0\n", ("microphone", "system")),
            (baseline, "1 0\n2 1\n", ("microphone", "system")),
            (without_system_track, "1 0\n2 0\n", ("system",)),
            (replay_log(2, mic="nil"), "1 0\n2 0\n", ("microphone",)),
        ):
            with self.subTest(log=log, completed=completed, missing_sources=missing_sources):
                if log is None:
                    second.unlink()
                else:
                    second.write_text(log)
                self.completed.write_text(completed)
                report = make_report(self.directory, 2)

                self.assertFalse(report["timing_aggregates_withheld_for_late_feed"])
                self.assertTrue(report["timing_aggregates_withheld_for_incomplete_feed_evidence"])
                for source, track in report["tracks"].items():
                    missing = source in missing_sources
                    self.assertEqual(f"{source}_incomplete_authored_feed_evidence" in report["gate_failures"], missing)
                    self.assertEqual(track["incomplete_authored_feed_evidence_trials"], int(missing))
                    self.assertEqual(track["authored_feed_late_trials"], 0)
                    self.assertIsNone(track["controller_seconds_p95_nearest_rank"])
                    self.assertTrue(all(value is None for value in track["authored_stage_p95_nearest_rank"].values()))

        self.write_trial(1, mic_feed_late=200)
        second.write_text(without_system_track)
        report = make_report(self.directory, 2)
        self.assertTrue(report["timing_aggregates_withheld_for_late_feed"])
        self.assertTrue(report["timing_aggregates_withheld_for_incomplete_feed_evidence"])
        self.assertIn("microphone_authored_feed_too_late", report["gate_failures"])
        self.assertIn("system_incomplete_authored_feed_evidence", report["gate_failures"])

    def test_single_xctest_failure_keeps_measurements_and_fails_report(self):
        self.completed.write_text("1 1\n")
        failed = replay_log(1, outcome="failed", mic="1.75").replace("1 failures", "1 failure")
        path = self.directory / "trial-1.log"
        path.write_text(failed)

        report = make_report(self.directory, 1)

        self.assertFalse(report["passed"])
        self.assertEqual(report["gate_failures"], ["failed_trials"])
        self.assertEqual(report["input_problems"], {})
        self.assertEqual(report["trials"]["failed_and_measured"], 1)
        self.assertEqual(report["tracks"]["microphone"]["controller_seconds_p95_nearest_rank"], 1.75)

        path.write_text(failed.replace("1 failure", "2 failure"))
        self.assertEqual(make_report(self.directory, 1)["input_problems"], {"invalid_trial_logs": 1})

    def test_short_run_is_diagnostic_even_for_matching_fixture_evidence(self):
        self.completed.write_text("1 0\n2 0\n")
        self.write_trial(1)
        self.write_trial(2)

        report = make_report(self.directory, 2)

        self.assertFalse(report["passed"])
        self.assertTrue(report["diagnostic_only"])
        self.assertFalse(report["gate_failures"])
        self.assertFalse(report["installed_ui_measured"])
        self.assertEqual(report["startup_model_word_coverage"]["required_word_hits"], 12)
        self.assertEqual(report["tracks"]["system"]["tail_coverage"], 1)

    def test_tail_delivery_distinguishes_feed_end_and_bounded_drain(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1)
        trial.write_text(trial.read_text().replace("drain_ms=137", "drain_ms=500"))

        report = make_report(self.directory, 1)

        self.assertEqual(report["gate_failures"], [])
        microphone = report["tracks"]["microphone"]
        self.assertEqual(microphone["tail_ready_by_feed_end_trials"], 0)
        self.assertEqual(microphone["tail_ready_after_bounded_drain_trials"], 1)
        system = report["tracks"]["system"]
        self.assertEqual(system["tail_ready_by_feed_end_trials"], 1)
        self.assertEqual(system["tail_ready_after_bounded_drain_trials"], 0)

        trial.write_text(
            trial.read_text().replace("at_feed_end=79920 measured=79920", "at_feed_end=79920 measured=110048")
        )
        self.assertEqual(make_report(self.directory, 1)["gate_failures"], ["system_invalid_tail_delivery_receipt"])

    def test_pinned_tail_delivery_requires_each_original_wav_end(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1)
        baseline = trial.read_text()
        exact = baseline.replace("at_feed_end=76800 measured=96000", "at_feed_end=76800 measured=86274")
        exact = exact.replace("at_feed_end=79920 measured=79920", "at_feed_end=78047 measured=78047")
        for raw, gates in (
            (exact, []),
            (exact.replace("measured=86274", "measured=86273"), ["microphone_tail_not_delivered"]),
            (exact.replace("at_feed_end=78047 measured=78047", "at_feed_end=78046 measured=78046"),
             ["system_tail_not_delivered"]),
            (baseline.replace("target=86274", "target=78047", 1).replace(
                "source=system target=78047", "source=system target=86274"
            ), ["microphone_invalid_tail_delivery_receipt", "system_invalid_tail_delivery_receipt"]),
        ):
            with self.subTest(gates=gates):
                trial.write_text(raw)
                self.assertEqual(make_report(self.directory, 1)["gate_failures"], gates)

    def test_tail_delivery_failures_keep_onset_timing(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1)
        baseline = trial.read_text()
        tail = next(line for line in baseline.splitlines() if line.startswith("TAIL_DELIVERY source=microphone"))
        for changed, gate in (
            ("", "microphone_missing_tail_delivery_receipt"),
            (f"{tail}\n{tail}", "microphone_invalid_tail_delivery_receipt"),
            (tail.replace("drain_ms=137", "drain_ms=oops"), "microphone_invalid_tail_delivery_receipt"),
            (tail.replace("target=86274", "target=76800"), "microphone_invalid_tail_delivery_receipt"),
            (tail.replace("measured=96000", "measured=118275"), "microphone_invalid_tail_delivery_receipt"),
            (tail.replace("at_feed_end=76800", "at_feed_end=96001"), "microphone_invalid_tail_delivery_receipt"),
            (tail.replace("measured=96000", "measured=76800"), "microphone_tail_not_delivered"),
            (tail.replace("drain_ms=137", "drain_ms=501"), "microphone_tail_drain_over_limit"),
            (tail.replace("source=microphone", "source=unknown"), "invalid_tail_delivery_receipts"),
        ):
            with self.subTest(gate=gate, changed=changed):
                trial.write_text(baseline.replace(tail, changed).replace("ending=true", "ending=false", 1))
                report = make_report(self.directory, 1)
                self.assertIn(gate, report["gate_failures"])
                self.assertIn("fixture_quality_shortfall", report["gate_failures"])
                self.assertEqual(report["trials"]["measured"], 1)
                microphone = report["tracks"]["microphone"]
                self.assertEqual(microphone["controller_seconds_p95_nearest_rank"], 1.25)
                self.assertEqual(microphone["tail_ready_after_bounded_drain_trials"], 0)

    def test_old_cold_log_keeps_onset_with_missing_tail_delivery(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1, cold=True)
        trial.write_text("\n".join(line for line in trial.read_text().splitlines()
                                   if not line.startswith("TAIL_DELIVERY")))

        report = make_report(self.directory, 1, cold=True)

        self.assertEqual(report["gate_failures"], [
            "microphone_missing_tail_delivery_receipt", "system_missing_tail_delivery_receipt",
        ])
        self.assertEqual(report["trials"]["measured"], 1)
        self.assertEqual(report["tracks"]["microphone"]["controller_seconds_p95_nearest_rank"], 1.25)

    def test_unassigned_tail_alongside_valid_tracks_is_diagnostic(self):
        self.completed.write_text("".join(f"{i} 0\n" for i in range(1, 21)))
        for i in range(1, 21):
            self.write_trial(i, cold=True)
        trial = self.directory / "trial-3.log"
        trial.write_text(trial.read_text() + "\nTAIL_DELIVERY source=other target=78047 at_feed_end=79920 measured=79920 drain_ms=10\n")

        report = make_report(self.directory, 20, cold=True)

        self.assertEqual(report["gate_failures"], ["invalid_tail_delivery_receipts"])
        self.assertTrue(report["diagnostic_only"])
        self.assertFalse(report["passed"])

    def test_old_pinned_cohort_with_block_targets_is_diagnostic(self):
        self.completed.write_text("".join(f"{index} 0\n" for index in range(1, 21)))
        for index in range(1, 21):
            log = replay_log(index, cold=True).replace("target=86274", "target=96000")
            log = log.replace("target=78047 at_feed_end=79920 measured=79920",
                              "target=96000 at_feed_end=96000 measured=96000")
            (self.directory / f"trial-{index}.log").write_text(log)

        report = make_report(self.directory, 20, cold=True)

        self.assertFalse(report["passed"])
        self.assertTrue(report["diagnostic_only"])
        self.assertEqual(report["gate_failures"], [
            "microphone_invalid_tail_delivery_receipt", "system_invalid_tail_delivery_receipt",
        ])
        self.assertEqual(report["trials"]["measured"], 20)
        self.assertEqual(report["tracks"]["system"]["controller_seconds_p95_nearest_rank"], 1.5)

    def test_premature_cold_tail_fails_without_discarding_onset(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1, cold=True)
        lines = trial.read_text().splitlines()
        tail = next(line for line in lines if line.startswith("TAIL_DELIVERY source=microphone"))
        lines.remove(tail)
        for premature in (tail, "TAIL_DELIVERY source=microphone malformed"):
            with self.subTest(premature=premature):
                trial.write_text("\n".join([premature, *lines]))
                report = make_report(self.directory, 1, cold=True)
                self.assertEqual(report["gate_failures"], ["microphone_invalid_tail_delivery_receipt"])
                self.assertEqual(report["trials"]["measured"], 1)
                self.assertEqual(report["tracks"]["microphone"]["controller_seconds_p95_nearest_rank"], 1.25)

    def test_full_rendered_cohort_is_diagnostic(self):
        self.completed.write_text("".join(f"{index} 0\n" for index in range(1, 21)))
        for index in range(1, 21):
            trial = self.write_trial(index)
            trial.write_text(trial.read_text().replace("fixtures=pinned", "fixtures=rendered"))

        report = make_report(self.directory, 20)

        self.assertTrue(report["diagnostic_only"])
        self.assertFalse(report["passed"])
        self.assertEqual(report["gate_failures"], ["missing_mixed_or_unpinned_inputs"])

    def test_cold_cli_requires_unprimed_suite_and_reports_requested_backend(self):
        self.completed.write_text("".join(f"{i} 0\n" for i in range(1, 21)))
        for i in range(1, 21):
            self.write_trial(i, cold=True, startup_metal="true")
        args = [sys.executable, "-B", str(Path(__file__).with_name("replay_report.py")), str(self.directory)]
        run = subprocess.run([*args, "--cold"], capture_output=True, text=True, check=True)
        report = json.loads(run.stdout)
        self.assertTrue(report["passed"])
        self.assertEqual(report["replay_mode"], "cold_fresh_process")
        self.assertTrue(report["requests_metal_during_replay"])
        self.assertEqual(report["startup_model_word_coverage"], {"status": "not_applicable"})
        self.assertEqual(report["trials"]["measured"], 20)
        warm = make_report(self.directory, 20)
        self.assertEqual(warm["replay_mode"], "warmed")
        self.assertEqual(warm["input_problems"], {"invalid_trial_logs": 20})
        mixed_backend = self.write_trial(20, cold=True)
        self.assertIn("missing_mixed_or_unpinned_inputs", make_report(self.directory, 20, cold=True)["gate_failures"])
        mixed_backend.write_text(replay_log(20))
        self.assertEqual(make_report(self.directory, 20, cold=True)["input_problems"], {"invalid_trial_logs": 1})

    def test_cold_rejects_missing_late_extra_or_mixed_evidence(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1, cold=True)
        cold = trial.read_text()
        for raw in (
            cold.replace(COLD_RECEIPT, ""),
            cold.replace(COLD_RECEIPT, "PREVIEW_COLD unprimed=false"),
            cold + COLD_RECEIPT + "\n",
            cold.replace(COLD_RECEIPT, "") + COLD_RECEIPT + "\n",
            cold + "PREVIEW_STARTUP requests_metal=false required_words=3/3 elapsed=0.55 seconds\n",
            cold + " Test Case '-[AppTests.SustainedLivePreviewTests extra]' started.\n",
            cold.replace("Executed 1 test", "Executed 2 tests", 1),
            cold.replace("COLD unprimed=true", "COLD unprimed=true unexpected=example"),
            cold.replace("PREVIEW_SERVICE source=system", "PREVIEW_SERVICE source=microphone"),
            cold.replace("max_inference_ms=201", "max_inference_ms=incomplete"),
            cold.replace("PREVIEW_SERVICE source=system", "OMITTED"),
            cold + "PREVIEW_EXTRA some_receipt\n",
        ):
            with self.subTest(raw=raw):
                trial.write_text(raw)
                self.assertEqual(make_report(self.directory, 1, cold=True)["input_problems"], {"invalid_trial_logs": 1})
        trial.write_text(replay_log(1) + COLD_RECEIPT + "\n")
        self.assertEqual(make_report(self.directory, 1)["input_problems"], {"invalid_trial_logs": 1})

    def test_cold_keeps_the_timing_words_and_queue_gates(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1, cold=True, mic="2.0")
        raw = trial.read_text().replace(BACKLOG_RECEIPT, "").replace("opening=true", "opening=false")
        trial.write_text("\n".join(line for line in raw.splitlines() if not line.startswith("AUTHORED_TIMING source=system")))
        self.assertEqual(make_report(self.directory, 1, cold=True)["gate_failures"], [
            "fixture_quality_shortfall", "missing_backlog_and_worker_fault_evidence",
            "system_incomplete_authored_feed_evidence", "system_missing_authored_stage_timing",
        ])

    def test_full_cohort_requires_consistent_inputs_and_correct_opening(self):
        self.completed.write_text("".join(f"{i} 0\n" for i in range(1, 21)))
        for i in range(1, 21):
            path = self.write_trial(i)
        raw = path.read_text()
        self.assertTrue(make_report(self.directory, 20)["passed"])
        for old, changed in (("a" * 64, "b" * 64), ("fixtures=pinned", "fixtures=rendered"),
                             ("model=tiny_c26419bb", "model=other"), ("opening=true", "opening=false"),
                             ("PREVIEW_INPUT", "OMITTED"), ("opening=true ", "")):
            with self.subTest(case=old):
                path.write_text(raw.replace(old, changed))
                self.assertFalse(make_report(self.directory, 20)["passed"])

    def test_missing_log_duration_and_exit_are_distinct(self):
        self.completed.write_text("1 0\n2 1\n")
        self.write_trial(1, mic="nil")
        self.write_trial(3)

        report = make_report(self.directory, 3)

        self.assertFalse(report["passed"])
        self.assertEqual(report["input_problems"]["missing_trial_logs"], 1)
        self.assertEqual(report["trials"]["failed"], 1)
        self.assertEqual(report["trials"]["missing_completion_status"], 1)
        self.assertEqual(report["trials"]["missing_measurement"], 2)
        self.assertEqual(report["tracks"]["microphone"]["missing_track_trials"], 1)
        self.assertEqual(report["tracks"]["microphone"]["missing_controller_trials"], 2)

    def test_requires_one_concurrent_queue_and_failure_receipt_per_replay(self):
        self.completed.write_text("1 0\n")
        path = self.write_trial(1)
        raw = path.read_text()
        path.write_text(raw.replace(BACKLOG_RECEIPT, ""))
        result = make_report(self.directory, 1)
        self.assertEqual(result["gate_failures"], ["missing_backlog_and_worker_fault_evidence"])
        self.assertEqual(result["trials"]["measured"], 1)
        for altered in (raw + BACKLOG_RECEIPT, raw.replace("pending_after=500", "pending_after=499"),
                        raw.replace("modelLoadFailed", "success"), raw.replace("governed_during_feed=1", "governed_during_feed=0")):
            with self.subTest(altered=altered):
                path.write_text(altered)
                self.assertEqual(make_report(self.directory, 1)["input_problems"], {"invalid_trial_logs": 1})

    def test_duplicate_rows_logs_and_receipts_are_inadmissible(self):
        self.completed.write_text("1 0\n1 0\n2 0\n3 0\n")
        first = self.write_trial(1)
        (self.directory / "trial-2.log").write_bytes(first.read_bytes())
        extra_marker = replay_log(3).splitlines()[-1]
        third = self.write_trial(3)
        third.write_text(third.read_text() + extra_marker + "\n")

        report = make_report(self.directory, 3)

        self.assertFalse(report["passed"])
        self.assertEqual(report["input_problems"]["duplicate_completion_rows"], 1)
        self.assertEqual(report["input_problems"]["duplicate_trial_logs"], 2)
        self.assertEqual(report["input_problems"]["invalid_trial_logs"], 1)
        self.assertEqual(report["trials"]["measured"], 0)

    def test_mixed_backend_and_xctest_status_fail(self):
        self.completed.write_text("1 0\n2 0\n")
        self.write_trial(1)
        self.write_trial(2, outcome="failed", startup_metal="true")

        report = make_report(self.directory, 2)

        self.assertFalse(report["passed"])
        self.assertIn("mixed_startup_backend_profiles", report["gate_failures"])
        self.assertIn("conflicting_trial_statuses", report["gate_failures"])
        self.assertEqual(report["trials"]["measured"], 2)

    def test_skipped_case_quality_and_other_suite_fail(self):
        self.completed.write_text("1 0\n2 0\n3 0\n")
        first = self.write_trial(1)
        first.write_text(first.read_text().replace("required_words=3/3", "required_words=2/3")
                         .replace("recall=1.0 ending=true", "recall=0.5 ending=false"))
        self.write_trial(2, outcome="skipped")
        third = self.write_trial(3)
        third.write_text(third.read_text() + "Test Suite 'OtherSuite' started at other.\n")

        report = make_report(self.directory, 3)

        self.assertFalse(report["passed"])
        self.assertIn("fixture_quality_shortfall", report["gate_failures"])
        self.assertIn("skipped_fixture_tests", report["gate_failures"])
        self.assertEqual(report["input_problems"]["invalid_trial_logs"], 1)
        self.assertEqual(report["tracks"]["system"]["minimum_word_recall"], 0.5)
        self.assertEqual(report["tracks"]["system"]["tail_retained_trials"], 1)

    def test_missing_stage_keeps_controller_observation_and_withholds_percentiles(self):
        self.completed.write_text("1 0\n")
        trial = self.write_trial(1)
        trial.write_text("\n".join(
            line for line in trial.read_text().splitlines()
            if not line.startswith("AUTHORED_TIMING source=microphone")
        ))

        report = make_report(self.directory, 1)

        self.assertEqual(report["gate_failures"], [
            "microphone_incomplete_authored_feed_evidence", "microphone_missing_authored_stage_timing",
        ])
        microphone = report["tracks"]["microphone"]
        self.assertEqual(microphone["missing_authored_stage_timing_trials"], 1)
        self.assertEqual(microphone["incomplete_authored_feed_evidence_trials"], 1)
        self.assertEqual(microphone["measured_controller_trials"], 1)
        self.assertIsNone(microphone["authored_stage_p95_nearest_rank"]["inference_ms"])
        self.assertIsNone(microphone["controller_seconds_p95_nearest_rank"])

    def test_rejects_invalid_or_repeated_timing_after_wrappers(self):
        self.completed.write_text("1 0\n")
        baseline = replay_log(1)
        trial = self.directory / "trial-1.log"
        for replacement in (
            baseline + "AUTHORED_TIMING source=system append_ms=100 inference_ms=1 max_feed_late_ms=0\n",
            baseline.replace("append_ms=100", "append_ms=60001"),
            baseline.replace("inference_ms=800", "inference_ms=-1"),
            baseline.replace("max_feed_late_ms=15", "max_feed_late_ms=0.5"),
            baseline.replace("source=system append_ms", "source=unknown append_ms"),
        ):
            with self.subTest(replacement=replacement):
                trial.write_text(replacement)
                self.assertEqual(make_report(self.directory, 1)["input_problems"], {"invalid_trial_logs": 1})

    def test_requires_complete_consistent_xctest_wrappers(self):
        self.completed.write_text("1 0\n")
        baseline = replay_log(1)
        lines = baseline.splitlines()
        trial = self.directory / "trial-1.log"
        for replacement in (
            "\n".join(lines[1:]),  # missing outer wrapper start
            "\n".join(lines[:11] + lines[12:]),  # missing outer wrapper finish
            baseline.replace("Selected tests' passed", "Selected tests' failed"),
            baseline.replace("0 failures (0 unexpected)", "1 failures (0 unexpected)"),
            baseline.replace("Executed 2 tests", "Executed 3 tests", 1),
            baseline + lines[0],
            baseline + f"Test Case '-[AppTests.{SUITE} unrelated]' started.\n",
        ):
            with self.subTest(replacement=replacement):
                trial.write_text(replacement)
                self.assertEqual(make_report(self.directory, 1)["input_problems"], {"invalid_trial_logs": 1})

    def test_cli_returns_only_aggregates_and_refuses_symlinked_receipt(self):
        self.completed.write_text("1 0\n2 0\nprivate-completion-text\n")
        valid = self.write_trial(1)
        valid.write_text(valid.read_text() + "/private/input-path and private-text\n")
        (self.directory / "trial-2.log").symlink_to(valid)
        result = subprocess.run(
            [sys.executable, "-B", str(Path(__file__).with_name("replay_report.py")),
             str(self.directory), "--expected", "2"],
            capture_output=True, text=True, check=False,
        )

        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr, "")
        self.assertNotIn("private-", result.stdout)
        self.assertNotIn(str(self.directory), result.stdout)
        report = json.loads(result.stdout)
        self.assertEqual(report["input_problems"]["invalid_trial_logs"], 1)
        self.assertEqual(report["input_problems"]["invalid_completion_rows"], 1)
        self.assertEqual(report["trials"]["measured"], 1)


if __name__ == "__main__":
    unittest.main()
