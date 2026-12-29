import json
import os
from pathlib import Path
import plistlib
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import cycle
from advice import AdviceTrigger


def sample(**hour):
    rows = dict.fromkeys(cycle.health.METRICS, 0)
    rows.update(hour)
    return {
        "status": "ok",
        "sources": {"microphone": {"last_recording_end_age_seconds": 4, "windows": {"1h": rows}}},
        "logs": {"status": "ok", "live_draft": {}},
        "resource_usage": {"status": "ok"},
        "global_backlog": {"pending_rows": 0, "needs_repair_rows": 0},
    }


RUNNING = {"status": "running", "binary_sha256": "0" * 64, "bundle_version": "1.0"}


def backlog(pending, repair):
    return {"pending_rows": pending, "needs_repair_rows": repair}


def dated_sample(now_ms, pending=4, repair=2, **dated):
    return {**sample(), "global_backlog": backlog(pending, repair),
            "dated_backlog": {"as_of_ms": now_ms, "before_observation": backlog(pending, repair), **dated}}


def review_samples():
    first = dated_sample(100250)
    second = dated_sample(120750, relative_to_previous={
        "as_of_ms": 100250, "before_observation": backlog(4, 2),
        "at_or_after_observation": backlog(0, 0),
    })
    earlier = {}
    for source in cycle.health.SOURCES:
        counts = dict.fromkeys(cycle.health.METRICS, 0)
        counts.update(recordings=8, words=5, quality_checked=2, words_awaiting_quality=3,
                      context_requested=1, context_outstanding=1)
        first["sources"][source] = {"last_recording_end_age_seconds": 4,
                                    "windows": {k: counts.copy() for k in cycle.health.WINDOWS}}
        earlier[source] = {k: counts.copy() for k in cycle.health.WINDOWS}
    second["previous_review_windows"] = {"as_of_ms": 100250, "sources": earlier}
    return first, second


class CycleTests(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.directory = self.root / "history"

    def observe(self, snapshot, *, app=RUNNING, now=100):
        with (patch.object(cycle, "source", return_value={"modified": True, "head": "a" * 40}),
              patch.object(cycle, "installed", return_value=app),
              patch.object(cycle.time, "time", return_value=now),
              patch.object(cycle.health, "collect", return_value=snapshot),
              patch.object(cycle.advice, "_check_auth", side_effect=AssertionError("unexpected check"))):
            return cycle.observe(self.directory, AdviceTrigger.NONE)

    def test_binds_install_to_process_independently_of_checkout(self):
        folder = self.root / "MacOS"
        folder.mkdir()
        binary = folder / "Retrace"
        binary.write_bytes(b"fixture only")
        (self.root / "Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": "1.2.3"}))
        processes = b" 222 " + os.fsencode(binary) + b"\n"
        with (patch.object(cycle, "APP", self.root), patch.object(cycle, "_command") as run,
              patch.object(cycle, "_bound_library", return_value="test-store")):
            run.return_value = processes
            receipt = cycle.installed()
            self.assertEqual(receipt["status"], "running")
            self.assertEqual(receipt["bundle_version"], "1.2.3")
            self.assertNotIn("fixture", json.dumps(receipt))
            run.return_value = processes * 2
            self.assertEqual(cycle.installed()["status"], "ambiguous")
            run.return_value = b"somewhere/else/Retrace\n"
            self.assertEqual(cycle.installed()["status"], "not_running")
            run.side_effect = lambda _: binary.write_bytes(b"replacement") and processes
            self.assertEqual(cycle.installed()["status"], "bundle_changed")

    def test_mapped_executable_and_open_library_must_both_match(self):
        db = self.root / "db"
        db.touch()
        binary = self.root.stat()
        fd = f"f4\nD{db.stat().st_dev:#x}\ni{db.stat().st_ino}\n".encode()
        image = f"ftxt\nD{binary.st_dev:#x}\ni{binary.st_ino}\n".encode()
        with patch.object(cycle, "DB", db), patch.object(cycle, "_command") as run:
            for records in (fd, image, fd + image.replace(b"ftxt", b"f8")):
                run.return_value = records
                self.assertIsNone(cycle._bound_library(b"12", binary))
            run.return_value = fd + image
            self.assertIsNotNone(cycle._bound_library(b"12", binary))

    def test_missing_process_or_replaced_store_cannot_supply_health(self):
        with patch.object(cycle, "source", return_value={}), patch.object(cycle, "installed") as app, \
                patch.object(cycle.health, "collect", return_value=sample()) as probe:
            app.return_value = {"status": "not_running"}
            result = cycle.observe(self.directory, AdviceTrigger.NONE)
            self.assertEqual(result["investigate"], ["verify_running_build"])
            probe.assert_not_called()
            app.side_effect = [RUNNING, {**RUNNING, "library_identity": "different"}]
            result = cycle.observe(self.directory, AdviceTrigger.NONE)
            self.assertEqual(result["sample"], {"status": "discarded"})

    def test_truncated_or_malformed_previous_result_loses_only_the_comparison(self):
        self.observe(sample())
        for payload in ('{"schema":', '[]', '{"sample": {}, "observed_at": 40}'):
            (self.directory / "latest.json").write_text(payload)
            result = self.observe(sample(), now=150)
            self.assertEqual(result["comparison"]["status"], "no_comparable_sample")
            self.assertEqual(result["sample"]["status"], "ok")

    def test_failed_review_receipt_is_a_finding_but_a_safe_veto_is_not(self):
        observed = sample()
        observed["logs"]["revision_checks"] = {"quality": {"kept": {"loss": 4}}}
        observed["logs"]["review_receipt_errors"] = {"failed": 0, "deferred": 1}
        self.assertNotIn("check_review_writes", self.observe(observed)["investigate"])
        observed["logs"]["review_receipt_errors"]["failed"] = 1
        self.assertIn("check_review_writes", self.observe(observed)["investigate"])

    def test_audio_persistence_failures_surface_even_with_a_recent_saved_recording(self):
        observed = sample()
        self.assertEqual(self.observe(observed)["investigate"], [])
        persistence = observed["logs"]["audio_persistence"] = {
            "media_save_failures": 0,
            "pending_row_registration_failures": 0,
            "fallback_invocations": 1,
            "immediate_transcription_errors": 0,
        }
        self.assertEqual(self.observe(observed)["investigate"], ["check_audio_persistence_fallback"])
        persistence["pending_row_registration_failures"] = 1
        self.assertEqual(self.observe(observed)["investigate"], ["check_pending_audio_registration"])
        persistence.update(media_save_failures=1, immediate_transcription_errors=1)
        self.assertEqual(self.observe(observed)["investigate"], [
            "check_audio_media_writes", "check_pending_audio_registration",
            "check_immediate_audio_transcription",
        ])

    def test_review_observations_distinguish_cancellation_causes_without_blocking(self):
        observed = sample()
        observed["logs"]["review_permits"] = {"started": 4, "released": 4, "revoked": 3}
        self.assertEqual(self.observe(observed)["review_observations"], [])
        observed["logs"]["review_release_elapsed_ms"] = {"samples": 4, "at_least_15s": 2, "max": 19_001}
        observed["logs"]["review_revocations_by_reason"] = {"timeout": 1}
        self.assertEqual(self.observe(observed)["review_observations"], [])
        observed["logs"]["review_revocations_by_reason"].update(input=1, liveSpeech=1, spool=1)
        observed["logs"]["review_turn_budget_exhaustions"] = 1
        result = self.observe(observed)
        self.assertEqual(result["review_observations"], [
            "review_turn_budget_exhausted", "review_revoked_for_input_or_live_speech",
            "review_revoked_for_other_reason",
        ])
        self.assertEqual(result["investigate"], [])
        self.assertEqual(result["acceptance"], "requires_matched_evidence")
        self.assertEqual(self.observe({**observed, "status": "privacy_blocked"})["review_observations"], [])

    def test_review_gaps_and_backlog_comparison_are_distinct(self):
        old = sample(recordings=3, words=3, words_awaiting_quality=2, quality_checked=1,
                     context_outstanding=1, context_checked=1)
        old["global_backlog"]["pending_rows"] = 95
        first = self.observe(old)
        self.assertEqual(first["investigate"], [
            "trace_recent_quality_wait", "trace_recent_context_wait", "measure_backlog_progress"])
        new = sample(words=3, quality_checked=3, context_checked=1)
        new["global_backlog"]["pending_rows"] = 90
        next_check = self.observe(new, now=120)
        self.assertEqual(next_check["investigate"], ["measure_backlog_progress"])
        self.assertEqual(next_check["comparison"]["net_row_change"]["pending_rows"], -5)
        self.assertEqual(next_check["comparison"]["elapsed_seconds"], 20)
        self.assertEqual(next_check["advice"]["decision"], "not_needed")
        self.assertEqual(json.loads((self.directory / "latest.json").read_bytes()), next_check)
        self.assertEqual(len(list(self.directory.glob("*.json"))), 3)
        self.assertTrue(all((f.stat().st_mode & 0o077) == 0 for f in self.directory.iterdir()))

    def test_quiet_hour_still_surfaces_older_transcription_work(self):
        snapshot = sample()
        windows = snapshot["sources"]["microphone"]["windows"]
        windows["24h"] = {
            **windows["1h"], "recordings": 1400, "words": 405, "words_awaiting_quality": 405,
            "context_requested": 31, "context_outstanding": 31, "other_pending": 930,
            "pending_without_words": 930,
        }
        result = self.observe(snapshot)
        self.assertEqual(result["investigate"], [
            "trace_older_quality_wait", "trace_older_context_wait", "check_older_saved_draft_coverage",
        ])
        self.assertEqual(result["schema"], 1)
        self.assertEqual(result["sample"], snapshot)
        self.assertEqual(result["acceptance"], "investigate")
        self.assertEqual(cycle.prioritise(RUNNING, {**snapshot, "status": "privacy_blocked"}),
                         ["respect_privacy_hold"])
        self.assertEqual(cycle.prioritise({"status": "not_running"}, snapshot), ["verify_running_build"])

    def test_recent_findings_come_first_and_older_counts_use_matching_sources(self):
        snapshot = sample(recordings=3, words=3, words_awaiting_quality=3)
        mic = snapshot["sources"]["microphone"]["windows"]
        system = sample()["sources"]["microphone"]
        system["windows"]["24h"] = {
            **system["windows"]["1h"], "recordings": 3, "words": 3, "words_awaiting_quality": 3,
        }
        snapshot["sources"]["system"] = system
        self.assertEqual(cycle.prioritise(RUNNING, snapshot), [
            "trace_recent_quality_wait", "trace_older_quality_wait",
        ])
        mic["24h"] = dict(mic["1h"])
        del system["windows"]["24h"]
        self.assertEqual(cycle.prioritise(RUNNING, snapshot), ["trace_recent_quality_wait"])

    def test_incomplete_or_invalid_windows_do_not_supply_older_findings(self):
        snapshot = sample(recordings=3, words=2, words_awaiting_quality=2)
        windows = snapshot["sources"]["microphone"]["windows"]
        hour = windows["1h"]
        day = {**hour, "recordings": 5, "words": 4, "words_awaiting_quality": 4}
        for bad_day in (
            None, [], {"words_awaiting_quality": 4},
            {**day, "words_awaiting_quality": True}, {**day, "words_awaiting_quality": -1},
            {**day, "words_awaiting_quality": "4"}, {**day, "words_awaiting_quality": 1},
            {**day, "recordings": 3}, {**day, "recordings": 4},
        ):
            with self.subTest(day=bad_day):
                windows["24h"] = bad_day
                self.assertEqual(cycle.prioritise(RUNNING, snapshot), ["trace_recent_quality_wait"])
        windows["24h"] = day
        hour["words_awaiting_quality"] = True
        self.assertEqual(cycle.prioritise(RUNNING, snapshot), [])

    def test_older_status_changes_are_visible_despite_offsetting_arrivals(self):
        self.observe(dated_sample(100250), now=100.250)
        new = dated_sample(120750, 4, 4, relative_to_previous={
            "as_of_ms": 100250, "before_observation": backlog(2, 3),
            "at_or_after_observation": backlog(2, 1),
        })
        with (patch.object(cycle, "source", return_value={}),
              patch.object(cycle, "installed", return_value=RUNNING),
              patch.object(cycle.time, "time", return_value=120.750),
              patch.object(cycle.health, "collect", return_value=new) as probe):
            result = cycle.observe(self.directory, AdviceTrigger.NONE)
        probe.assert_called_once_with(cycle.DB, cycle.LOGS, now=120.750, prior_as_of_ms=100250)
        self.assertEqual(result["comparison"]["net_row_change"], backlog(0, 2))
        self.assertEqual(result["comparison"]["dated_backlog"], {
            "prior_as_of_ms": 100250, "prior_older_rows": backlog(4, 2),
            "current_older_rows": backlog(2, 3), "current_rows_from_prior_observation": backlog(2, 1),
            "older_net_status_change": backlog(-2, 1),
        })

    def test_fixed_windows_distinguish_checks_from_promotion_and_arrivals(self):
        first, second = review_samples()
        for counts in first["sources"]["microphone"]["windows"].values():
            counts["recorder_marked_blank"] = 3
        for counts in second["previous_review_windows"]["sources"]["microphone"].values():
            counts.update(quality_checked=4, words_awaiting_quality=1, context_checked=1,
                          context_outstanding=0, quality_promoted=1, recorder_marked_blank=2)
        # The new rolling hour is empty. That alone cannot show completed reviews.
        self.observe(first, now=100.250)
        result = self.observe(second, now=120.750)
        self.assertNotIn("previous_review_windows", result["sample"])
        change = result["comparison"]["review_windows"]
        self.assertEqual(change["as_of_ms"], 100250)
        for label in cycle.health.WINDOWS:
            mic = change["net_change"]["microphone"][label]
            self.assertEqual(mic["recordings"], 0)
            self.assertEqual(mic["words_awaiting_quality"], -2)
            self.assertEqual(mic["quality_checked"], 2)
            self.assertEqual(mic["context_requested"], 0)
            self.assertEqual(mic["context_outstanding"], -1)
            self.assertEqual(mic["context_checked"], 1)
            self.assertEqual(mic["quality_promoted"], 1)
            self.assertEqual(mic["context_promoted"], 0)
            self.assertEqual(mic["recorder_marked_blank"], -1)
            self.assertFalse(any(change["net_change"]["system"][label].values()))

    def test_previous_window_metric_shape_withholds_only_fixed_window_comparison(self):
        first, second = review_samples()
        for source in first["sources"].values():
            for counts in source["windows"].values():
                counts.pop("recorder_marked_blank")
        second["sources"]["microphone"]["windows"]["1h"].update(
            recordings=2, recorder_marked_blank=1, other_pending=1, pending_without_words=1,
        )
        self.observe(first, now=100.250)
        result = self.observe(second, now=120.750)
        self.assertIn("dated_backlog", result["comparison"])
        self.assertNotIn("review_windows", result["comparison"])
        self.assertIn("check_saved_draft_coverage", result["investigate"])
        self.assertEqual(result["sample"]["sources"]["microphone"]["windows"]["1h"]["recorder_marked_blank"], 1)

    def test_a_blank_group_cannot_supply_any_transcription_metric(self):
        counts = dict.fromkeys(cycle.health.METRICS, 0)
        counts.update(recordings=1, recorder_marked_blank=1)
        self.assertTrue(cycle._valid_review_window(counts))
        for metric in counts.keys() - {"recordings", "recorder_marked_blank"}:
            with self.subTest(metric=metric):
                self.assertFalse(cycle._valid_review_window({**counts, metric: 1}))

    def test_invalid_review_counts_do_not_invalidate_backlog_or_publish_a_delta(self):
        for kind in ("stamp", "missing", "negative", "boolean", "excess", "request", "words", "nested",
                     "unexpected", "blank_and_words", "blank_and_waiting"):
            with self.subTest(kind=kind):
                first, second = review_samples()
                prior = first["sources"]["system"]["windows"]["15m"]
                fixed = second["previous_review_windows"]
                day = fixed["sources"]["microphone"]["24h"]
                if kind == "stamp":
                    fixed["as_of_ms"] += 1
                elif kind == "missing":
                    del prior["quality_checked"]
                elif kind == "negative":
                    day["quality_promoted"] = -1
                elif kind == "boolean":
                    prior["quality_checked"] = True
                elif kind == "excess":
                    day["context_checked"] = 9
                elif kind == "request":
                    day["context_outstanding"] = 2
                elif kind == "words":
                    day["words_awaiting_quality"] = 6
                elif kind == "nested":
                    prior["recordings"] = 9
                elif kind == "blank_and_words":
                    day["recorder_marked_blank"] = 4
                elif kind == "blank_and_waiting":
                    day.update(recorder_marked_blank=3, probable_quiet_pending=6)
                else:
                    prior["unexpected"] = "do not echo"
                self.observe(first, now=100.250)
                result = self.observe(second, now=120.750)
                self.assertIn("dated_backlog", result["comparison"])
                self.assertNotIn("review_windows", result["comparison"])
                self.assertNotIn("previous_review_windows", result["sample"])
                self.assertNotIn("do not echo", json.dumps(result))

    def test_fixed_windows_cannot_cross_installations(self):
        first, second = review_samples()
        self.observe(first, now=100.250)
        result = self.observe(second, now=120.750, app={**RUNNING, "bundle_version": "changed"})
        self.assertEqual(result["comparison"], {"status": "no_comparable_sample"})
        self.assertNotIn("previous_review_windows", result["sample"])

    def test_dated_comparison_withholds_unreliable_boundaries(self):
        for kind in ("missing", "malformed", "invalid_boundary", "interrupted", "too_old", "clock_reversed",
                     "changed_image", "failed_probe", "discarded", "boundary_mismatch"):
            with self.subTest(kind=kind):
                baseline = sample() if kind == "missing" else dated_sample(100750)
                if kind == "malformed":
                    baseline["dated_backlog"]["before_observation"] = backlog(True, 2)
                if kind == "invalid_boundary":
                    baseline["dated_backlog"]["as_of_ms"] = 99750
                self.observe(baseline, now=100.750)
                if kind == "interrupted":
                    (self.directory / ".checking").touch()
                now = {"too_old": 86500.751, "clock_reversed": 100.5}.get(kind, 101)
                bundle = dict(RUNNING, binary_sha256="1" * 64) if kind == "changed_image" else RUNNING
                after = dict(RUNNING, binary_sha256="2" * 64) if kind == "discarded" else bundle
                current = dated_sample(int(now * 1000), relative_to_previous={
                    "as_of_ms": 100100, "before_observation": backlog(4, 2),
                    "at_or_after_observation": backlog(0, 0),
                })
                if kind == "failed_probe":
                    current = {"status": "deadline_exceeded"}
                with (patch.object(cycle, "source", return_value={}),
                      patch.object(cycle, "installed", side_effect=[bundle, after]),
                      patch.object(cycle.time, "time", return_value=now),
                      patch.object(cycle.health, "collect", return_value=current) as probe):
                    result = cycle.observe(self.directory, AdviceTrigger.NONE)
                self.assertNotIn("dated_backlog", result["comparison"])
                expected = 100750 if kind in ("failed_probe", "discarded", "boundary_mismatch") else None
                self.assertEqual(probe.call_args.kwargs["prior_as_of_ms"], expected)
                if kind in ("too_old", "clock_reversed", "invalid_boundary"):
                    self.assertEqual(result["comparison"], {"status": "no_comparable_sample"})
                if kind in ("failed_probe", "discarded"):
                    self.assertNotIn("pending_rows", json.dumps(result))

    def test_only_comparable_samples_produce_changes(self):
        for kind in ("changed", "unavailable", "old", "clock_reset"):
            with self.subTest(kind=kind):
                self.observe(sample())
                app = dict(RUNNING, binary_sha256="1" * 64) if kind == "changed" else RUNNING
                data = {"status": "privacy_blocked"} if kind == "unavailable" else sample()
                now = {"old": 1000000, "clock_reset": 99}.get(kind, 101)
                result = self.observe(data, app=app, now=now)
                self.assertEqual(result["comparison"]["status"], "no_comparable_sample")
                if kind == "unavailable":
                    self.assertEqual(result["investigate"], ["respect_privacy_hold"])
                    self.assertNotIn("pending_rows", json.dumps(result))

    def test_interruption_resumes_without_reusing_incomplete_evidence(self):
        self.observe(sample())
        with patch.object(cycle, "installed", side_effect=RuntimeError), patch.object(cycle, "source"):
            with self.assertRaises(RuntimeError):
                cycle.observe(self.directory, AdviceTrigger.NONE)
        self.assertTrue((self.directory / ".checking").exists())
        result = self.observe(sample(), now=120)
        self.assertTrue(result["interrupted_previous_check"])
        self.assertEqual(result["comparison"]["status"], "no_comparable_sample")
        self.assertFalse((self.directory / ".checking").exists())
        self.assertEqual(result["acceptance"], "requires_matched_evidence")

    def test_no_competing_check_or_external_state_overwrite(self):
        with cycle.exclusive(self.directory):
            with self.assertRaises(BlockingIOError):
                self.observe(sample())
        protected = self.root / "external"
        protected.write_text("untouched")
        (self.directory / ".lock").unlink()
        (self.directory / ".lock").symlink_to(protected)
        with self.assertRaises(OSError):
            self.observe(sample())
        self.assertEqual(protected.read_text(), "untouched")
        self.directory.chmod(0o755)
        with self.assertRaises(PermissionError):
            self.observe(sample())

    def test_slow_draw_flag_uses_only_measured_draws_and_retains_sample_count(self):
        observed = sample()
        summaries = {"microphone.warm": {"sample_to_append": {"p95_ms": 2400}}}
        observed["logs"]["preview_summaries"] = summaries
        self.assertNotIn("trace_slow_visible_words", self.observe(observed)["investigate"])
        summaries["system.rollover"] = {"sample_to_draw": {"p95_ms": 2000, "samples": 1}}
        self.assertIn("trace_slow_visible_words", self.observe(observed)["investigate"])

    def test_missing_resource_data_never_reads_as_healthy(self):
        for status in ("unavailable", "partial"):
            observed = sample()
            observed["resource_usage"] = {"status": status}
            self.assertIn("check_resource_coverage", self.observe(observed)["investigate"])

    def test_recording_risk_and_preview_loss_come_before_review(self):
        snapshot = sample(recordings=5, other_pending=5, words_awaiting_quality=2)
        snapshot["sources"]["microphone"]["last_recording_end_age_seconds"] = 120
        snapshot["logs"] = {"status": "partial", "live_draft": {"overflows": 1, "resource_pressure": 2}}
        result = self.observe(snapshot)
        self.assertEqual(result["investigate"][:3], [
            "verify_recording_or_deliberate_pause", "trace_preview_loss", "trace_recent_quality_wait"])
        self.assertNotEqual(result["acceptance"], "accepted")
