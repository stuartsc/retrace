from contextlib import closing
from datetime import datetime, timezone
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

import health


NOW = 1_800_000_000
SCHEMA = """
CREATE TABLE audio_captures (
    id INTEGER PRIMARY KEY, start_time INTEGER, end_time INTEGER, source TEXT,
    transcript_status TEXT, transcription_pass INTEGER, quality_flags TEXT,
    text TEXT, batch_audio_path TEXT, audio_path TEXT, audio_variant TEXT
);
CREATE INDEX idx_audio_captures_time ON audio_captures(start_time, end_time);
CREATE INDEX idx_audio_captures_transcript_status ON audio_captures(transcript_status, start_time);
"""
RESOURCE_SCHEMA = """
CREATE TABLE daily_metrics (
    id INTEGER PRIMARY KEY, metricType TEXT NOT NULL, timestamp INTEGER NOT NULL, metadata TEXT
);
CREATE INDEX index_daily_metrics_on_type_timestamp ON daily_metrics(metricType, timestamp);
"""
MANAGER_ERROR = "[❌ ERROR] [Processing] AudioProcessingManager.swift:830"
MEDIA_SAVE_FAILED = "[AudioProcessingManager] Failed to save raw batch audio: "
PENDING_ROW_FAILED = "[AudioProcessingManager] Failed to insert raw batch DB record: "
FALLBACK = "[AudioProcessingManager] Raw audio persistence failed; using immediate legacy fallback"
IMMEDIATE_ERROR = "[AudioProcessingManager] Immediate batch transcription failed: "


class HealthTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.database = self.root / "a file?#.sqlite"
        self.logs = self.root / "logs"
        self.logs.mkdir()
        with closing(sqlite3.connect(self.database)) as db:
            db.executescript(SCHEMA)

    def add(self, age, *, source="microphone", status="transcribed", stage=1,
            flags=None, text="sensitive words", batch="private input batch", raw=None, variant="raw"):
        start = (NOW - age) * 1000
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute(
                "INSERT INTO audio_captures VALUES (NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (start, start + 100, source, status, stage, flags, text, batch, raw, variant),
            )

    def collect(self, **kwargs):
        return health._collect(self.database, self.logs, now=NOW, **kwargs)

    def test_backlog_split_keeps_exact_boundary_and_excludes_undated_or_future_rows(self):
        prior = (NOW - 20) * 1000
        for age in (21, 20, 19, 0, -1):
            self.add(age, status="pending")
        self.add(21, status="needs_repair")
        with closing(sqlite3.connect(self.database)) as db, db:
            for timestamp in (None, "invalid"):
                db.execute("INSERT INTO audio_captures(start_time, transcript_status) VALUES (?, 'pending')",
                           (timestamp,))
            db.execute("INSERT INTO audio_captures(start_time, transcript_status) VALUES (?, 'needs_repair')",
                       (prior - 0.5,))
        result = self.collect(prior_as_of_ms=prior)
        self.assertEqual(result["global_backlog"], {"pending_rows": 7, "needs_repair_rows": 2})
        self.assertEqual(result["dated_backlog"], {
            "as_of_ms": NOW * 1000,
            "before_observation": {"pending_rows": 3, "needs_repair_rows": 2},
            "relative_to_previous": {
                "as_of_ms": prior,
                "before_observation": {"pending_rows": 1, "needs_repair_rows": 2},
                "at_or_after_observation": {"pending_rows": 3, "needs_repair_rows": 0},
            },
        })

    def test_backlog_split_uses_the_same_read_snapshot_as_window_counts(self):
        self.add(20, status="pending")
        check_words = health._has_words
        with closing(sqlite3.connect(self.database)) as writer:
            writer.execute("PRAGMA journal_mode=WAL")

            def change_status(text):
                with writer:
                    writer.execute("UPDATE audio_captures SET transcript_status='transcribed'")
                return check_words(text)

            with patch.object(health, "_has_words", side_effect=change_status):
                result = self.collect(prior_as_of_ms=(NOW - 10) * 1000)
            self.assertEqual(result["sources"]["microphone"]["windows"]["1h"]["other_pending"], 1)
            self.assertEqual(result["previous_review_windows"]["sources"]["microphone"]["1h"]["other_pending"], 1)
            self.assertEqual(result["dated_backlog"]["relative_to_previous"]["before_observation"],
                             {"pending_rows": 1, "needs_repair_rows": 0})
            self.assertEqual(self.collect()["global_backlog"]["pending_rows"], 0)

    def test_invalid_prior_dates_never_split_the_backlog(self):
        for boundary in (None, True, "1", NOW * 1000, (NOW + 1) * 1000, (NOW - 86_401) * 1000):
            with self.subTest(boundary=boundary):
                result = self.collect(prior_as_of_ms=boundary)
                self.assertNotIn("relative_to_previous", result["dated_backlog"])
                self.assertNotIn("previous_review_windows", result)

    def test_previous_review_windows_keep_exact_bounds_and_report_current_receipts(self):
        prior = (NOW - 30) * 1000
        self.add(930, batch="fixed quarter", flags="word_review_v2,context_requested_v1")
        self.add(3630, source="system", batch="fixed hour")
        self.add(86430, batch="fixed day")
        self.add(86430, batch="outside fixed day")
        self.add(30, batch="at observation")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET start_time=start_time-1 WHERE batch_audio_path=?",
                       ("outside fixed day",))
        before = health._collect(self.database, self.logs, now=NOW - 30)
        self.add(30, batch="later arrival", stage=3)
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET start_time=start_time+1 WHERE batch_audio_path=?",
                       ("later arrival",))
            db.execute("UPDATE audio_captures SET transcription_pass=3 WHERE batch_audio_path=?", ("fixed quarter",))
            db.execute("UPDATE audio_captures SET transcription_pass=2 WHERE batch_audio_path=?", ("fixed hour",))

        result = self.collect(prior_as_of_ms=prior)
        expected = {source: data["windows"] for source, data in before["sources"].items()}
        self.assertEqual([counts["recordings"] for counts in expected["microphone"].values()], [2, 2, 3])
        self.assertEqual([counts["recordings"] for counts in expected["system"].values()], [0, 1, 1])
        for counts in expected["microphone"].values():
            self.assertEqual(counts["context_outstanding"], 1)
            counts.update(context_checked=1, context_outstanding=0, context_promoted=1)
        for label in ("1h", "24h"):
            counts = expected["system"][label]
            self.assertEqual(counts["words_awaiting_quality"], 1)
            counts.update(quality_checked=1, words_awaiting_quality=0, quality_promoted=1)
        fixed = result["previous_review_windows"]
        self.assertEqual(fixed, {"as_of_ms": prior, "sources": expected})
        self.assertEqual(result["sources"]["microphone"]["windows"]["24h"]["context_promoted"], 2)
        self.assertEqual(result["sources"]["microphone"]["windows"]["15m"]["context_promoted"], 1)
        for private in ("sensitive words", "fixed quarter", "fixed day", "later arrival"):
            self.assertNotIn(private, json.dumps(fixed))

    def test_slow_optional_comparison_keeps_current_readings_logs_and_privacy_fence(self):
        with closing(sqlite3.connect(self.database)) as db, db:
            db.executemany("INSERT INTO audio_captures(start_time, source, text, audio_path) "
                           "VALUES (?, 'microphone', 'sentinel test', ?)",
                           [((NOW - 60) * 1000, f"test-{n}") for n in range(200)])
            db.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        read = health._read_window_sources
        prior = (NOW - 10) * 1000
        now = 100.0

        def expire_second_read(db, end, deadline):
            nonlocal now
            if end == prior:
                now += 1.0
            return read(db, end, deadline)

        with (patch.object(health, "_read_window_sources", side_effect=expire_second_read),
              patch.object(health.time, "monotonic", side_effect=lambda: now)):
            sample = self.collect(prior_as_of_ms=prior)
            self.assertEqual(sample["status"], "ok")
            self.assertNotIn("previous_review_windows", sample)
            self.assertEqual(sample["sources"]["microphone"]["windows"]["1h"]["words"], 200)
            self.assertIn("relative_to_previous", sample["dated_backlog"])
            self.assertIn("logs", sample)

            def hold(*_):
                with closing(sqlite3.connect(self.database)) as db, db:
                    db.execute("INSERT INTO retrace_audio_privacy_interval VALUES ('held')")
                return {"status": "ok"}

            with patch.object(health, "_read_logs", side_effect=hold):
                self.assertEqual(self.collect(prior_as_of_ms=prior), {"status": "privacy_blocked"})

    def test_previous_review_windows_are_absent_in_every_profile(self):
        self.add(20)
        for profile in ("profile_pending", "profile_repairs", "profile_reviews"):
            with self.subTest(profile=profile):
                result = self.collect(prior_as_of_ms=(NOW - 10) * 1000, **{profile: True})
                self.assertEqual(result["status"], "ok")
                self.assertNotIn("previous_review_windows", result)

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "Mac sandbox required")
    def test_split_passes_through_protected_helper(self):
        self.add(20, status="pending")
        result = health.collect(self.database, self.logs, now=NOW, prior_as_of_ms=(NOW - 10) * 1000)
        self.assertEqual(result["dated_backlog"]["relative_to_previous"]["before_observation"],
                         {"pending_rows": 1, "needs_repair_rows": 0})
        self.assertEqual(result["previous_review_windows"]["sources"]["microphone"]["15m"]["other_pending"], 1)

    def test_pending_profile_classifies_every_row_at_exact_age_boundaries(self):
        with patch.object(health, "_read_logs", side_effect=AssertionError("logs accessed")), \
             patch.object(health, "_read_resource_usage", side_effect=AssertionError("telemetry accessed")), \
             patch.object(health, "_has_words", side_effect=AssertionError("text accessed")):
            empty = self.collect(profile_pending=True)
            self.assertEqual(empty["pending_rows"], 0)
            self.assertTrue(all(not any(bucket.values()) for bucket in empty["age_buckets"].values()))

            rows = (
                (0, None, "private/audio/batch_first"),
                (900, "pending_low_energy_v1", "private/audio/batch_hint"),
                (900.001, "pending_low_energy_v1,unknown-private-flag", "private/audio/batch_mixed"),
                (86_400, "windowed_recording_excerpt_v1", "private/audio/batch_excerpt"),
                (86_400.001, "windowed_recording_excerpt_v1,unknown-private-flag", "private/audio/batch_mixed"),
                (604_800, "not_pending_low_energy_v1", "private/audio/batch_old"),
                (604_800.001, None, "private/audio/other"),
                (-0.001, None, "private/audio/batch_clock"),
            )
            for age, flags, path in rows:
                self.add(age, status="pending", source="private source", flags=flags, raw=path)
            self.add(10, status="needs_repair", raw="private/audio/batch_repair")
            self.add(10, status="needs_review", flags="windowed_recording_excerpt_v1")
            with closing(sqlite3.connect(self.database)) as db, db:
                for start in (None, "invalid date", sqlite3.Binary(b"bad"), NOW * 1000 - 0.5,
                              health.MIN_UNIX_SECONDS * 1000 - 1, health.MAX_UNIX_SECONDS * 1000 + 1000):
                    db.execute("INSERT INTO audio_captures(start_time, transcript_status) VALUES (?, 'pending')",
                               (start,))
            result = self.collect(profile_pending=True)

        self.assertEqual(set(result), {"status", "pending_rows", "age_buckets"})
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["pending_rows"], 14)
        kinds = ("unclassified_batch", "low_energy_hint", "saved_excerpt", "other_pending")
        self.assertEqual(result["age_buckets"], {age: dict(zip(kinds, counts)) for age, counts in {
            "up_to_15m": (1, 1, 0, 0),
            "over_15m_to_24h": (1, 0, 1, 0),
            "over_24h_to_7d": (2, 0, 0, 0),
            "over_7d": (0, 0, 0, 1),
            "undated_or_invalid": (0, 0, 0, 6),
            "future": (1, 0, 0, 0),
        }.items()})

    def test_pending_profile_uses_index_and_no_temporary_sort(self):
        with closing(sqlite3.connect(self.database)) as db, db:
            detail = " ".join(row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + health.PENDING_PROFILE_QUERY,
                dict.fromkeys(("minimum", "maximum", "now", "quarter", "day", "week"), 0),
            ))
            self.assertIn("SEARCH main.audio_captures USING INDEX idx_audio_captures_transcript_status", detail)
            self.assertNotIn("TEMP B-TREE", detail)
            self.assertIn("CO-ROUTINE pending", detail)
            db.execute("DROP INDEX idx_audio_captures_transcript_status")
        self.assertEqual(self.collect(profile_pending=True), {"status": "database_unavailable"})

    def test_pending_profile_checks_privacy_before_and_after_aggregation(self):
        self.add(15, status="pending")
        profile = health._read_pending_profile
        with closing(sqlite3.connect(self.database)) as writer, writer:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")

        def hold_after_read(*args):
            result = profile(*args)
            self.assertEqual(result["pending_rows"], 1)
            with closing(sqlite3.connect(self.database)) as writer, writer:
                writer.execute("INSERT INTO retrace_audio_privacy_interval VALUES ('held')")
            return result

        with patch.object(health, "_read_pending_profile", side_effect=hold_after_read) as read:
            self.assertEqual(self.collect(profile_pending=True), {"status": "privacy_blocked"})
            self.assertEqual(self.collect(profile_pending=True), {"status": "privacy_blocked"})
            read.assert_called_once()

    def test_pending_profile_times_out_without_partial_counts_or_fallback(self):
        busy_query = ("WITH RECURSIVE busy(x) AS (VALUES (0) UNION ALL SELECT x + 1 FROM busy) "
                      "SELECT count(*) FROM busy")
        with patch.object(health, "PENDING_PROFILE_QUERY", busy_query), \
             patch.object(health, "TOTAL_BUDGET_SECONDS", 0.3):
            self.assertEqual(self.collect(profile_pending=True), {"status": "deadline_exceeded"})
        with patch.object(health.subprocess, "run", side_effect=subprocess.TimeoutExpired("probe", 4)) as run, \
             patch.object(health.sqlite3, "connect") as db:
            self.assertEqual(health.collect(self.database, None, profile_pending=True),
                             {"status": "deadline_exceeded"})
            self.assertEqual(run.call_args.kwargs["timeout"], health.TOTAL_BUDGET_SECONDS + 1)
            db.assert_not_called()

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "Mac sandbox required")
    def test_pending_profile_cli_uses_protected_helper_without_log_directory(self):
        self.add(0, status="pending", raw="private/audio/batch_test")
        run = subprocess.run([sys.executable, "-B", health.__file__, "--database", str(self.database),
                              "--profile-pending"], capture_output=True, check=True, timeout=6)
        profile = json.loads(run.stdout)
        self.assertEqual(profile["pending_rows"], 1)
        self.assertEqual(set(profile), {"status", "pending_rows", "age_buckets"})
        self.assertEqual(run.stderr, b"")

    def test_broken_text_does_not_hide_the_rest_of_the_recordings(self):
        self.add(20, raw="batch_ok", batch=None)
        self.add(10, raw="batch_bad", batch=None, status="needs_repair", flags="first_pass_repair_pending_v1")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET text=CAST(x'ff' AS TEXT) WHERE audio_path='batch_bad'")
        result = self.collect()
        self.assertEqual(result["status"], "ok")
        window = result["sources"]["microphone"]["windows"]["15m"]
        self.assertEqual((window["recordings"], window["words"]), (2, 1))
        if sqlite3.sqlite_version_info >= (3, 43, 0):
            repairs = self.collect(profile_repairs=True)
            self.assertEqual(repairs["age_buckets"]["up_to_15m"]["first_pass_repair_unchecked"], 1)
            self.assertEqual(repairs["needs_repair_rows"], 1)

    def test_repair_profile_requires_safe_byte_check_without_limiting_pending_profile(self):
        with patch.object(health.sqlite3, "sqlite_version_info", (3, 42, 0)):
            self.assertEqual(self.collect(profile_repairs=True), {"status": "sqlite_upgrade_required"})
            self.assertEqual(self.collect(profile_pending=True)["status"], "ok")

    def test_word_filter_uses_database_encoding_for_bounded_bytes(self):
        for encoding in ("UTF-8", "UTF-16le", "UTF-16be"):
            with self.subTest(encoding=encoding):
                self.database = self.root / f"{encoding}.sqlite"
                with closing(sqlite3.connect(self.database)) as db:
                    db.execute(f"PRAGMA encoding='{encoding}'")
                    db.executescript(SCHEMA)
                self.add(20, raw="batch_a", batch=None, text="[silence]", status="needs_repair")
                self.add(10, raw="batch_b", batch=None, text="今日", status="needs_repair")
                self.assertEqual(self.collect()["sources"]["microphone"]["windows"]["15m"]["words"], 1)
                if sqlite3.sqlite_version_info >= (3, 43, 0):
                    counts = self.collect(profile_repairs=True)["age_buckets"]["up_to_15m"]
                    self.assertEqual((counts["other_repair_without_words"], counts["other_repair_with_words"]), (1, 1))

    @unittest.skipIf(sqlite3.sqlite_version_info < (3, 43, 0), "Repair profile requires SQLite octet_length")
    def test_repair_profile_classifies_exact_flags_path_shapes_and_ages(self):
        repair = "first_pass_repair_pending_v1"
        excerpt = "windowed_recording_excerpt_v1"
        path = "private/audio/batch_test"
        byte_limit = "好" + "a" * 32765
        with patch.object(health, "_read_logs", side_effect=AssertionError("profile read logs")), \
             patch.object(health, "_has_words", wraps=health._has_words) as words:
            empty = self.collect(profile_repairs=True)
            self.assertEqual(empty["needs_repair_rows"], 0)
            self.assertEqual(sum(sum(bucket.values()) for bucket in empty["age_buckets"].values()), 0)
            for age, raw, flags, text in (
                (0, None, repair, "unlinked phrase"),
                (900, "private/audio/plain.aac", excerpt, "unlinked excerpt"),
                (900, path, excerpt, "linked excerpt"),
                (901, path, f"other,{repair},keep", "本日"),
                (86400, path, repair, "[silence]"),
                (86400, path, repair, "好" + "a" * 32766),
                (86401, path, repair + "_old", byte_limit),
                (86401, path, f"{excerpt},other", "saved prose"),
                (604800, path, " " + repair, "[_tt_24]"),
                (604801, path, None, sqlite3.Binary(b"binary content")),
                (604801, path, repair, None),
                (-1, "private/audio/batchX", None, "future phrase"),
            ):
                self.add(age, status="needs_repair", flags=flags, text=text, batch=path, raw=raw)
            self.add(10, status="pending", raw=path, text="ignored phrase")
            self.add(10, status="needs_review", raw=path)
            with closing(sqlite3.connect(self.database)) as db, db:
                for start in (None, "invalid", NOW * 1000 - 0.5, health.MAX_UNIX_SECONDS * 1000 + 1000):
                    db.execute("INSERT INTO audio_captures(start_time, transcript_status) VALUES (?, 'needs_repair')",
                               (start,))
            result = self.collect(profile_repairs=True)

        self.assertCountEqual([call.args[0] for call in words.call_args_list],
                              ["本日", "[silence]", byte_limit, "saved prose", "[_tt_24]", "future phrase"])
        self.assertEqual(set(result), {"status", "needs_repair_rows", "age_buckets"})
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["needs_repair_rows"], 16)
        kinds = ("no_automatic_batch_path", "saved_excerpt", "first_pass_repair_with_words",
                 "first_pass_repair_without_words", "other_repair_with_words", "other_repair_without_words",
                 "first_pass_repair_unchecked", "other_repair_unchecked")
        self.assertEqual(result["age_buckets"], {age: dict(zip(kinds, counts)) for age, counts in {
            "up_to_15m": (2, 1, 0, 0, 0, 0, 0, 0),
            "over_15m_to_24h": (0, 0, 1, 1, 0, 0, 1, 0),
            "over_24h_to_7d": (0, 0, 0, 0, 2, 1, 0, 0),
            "over_7d": (0, 0, 0, 1, 0, 0, 0, 1),
            "undated_or_invalid": (4, 0, 0, 0, 0, 0, 0, 0),
            "future": (0, 0, 0, 0, 1, 0, 0, 0),
        }.items()})

    @unittest.skipIf(sqlite3.sqlite_version_info < (3, 43, 0), "Repair profile requires SQLite octet_length")
    def test_repair_profile_checks_privacy_before_and_after_aggregation(self):
        self.add(15, status="needs_repair", raw="private/audio/batch_test")
        profile = health._read_repair_profile
        with closing(sqlite3.connect(self.database)) as writer, writer:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")

        def hold_after_read(*args):
            result = profile(*args)
            self.assertEqual(result["needs_repair_rows"], 1)
            with closing(sqlite3.connect(self.database)) as writer, writer:
                writer.execute("INSERT INTO retrace_audio_privacy_interval VALUES ('held')")
            return result

        with patch.object(health, "_read_repair_profile", side_effect=hold_after_read) as read:
            self.assertEqual(self.collect(profile_repairs=True), {"status": "privacy_blocked"})
            self.assertEqual(self.collect(profile_repairs=True), {"status": "privacy_blocked"})
            read.assert_called_once()

    def test_repair_profile_times_out_without_partial_counts_or_fallback(self):
        busy_query = ("WITH RECURSIVE busy(x) AS (VALUES (0) UNION ALL SELECT x + 1 FROM busy) "
                      "SELECT count(*) FROM busy")
        with patch.object(health, "REPAIR_PROFILE_QUERY", busy_query), \
             patch.object(health, "TOTAL_BUDGET_SECONDS", 0.3):
            self.assertEqual(self.collect(profile_repairs=True), {"status": "deadline_exceeded"})
        for failure, status in ((subprocess.TimeoutExpired("probe", 4), "deadline_exceeded"),
                                (FileNotFoundError(), "protected_probe_unavailable")):
            with self.subTest(status=status), patch.object(health.subprocess, "run", side_effect=failure), \
                 patch.object(health.sqlite3, "connect") as db:
                self.assertEqual(health.collect(self.database, None, profile_repairs=True), {"status": status})
                db.assert_not_called()

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "Mac sandbox required")
    @unittest.skipIf(sqlite3.sqlite_version_info < (3, 43, 0), "Repair profile requires SQLite octet_length")
    def test_repair_profile_cli_uses_protected_helper_and_rejects_both_profiles(self):
        self.add(0, status="needs_repair", flags="first_pass_repair_pending_v1", raw="private/audio/batch_test")
        command = [sys.executable, "-B", health.__file__, "--database", str(self.database), "--profile-repairs"]
        run = subprocess.run(command, capture_output=True, check=True, timeout=6)
        profile = json.loads(run.stdout)
        self.assertEqual(set(profile), {"status", "needs_repair_rows", "age_buckets"})
        self.assertEqual(profile["needs_repair_rows"], 1)
        self.assertEqual(sum(bucket["first_pass_repair_with_words"] for bucket in profile["age_buckets"].values()), 1)
        self.assertEqual(run.stderr, b"")
        conflicting = subprocess.run(command + ["--profile-pending"], capture_output=True, timeout=6)
        self.assertEqual(conflicting.returncode, 2)
        self.assertEqual(conflicting.stdout, b"")

    def test_review_profile_matches_window_cohorts_and_uses_disjoint_quality_categories(self):
        native = "native_first_pass_pending_v1"
        excerpt = "windowed_excerpt_without_full_text_v1"
        local = "retained_local_draft_v1"
        self.add(86400, batch="day boundary with private path")
        self.add(86401, batch="day boundary with private path", stage=3)
        self.add(100, batch="day boundary with private path", text="[blank_audio]")
        self.add(200, batch=None, raw="day boundary with private path", status="needs_repair")
        self.add(300, batch=None, raw="private repair", status="needs_repair", flags=native)
        self.add(310, batch=None, raw="private native repair", status="needs_repair",
                 flags=f"{native},first_pass_repair_pending_v1")
        self.add(311, batch=None, raw="private native repair", status="needs_repair")
        self.add(320, batch=None, raw="private wordless repair", status="needs_repair", text="[silence]")
        self.add(321, batch=None, raw="private wordless repair", status="pending")
        self.add(400, batch=None, raw="private draft", status="needs_review", flags=native)
        self.add(500, batch=None, raw="private excerpt", status="needs_review", flags=excerpt)
        self.add(510, batch=None, raw="private locally retained", status="needs_review", flags=local)
        self.add(520, batch=None, raw="private competing flags", status="needs_review", flags=f"{native},{local}")
        self.add(530, batch=None, raw="private competing excerpt", status="needs_review", flags=f"{excerpt},{local}")
        self.add(540, batch=None, raw="private unfinished excerpt", status="needs_review",
                 flags=f"{excerpt},first_pass_repair_pending_v1")
        self.add(550, batch=None, raw="private conflicting rows", status="needs_review", flags=local)
        self.add(550, batch=None, raw="private conflicting rows", status="needs_review", flags=excerpt)
        self.add(600, batch=None, raw="private other draft", status="needs_review", flags=f"almost_{native},{local}_extra")
        self.add(700, batch="private unclear status", status="private unknown status", flags="private arbitrary flag")
        self.add(800, batch="private promoted", stage=1)
        self.add(801, batch="private promoted", stage=2, text="")
        self.add(900, batch="private context checked", stage=3)
        self.add(1000, batch="private retained wording", flags="word_review_v2")
        self.add(1100, batch="private unknown pass", stage=0)
        self.add(1200, batch="private unset pass", stage=None)
        self.add(1300, batch=None, raw=None)
        self.add(1400, batch=None, raw=None)
        self.add(0, batch="day boundary with private path", source="system")
        self.add(-1, batch="private future")
        self.add(1, batch="private nonnative", source="word")
        self.add(700, batch="private oversized text", text="private char " * 3000)
        self.add(720, batch="private binary text", text=b"private bytes")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET text=CAST(X'FF' AS TEXT) WHERE batch_audio_path=?",
                       ("private binary text",))

        normal = self.collect()["sources"]
        with patch.object(health, "_read_logs", side_effect=AssertionError("profile read logs")), \
             patch.object(health, "_read_resource_usage", side_effect=AssertionError("profile read resources")), \
             patch.object(health, "BACKLOG_QUERY", "invalid SQL that cannot run"):
            profile = self.collect(profile_reviews=True)
        self.assertEqual(set(profile), {"status", "sources"})
        self.assertEqual(profile["status"], "ok")
        mic = profile["sources"]["microphone"]
        self.assertEqual(mic["recordings_by_highest_saved_pass"], {
            "first_pass": 18, "second_pass": 1, "third_or_later_pass": 1, "unknown_pass": 2,
        })
        self.assertEqual(mic["words_awaiting_quality_by_kind"], {
            "batched_sentence": 1, "needs_repair": 3, "native_retained_needs_review": 1,
            "reviewed_excerpt": 1, "retained_local": 1, "other_retained_needs_review": 5, "other": 2,
        })
        self.assertEqual(mic["words_awaiting_quality_repair_by_kind"], {
            "native_first_pass_with_words": 1, "other_with_words": 1, "without_repair_row_words": 1,
        })
        for source, counts in profile["sources"].items():
            for metric in ("recordings", "words_awaiting_quality", "context_outstanding"):
                self.assertEqual(counts[metric], normal[source]["windows"]["24h"][metric])
            self.assertEqual(counts["recordings"], sum(counts["recordings_by_highest_saved_pass"].values()))
            self.assertEqual(counts["words_awaiting_quality"], sum(counts["words_awaiting_quality_by_kind"].values()))
            self.assertEqual(counts["words_awaiting_quality_by_kind"]["needs_repair"],
                             sum(counts["words_awaiting_quality_repair_by_kind"].values()))
            self.assertEqual(counts["context_outstanding"], sum(counts["context_outstanding_by_neighbor"].values()))
            for kind, count in counts["context_outstanding_by_neighbor"].items():
                self.assertEqual(count, sum(anchor[kind] for anchor in counts["context_outstanding_by_anchor"].values()))
        encoded = json.dumps(profile)
        for private in ("private", "sensitive words", "native_first_pass_pending_v1", str(NOW)):
            self.assertNotIn(private, encoded)

    def test_review_profile_classifies_potential_context_without_conflating_nearby_rows(self):
        requested = "word_review_v2,context_requested_v1"
        self.add(86400, batch=None, raw="edge target", status="needs_review", flags=requested)
        self.add(86430, batch="earlier at 30s outside target cohort")

        self.add(200, batch="first target", flags=requested)
        self.add(190, batch="first target", flags=requested)
        self.add(201, batch="earlier overlapping sentence")
        self.add(170, batch="also following")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET end_time=? WHERE batch_audio_path=?",
                       ((NOW - 196) * 1000, "earlier overlapping sentence"))

        self.add(400, batch="second target", flags=requested)
        self.add(370, batch="following at 30s")
        self.add(430.001, batch="too far earlier")

        self.add(600, batch="third target", flags=requested)
        self.add(600, batch="tied start")
        self.add(595, batch="third target")
        self.add(601, batch="wrong source", source="system")
        self.add(602, batch="pending neighbor", status="pending")
        self.add(603, batch="cue neighbor", text="[silence]")
        self.add(604, batch="oversized neighbor", text="sensitive words " * 2400)
        self.add(605, batch="bad end neighbor")
        self.add(606, batch="bad encoding neighbor")
        self.add(607, batch=None, raw="raw only neighbor")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET end_time=start_time WHERE batch_audio_path=?", ("bad end neighbor",))
            db.execute("UPDATE audio_captures SET text=CAST(X'FF' AS TEXT) WHERE batch_audio_path=?",
                       ("bad encoding neighbor",))

        self.add(800, batch=None, raw=None, flags=requested)
        self.add(805, batch="independent but anchor unlinked")
        self.add(900, batch="checked in same group", flags=requested)
        self.add(899, batch="checked in same group", stage=2, flags="word_review_v2")
        self.add(1000, batch="context already checked", flags=f"{requested},context_review_v1")
        self.add(1100, batch="inexact flag", flags="word_review_v2,context_requested_v1_extra")
        self.add(1200, source="system", batch="same source target", flags="context_requested_v1", stage=2)
        self.add(1201, source="system", batch="same source earlier")
        self.add(0, source="system", batch="newest target", flags=requested)
        self.add(-1, source="system", batch="future neighbor")

        normal = self.collect()["sources"]
        profile = self.collect(profile_reviews=True)["sources"]
        self.assertEqual(profile["microphone"]["context_outstanding_by_neighbor"], {
            "potential_earlier": 2, "potential_following_only": 1, "no_potential_nearby": 2,
        })
        self.assertEqual(profile["system"]["context_outstanding_by_neighbor"], {
            "potential_earlier": 1, "potential_following_only": 0, "no_potential_nearby": 1,
        })
        for source, counts in profile.items():
            self.assertEqual(counts["context_outstanding"], normal[source]["windows"]["24h"]["context_outstanding"])

    def test_review_profile_deduplicates_the_full_range_including_cross_day_receipts(self):
        week = 7 * 86400
        self.add(0, batch="private same recording")
        self.add(86401, batch="private same recording", flags="word_review_v2")
        self.add(week, batch="private same recording", stage=2)
        self.add(week, batch="private seven day edge")
        self.add(week + 0.001, batch="private just outside")
        self.add(-0.001, batch="private future")
        self.add(86401, batch="private same recording", source="system")

        day = self.collect(profile_reviews=True)
        self.assertEqual(day, self.collect(profile_reviews=True, review_days=1))
        self.assertEqual(day["sources"]["microphone"]["unchecked_pass_one_without_junk_flag"], 1)
        result = self.collect(profile_reviews=True, review_days=7)
        self.assertEqual(result["status"], "ok")
        mic = result["sources"]["microphone"]
        system = result["sources"]["system"]
        self.assertEqual(mic["recordings"], 2)
        self.assertEqual(mic["recordings_by_highest_saved_pass"], {
            "first_pass": 1, "second_pass": 1, "third_or_later_pass": 0, "unknown_pass": 0,
        })
        self.assertEqual(mic["words_awaiting_quality"], 1)
        self.assertEqual(mic["unchecked_pass_one_without_junk_flag"], 1)
        self.assertEqual(system["recordings"], 1)
        self.assertEqual(system["unchecked_pass_one_without_junk_flag"], 1)
        encoded = json.dumps(result)
        for private in ("private", "sensitive words", "word_review_v2", str(NOW)):
            self.assertNotIn(private, encoded)

    def test_review_profile_splits_unchecked_pass_one_words_with_exact_junk_markers(self):
        self.add(10, batch="private by status", status="probable_junk")
        self.add(20, batch="private by token", flags="variant:raw,junk_pattern,attempts:1")
        self.add(21, batch="private by token", status="probable_junk", flags="junk_pattern")
        self.add(30, batch="private mixed recording", status="probable_junk")
        self.add(31, batch="private mixed recording", flags="junk_pattern")
        self.add(86401, batch="private mixed recording")
        self.add(40, batch="private similar tokens", flags="almost_junk_pattern,junk_pattern_extra")
        self.add(50, batch="private repair", status="needs_repair")
        self.add(60, batch="private flagged repair", status="needs_repair", flags="junk_pattern")
        self.add(70, batch="private checked flagged", flags="junk_pattern,word_review_v2")
        self.add(80, batch="private checked clean", stage=2)
        self.add(90, batch="private cue", text="[silence]", status="probable_junk")
        self.add(100, batch="private unknown pass", stage=0)
        self.add(110, batch=None, raw=None, flags="junk_pattern")
        self.add(120, batch="private clean words and flagged cue")
        self.add(121, batch="private clean words and flagged cue", text="[silence]", status="probable_junk")
        self.add(130, batch="private flagged words and clean cue", flags="junk_pattern")
        self.add(131, batch="private flagged words and clean cue", text="[silence]")

        day = self.collect(profile_reviews=True)["sources"]["microphone"]
        self.assertEqual(day["unchecked_pass_one_without_junk_flag"], 3)
        self.assertEqual(day["unchecked_pass_one_with_junk_flag"], 5)
        week = self.collect(profile_reviews=True, review_days=7)["sources"]["microphone"]
        self.assertEqual(week["unchecked_pass_one_without_junk_flag"], 4)
        self.assertEqual(week["unchecked_pass_one_with_junk_flag"], 4)
        self.assertEqual(week["words_awaiting_quality"], 9)
        self.assertEqual(week["words_awaiting_quality_by_kind"]["needs_repair"], 2)
        self.assertEqual(day["words_awaiting_quality"], self.collect()["sources"]["microphone"]["windows"]["24h"][
            "words_awaiting_quality"
        ])

    def test_review_profile_uses_recording_start_and_labels_estimated_and_unavailable_anchors(self):
        requested = "word_review_v2,context_requested_v1"

        def path(start_age, label):
            return f"private/batch_123_directory/batch_{(NOW - start_age) * 1000}_{label}.m4a"

        # Both neighbours are earlier than the first sentence, and following
        # the real start. The raw start wins over a differently dated basename.
        with_raw = path(500, "raw precedence")
        self.add(200, batch=with_raw, flags=requested)
        self.add(210, batch=None, raw=with_raw, status="pending", text="")
        self.add(210, batch=None, raw=with_raw, status="pending", text="")
        self.add(205, batch="private neighbour after raw start")
        with_name = path(410, "canonical")
        self.add(400, batch=with_name, flags=requested)
        self.add(405, batch="private neighbour after canonical start")

        self.add(600, batch="private/batch_١٨٠٠٠٠٠٠٠٠٠٠٠_legacy.m4a", flags=requested)
        self.add(605, batch="private neighbour before estimate")
        self.add(800, batch="private/batch_1234567890123456789_legacy.m4a", flags=requested)
        self.add(805, batch="private neighbour before long digit estimate")

        ambiguous = path(1010, "conflicting raw starts")
        self.add(1000, batch=ambiguous, flags=requested)
        self.add(1010, batch=None, raw=ambiguous, status="pending", text="")
        self.add(1011, batch=None, raw=ambiguous, status="pending", text="")
        self.add(1005, batch="private ambiguous neighbour")
        self.add(1200, batch=path(1190, "impossible origin after sentence"), flags=requested)
        self.add(1205, batch="private neighbour before impossible origin")
        self.add(1400, batch="p" * 5000 + "/" + path(1410, "oversized path"), flags=requested)
        self.add(1405, batch="private neighbour to oversized path")
        self.add(1600, batch="private path with embedded separator\0" + path(1610, "nul"), flags=requested)
        self.add(1605, batch="private neighbour to broken path")
        self.add(86400, batch=path(86431, "outside bounded scope"), flags=requested)
        self.add(86400, batch=path(86430, "bounded canonical origin"), flags=requested)
        self.add(86460, batch="private neighbour at tightest lookback limit")

        profile = self.collect(profile_reviews=True)["sources"]["microphone"]
        self.assertEqual(profile["context_outstanding"], 10)
        self.assertEqual(profile["context_outstanding_by_anchor"], {
            "saved_raw_start": {"potential_earlier": 0, "potential_following_only": 1, "no_potential_nearby": 0},
            "canonical_batch_start": {"potential_earlier": 1, "potential_following_only": 1, "no_potential_nearby": 0},
            "estimated_first_row_start": {"potential_earlier": 2, "potential_following_only": 0, "no_potential_nearby": 0},
            "unavailable": {"potential_earlier": 0, "potential_following_only": 0, "no_potential_nearby": 5},
        })
        self.assertNotIn("private", json.dumps(profile))
        self.assertNotIn(str(NOW)[:8], json.dumps(profile))

    def test_review_profile_requires_time_index_for_scope_and_nearby_lookups(self):
        with closing(sqlite3.connect(self.database)) as db, db:
            db.create_function("retrace_has_words", 1, health._has_words, deterministic=True)
            db.create_function("retrace_batch_start", 1, health._canonical_batch_start, deterministic=True)
            detail = [row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + health.REVIEW_PROFILE_QUERY,
                dict.fromkeys(("day", "now", "nearby", "path_bytes"), 0),
            )]
            for name in ("main.audio_captures", "nearby"):
                index_seeks = [line for line in detail
                               if f"SEARCH {name} USING INDEX idx_audio_captures_time" in line
                               and "(start_time>? AND start_time<?)" in line]
                self.assertEqual(len(index_seeks), 1 if name == "main.audio_captures" else 2)
            db.execute("DROP INDEX idx_audio_captures_time")
        self.assertEqual(self.collect(profile_reviews=True), {"status": "database_unavailable"})

    def test_review_profile_checks_privacy_before_and_after_aggregation(self):
        self.add(15)
        profile = health._read_review_profile
        with closing(sqlite3.connect(self.database)) as writer, writer:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")

        def hold_after_read(*args):
            result = profile(*args)
            self.assertEqual(result["sources"]["microphone"]["words_awaiting_quality"], 1)
            with closing(sqlite3.connect(self.database)) as writer, writer:
                writer.execute("INSERT INTO retrace_audio_privacy_interval VALUES ('held')")
            return result

        with patch.object(health, "_read_review_profile", side_effect=hold_after_read) as read:
            self.assertEqual(self.collect(profile_reviews=True, review_days=7), {"status": "privacy_blocked"})
            self.assertEqual(self.collect(profile_reviews=True), {"status": "privacy_blocked"})
            read.assert_called_once()

    def test_review_profile_timeout_and_protection_failure_publish_no_partial_counts(self):
        busy_query = ("WITH RECURSIVE busy(x) AS (VALUES (0) UNION ALL SELECT x + 1 FROM busy) "
                      "SELECT count(*) FROM busy")
        with patch.object(health, "REVIEW_PROFILE_QUERY", busy_query), \
             patch.object(health, "TOTAL_BUDGET_SECONDS", 0.3):
            self.assertEqual(self.collect(profile_reviews=True), {"status": "deadline_exceeded"})
        for failure, status in ((subprocess.TimeoutExpired("probe", 4), "deadline_exceeded"),
                                (FileNotFoundError(), "protected_probe_unavailable")):
            with self.subTest(status=status), patch.object(health.subprocess, "run", side_effect=failure), \
                 patch.object(health.sqlite3, "connect") as db:
                self.assertEqual(health.collect(self.database, None, profile_reviews=True), {"status": status})
                db.assert_not_called()

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "Mac sandbox required")
    def test_review_profile_cli_runs_protected_without_logs_and_rejects_conflicting_profiles(self):
        command = [sys.executable, "-sB", health.__file__, "--database", str(self.database), "--profile-reviews"]
        self.add(NOW - time.time() + 6 * 86400)
        run = subprocess.run(command, capture_output=True, check=True, timeout=6)
        profile = json.loads(run.stdout)
        self.assertEqual(set(profile), {"status", "sources"})
        self.assertEqual(profile["status"], "ok")
        self.assertEqual(run.stderr, b"")
        for source in health.SOURCES:
            self.assertEqual(profile["sources"][source]["recordings"], 0)
        run = subprocess.run(command + ["--review-days", "7"], capture_output=True, check=True, timeout=6)
        self.assertEqual(json.loads(run.stdout)["sources"]["microphone"]["recordings"], 1)
        self.assertEqual(run.stderr, b"")
        for flag in ("--profile-pending", "--profile-repairs"):
            conflicting = subprocess.run(command + [flag], capture_output=True, timeout=6)
            self.assertEqual(conflicting.returncode, 2)
            self.assertEqual(conflicting.stdout, b"")
        self.assertEqual(self.collect(profile_reviews=True, profile_pending=True), {"status": "invalid_profile"})
        self.assertEqual(self.collect(profile_reviews=True, profile_repairs=True), {"status": "invalid_profile"})
        self.assertIn(b"not allowed with argument", conflicting.stderr)

    def test_review_days_rejects_invalid_ranges_and_other_modes(self):
        command = [sys.executable, "-sB", health.__file__, "--database", str(self.database)]
        for value in ("0", "-1", "8", "1.5", str(self.database)):
            with self.subTest(value=value):
                run = subprocess.run(command + ["--profile-reviews", "--review-days", value],
                                     capture_output=True, timeout=6)
                self.assertEqual(run.returncode, 2)
                self.assertEqual(run.stdout, b"")
                self.assertIn(b"expected an integer from 1 to 7", run.stderr)
                self.assertNotIn(str(self.database).encode(), run.stderr)
        for other in ([], ["--profile-pending"], ["--profile-repairs"]):
            with self.subTest(other=other):
                run = subprocess.run(command + other + ["--review-days", "1"], capture_output=True, timeout=6)
                self.assertEqual(run.returncode, 2)
                self.assertEqual(run.stdout, b"")
                self.assertIn(b"--review-days requires --profile-reviews", run.stderr)
        for value in (0, 8, True, "7"):
            self.assertEqual(self.collect(profile_reviews=True, review_days=value), {"status": "invalid_profile"})
        self.assertEqual(self.collect(review_days=1), {"status": "invalid_profile"})

    def create_resource_table(self):
        with closing(sqlite3.connect(self.database)) as db:
            db.executescript(RESOURCE_SCHEMA)

    def add_resource(self, age, *, elapsed=60, sampled=60, average=100, peak=110,
                     host=60, memory=200, drops=0, metadata=None, metric_type="resource_usage"):
        timestamp = NOW - age
        if metadata is None:
            metadata = json.dumps({
                "timestamp": timestamp - health.SWIFT_DATE_EPOCH_OFFSET,
                "cpu": {
                    "elapsedSeconds": elapsed, "sampledSeconds": sampled,
                    "cpuPercent": average, "peakCPUPercent": peak,
                },
                "systemCPUPercent": host,
                "physicalFootprintBytes": memory,
                "droppedMinutes": drops,
                "private field": "outside the output contract",
            })
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("INSERT INTO daily_metrics(metricType,timestamp,metadata) VALUES(?,?,?)",
                       (metric_type, int(timestamp * 1000), metadata))

    def write_logs(self, name, *events, emitter="[INFO] [Processing] Fixture.swift:10"):
        with (self.logs / name).open("wb") as handle:
            for age, message in events:
                instant = datetime.fromtimestamp(NOW - age, timezone.utc)
                prefix = instant.isoformat(timespec="milliseconds").replace("+00:00", "Z")
                handle.write(f"[{prefix}] {emitter} - {message}\n".encode())

    def test_privacy_hold_committed_during_log_read_discards_snapshot(self):
        self.add(20)
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")

        def hold(*_):
            with closing(sqlite3.connect(self.database)) as db, db:
                db.execute("INSERT INTO retrace_audio_privacy_interval VALUES ('held')")
            return {"status": "ok"}

        with patch.object(health, "_read_logs", side_effect=hold):
            self.assertEqual(self.collect(prior_as_of_ms=(NOW - 30) * 1000), {"status": "privacy_blocked"})

    def test_timestamp_markers_with_combining_marks_do_not_count_as_spoken_text(self):
        for text in ("[_tt_2\ufe0f\u20e3]", "[_tt_1\u0301]", "[_tt_\u0664\u0650\u0665]"):
            self.assertFalse(health._has_words(text), text)
        for text in ("[_tt_2.4]", "[_tt_2\ufe0f\u20e3] yes", "[_tt_]", "\u0301", "नमस्ते"):
            self.assertTrue(health._has_words(text), text)

    def test_only_complete_standalone_sound_cues_are_excluded(self):
        for cue in ("COUGH", "breathing", "fire crackling", "doorbell", "typing", "笑", "笑い"):
            for opening, closer in (("(", ")"), ("[", "]"), ("*", "*")):
                text = f"\u2003{opening} {cue}\u200b{closer}\u3000"
                with self.subTest(text=text):
                    self.assertFalse(health._has_words(text))

        for text in ("[cough", "typing)", "*笑い", "[bell)", "(wind]", "笑い*",
                     "*breathing* then speak", "I heard [typing]", "[返品について]",
                     "(call me back)", "*are you there*"):
            with self.subTest(text=text):
                self.assertTrue(health._has_words(text))

    def test_saved_word_counts_match_conversation_placeholders_and_non_latin_speech(self):
        for index, text in enumerate([" [Hallucination] ", "[_TT_500]", "…?!", "\u2003\u3000",
                                      "[SiLence]", "[NO AUDIO]", "[_tt_12.3]", "你好", "7",
                                      "[not blank]", "a" * 33_000, " [ MuSiC\u200b ] ", "(water running)",
                                      "[Music].", "[Music] 你好", "(sighs) I agree.",
                                      "[music] [applause]", "*Breathing*", "[笑い]", "(fire crackling)"]):
            self.add(30, text=text, batch=f"batch-{index}")
        snapshot = self.collect()
        self.assertEqual(snapshot["sources"]["microphone"]["windows"]["1h"]["words"], 8)
        self.assertNotIn("not blank", json.dumps(snapshot))

    @unittest.skipIf(sqlite3.sqlite_version_info < (3, 43, 0), "Repair profile requires SQLite octet_length")
    def test_repair_profile_uses_standalone_sound_filter(self):
        first_pass = "first_pass_repair_pending_v1"
        for index, (flags, text) in enumerate((
            (first_pass, "* \u2003Breathing\u3000 *"), (first_pass, "(Applause) Salut !"),
            (None, "[笑い]"), (None, "你好 [music]"),
        )):
            self.add(30, status="needs_repair", flags=flags, text=text, raw=f"batch_{index}")
        counts = self.collect(profile_repairs=True)["age_buckets"]["up_to_15m"]
        for kind in ("first_pass_repair", "other_repair"):
            self.assertEqual(counts[f"{kind}_with_words"], 1)
            self.assertEqual(counts[f"{kind}_without_words"], 1)

    def test_privacy_table_with_even_one_row_blocks_all_content_and_logs(self):
        self.add(100)
        with closing(sqlite3.connect(self.database)) as db, db:
            db.executescript(
                "CREATE TABLE retrace_audio_privacy_interval(state TEXT);"
                "INSERT INTO retrace_audio_privacy_interval VALUES ('deleted_interval');"
                "DROP INDEX idx_audio_captures_time;"
            )
        with patch("health._read_logs", side_effect=AssertionError("logs accessed")), \
             patch("health._read_resource_usage", side_effect=AssertionError("telemetry accessed")):
            self.assertEqual(self.collect(), {"status": "privacy_blocked"})

    def test_empty_privacy_table_admits_but_view_fails_closed(self):
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        self.assertEqual(self.collect()["status"], "ok")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.executescript(
                "DROP TABLE retrace_audio_privacy_interval;"
                "CREATE VIEW retrace_audio_privacy_interval AS SELECT 1 WHERE 0;"
            )
        with patch("health._read_logs", side_effect=AssertionError("logs accessed")):
            self.assertEqual(self.collect(), {"status": "database_unavailable"})

    def test_cancelled_hold_no_longer_blocks_but_any_active_or_unknown_state_does(self):
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
            db.execute("INSERT INTO retrace_audio_privacy_interval VALUES ('cancelled')")
            db.commit()
            self.assertEqual(self.collect()["status"], "ok")
            for state in ("held", None, "invalid"):
                db.execute("UPDATE retrace_audio_privacy_interval SET state=?", (state,))
                db.commit()
                self.assertEqual(self.collect()["status"], "privacy_blocked")

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "Mac sandbox required")
    def test_protected_open_cannot_create_wal_or_shm_on_closed_database(self):
        self.assertEqual(health.collect(self.database, self.logs)["status"], "ok")
        with closing(sqlite3.connect(self.database)) as db:
            self.assertEqual(db.execute("PRAGMA journal_mode=WAL").fetchone(), ("wal",))
        before = set(self.root.iterdir())
        self.assertFalse(any(p.name.endswith(("-wal", "-shm")) for p in before))
        health.collect(self.database, self.logs)
        self.assertEqual(set(self.root.iterdir()), before)

    def test_no_unprotected_fallback(self):
        with patch("health.subprocess.run", side_effect=FileNotFoundError), patch("health.sqlite3.connect") as db:
            self.assertEqual(health.collect(self.database, self.logs), {"status": "protected_probe_unavailable"})
            db.assert_not_called()

    def test_groups_rows_across_overlapping_windows_and_ignores_non_native(self):
        self.add(1100, batch="first recording", flags="word_review_v2")
        self.add(900, stage=2, batch="", raw="first recording")
        self.add(899, stage=2, batch="first recording")
        self.add(1800, batch="second recording")
        self.add(3600, batch="third recording")
        self.add(3601, batch="fourth recording")
        self.add(86400, batch="fifth recording")
        self.add(86401, batch="outside day", status="pending", text="")
        self.add(-1, batch="future")
        self.add(10, source="word")
        self.add(21, source="system", batch="first recording")
        result = self.collect()
        self.assertEqual(result["latest_age_seconds"], 21)
        mic = result["sources"]["microphone"]
        self.assertEqual(mic["latest_age_seconds"], 899)
        self.assertAlmostEqual(mic["last_recording_end_age_seconds"], 898.9)
        self.assertEqual([w["recordings"] for w in mic["windows"].values()], [1, 3, 5])
        self.assertEqual([w["quality_checked"] for w in mic["windows"].values()], [1, 1, 1])
        self.assertEqual(result["global_backlog"], {"pending_rows": 1, "needs_repair_rows": 0})
        encoded = json.dumps(result)
        for private in ("sensitive words", "first recording", "private input batch"):
            self.assertNotIn(private, encoded)

    def test_stage_metrics_use_exact_flags_preserve_drafts_and_filter_placeholders(self):
        self.add(1, status="pending", flags="pending_low_energy_v1,unreported", batch="quiet", text="")
        self.add(2, status="pending", flags="not_pending_low_energy_v1", batch="other", text="\n\t")
        self.add(3, status="needs_repair", batch=None, raw="repair",
                 flags="native_first_pass_pending_v1,first_pass_repair_pending_v1")
        self.add(4, batch="requested", flags="word_review_v2,context_requested_v1")
        self.add(5, batch="reviewed", stage=2, flags="word_review_v2")
        self.add(6, batch="context checked", flags="context_review_v1")
        self.add(7, batch="third", stage=3)
        self.add(8, batch=None, text="[blank_audio]")
        self.add(9, batch=None, text="[decode_error]")
        self.assertEqual(self.collect()["sources"]["microphone"]["windows"]["15m"], {
            "recordings": 9, "probable_quiet_pending": 1, "other_pending": 1,
            "needs_repair": 1, "words": 5, "quality_checked": 3,
            "context_requested": 1, "context_checked": 3, "held_drafts": 1,
            "words_awaiting_quality": 2, "context_outstanding": 1,
            "quality_promoted": 1, "context_promoted": 1,
            "pending_without_words": 1, "recorder_marked_blank": 0,
        })

    def test_recorder_marked_blank_counts_only_single_matching_native_rows(self):
        blank = {"batch": None, "flags": "verified_original_blank_v1", "text": ""}
        for age in (900, 3600, 86400, 86401):
            self.add(age, raw=f"fixture/blank-{age}", **blank)
        self.add(1, raw="fixture/blank-900", source="system", **blank)
        self.add(1, raw="fixture/non-native", source="word", **blank)
        for age, changes in enumerate((
            {"flags": None}, {"flags": "verified_original_blank_v1,extra"},
            {"flags": "VERIFIED_ORIGINAL_BLANK_V1"}, {"text": None}, {"text": " "},
            {"text": "\0"}, {"text": "[background noise]"}, {"text": "[decode_error]"},
            {"text": "words"}, {"text": "w" * 32_769}, {"text": b""},
            {"stage": 2}, {"stage": None}, {"status": "pending"}, {"status": "failed"},
            {"status": "needs_repair"}, {"batch": ""}, {"batch": "fixture/batch"},
            {"variant": "normalised"}, {"variant": "RAW"}, {"variant": None},
        ), start=20):
            self.add(age, raw=f"fixture/lookalike-{age}", **(blank | changes))
        self.add(60, raw=None, **blank)
        self.add(61, raw="", **blank)
        self.add(62, raw="fixture/zero-duration", **blank)
        self.add(63, raw="fixture/invalid-duration", **blank)
        self.add(64, raw="fixture/quiet-pending", **(blank | {
            "status": "pending", "flags": "pending_low_energy_v1",
        }))
        for age in (75, 76):
            self.add(age, raw="fixture/duplicate", **blank)
        self.add(77, raw="fixture/mixed-group", **blank)
        self.add(78, batch="fixture/mixed-group", status="pending")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE audio_captures SET end_time=start_time WHERE audio_path=?",
                       ("fixture/zero-duration",))
            db.execute("UPDATE audio_captures SET end_time='invalid' WHERE audio_path=?",
                       ("fixture/invalid-duration",))

        result = self.collect(prior_as_of_ms=(NOW - 1) * 1000)
        mic = result["sources"]["microphone"]["windows"]
        self.assertEqual([w["recordings"] for w in mic.values()], [29, 30, 31])
        self.assertEqual([w["recorder_marked_blank"] for w in mic.values()], [1, 2, 3])
        self.assertTrue(all(type(w["recorder_marked_blank"]) is int for w in mic.values()))
        quarter = mic["15m"]
        self.assertEqual([quarter[key] for key in (
            "words", "probable_quiet_pending", "other_pending", "needs_repair", "pending_without_words",
        )], [2, 1, 2, 1, 1])
        system = result["sources"]["system"]["windows"]["15m"]
        self.assertEqual(system, dict.fromkeys(health.METRICS, 0) | {
            "recordings": 1, "recorder_marked_blank": 1,
        })
        fixed_mic = result["previous_review_windows"]["sources"]["microphone"]
        self.assertEqual([w["recorder_marked_blank"] for w in fixed_mic.values()], [1, 2, 4])
        self.assertNotIn("fixture/", json.dumps(result))

    def test_recent_recording_end_and_checks_are_by_source_and_retained_identity(self):
        self.add(13, batch="retained", flags="context_requested_v1,word_review_v2")
        self.add(12, stage=3, batch="retained")
        self.add(1, batch=None, raw=None)
        self.add(0, batch="invalid end", text="")
        self.add(11, source="system", batch="retained")
        result = self.collect()["sources"]
        self.assertAlmostEqual(result["microphone"]["last_recording_end_age_seconds"], 11.9)
        self.assertEqual(result["microphone"]["windows"]["15m"]["context_outstanding"], 0)
        self.assertEqual(result["microphone"]["windows"]["15m"]["words_awaiting_quality"], 0)
        self.assertEqual(result["system"]["windows"]["15m"]["words_awaiting_quality"], 1)

    def test_measures_initial_reading_and_early_gates_separately(self):
        def event(stage, reason, gate="", before=4):
            confidence = "na" if stage == "preview" else "93"
            return (f"[AudioRevision] stage={stage} reason={reason} before={before} after=5 matched={before} "
                    f"coveragePct={'100' if before else 'na'} modelConfidencePct={confidence}{gate}")

        self.write_logs("retrace.log",
                        (3700, event("firstPass", "initial", before=0)),
                        (2300, event("firstPass", "initial", before=0)),
                        (2200, event("firstPass", "flagged", before=0)),
                        (2100, event("firstPass", "protectedTerm", " gate=keep")),
                        (2000, event("preview", "extensionAccepted", " gate=eligible")),
                        (1800, "[AudioRevision] stage=quality reason=corroboratedCorrection before=7 after=7 "
                               "matched=6 coveragePct=85 modelConfidencePct=96 gate=eligible"),
                        (1750, "[AudioRevision] stage=quality reason=corroboratedExtension before=6 after=8 "
                               "matched=5 coveragePct=83 modelConfidencePct=97 gate=eligible"),
                        (1700, "[AudioRevision] stage=context reason=corroboratedTiming before=6 after=6 "
                               "matched=6 coveragePct=100 modelConfidencePct=96 gate=eligible"))
        logs = self.collect()["logs"]
        self.assertEqual(logs["gaps"], [])
        self.assertEqual(logs["initial_readings"], {"initial": 1, "flagged": 1})
        self.assertEqual(logs["revision_checks"]["firstPass"], {"kept": {"protectedTerm": 1}, "eligible": {}})
        self.assertEqual(logs["revision_checks"]["preview"], {"kept": {}, "eligible": {"extensionAccepted": 1}})
        self.assertEqual(logs["revision_checks"]["quality"]["eligible"],
                         {"corroboratedCorrection": 1, "corroboratedExtension": 1})
        self.assertEqual(logs["revision_checks"]["context"], {"kept": {}, "eligible": {"corroboratedTiming": 1}})
        self.assertEqual(logs["review_receipt_errors"], {"failed": 0, "deferred": 0})

    def test_impossible_revision_events_never_enter_diagnostics(self):
        for stage, reason, rest in (
            ("quality", "corroboratedCorrection", " gate=keep"),
            ("context", "corroboratedCorrection", " gate=eligible"),
            ("context", "corroboratedExtension", " gate=eligible"),
            ("firstPass", "corroboratedExtension", " gate=eligible"),
            ("quality", "corroboratedExtension", " gate=keep"),
            ("preview", "corroboratedTiming", " gate=eligible"),
            ("firstPass", "corroboratedTiming", " gate=eligible"),
            ("quality", "corroboratedTiming", " gate=eligible"),
            ("context", "corroboratedTiming", " gate=keep"),
            ("context", "corroboratedTiming", " gate=eligible personal text"),
            ("firstPass", "correction", " gate=eligible"),
            ("firstPass", "privateWords", ""),
            ("firstPass", "initial", " personal text"),
            ("firstPass", "loss", ""),
            ("preview", "initial", ""),
            ("preview", "confidence", " gate=keep"),
            ("preview", "flagged", " gate=keep"),
        ):
            with self.subTest(stage=stage, reason=reason, rest=rest):
                self.write_logs("retrace.log", (3700, "earlier"),
                                (2000, f"[AudioRevision] stage={stage} reason={reason} before=0 after=5 "
                                       f"matched=0 coveragePct=na modelConfidencePct=na{rest}"))
                logs = self.collect()["logs"]
                self.assertEqual(logs["gaps"], ["malformed_event"])
                self.assertEqual(logs["initial_readings"], {})
                self.assertNotIn("personal", json.dumps(logs))
                self.assertNotIn("privateWords", json.dumps(logs))
                self.assertTrue(all(not any(row.values()) for row in logs["revision_checks"].values()))

    def test_preview_never_claims_model_confidence(self):
        self.write_logs("retrace.log", (3700, "earlier"),
                        (1800, "[AudioRevision] stage=preview reason=extensionAccepted before=4 after=5 "
                               "matched=4 coveragePct=100 modelConfidencePct=93 gate=eligible"))
        logs = self.collect()["logs"]
        self.assertEqual(logs["gaps"], ["malformed_event"])
        self.assertEqual(logs["revision_checks"]["preview"]["eligible"], {})

    def test_revision_reasons_are_separate_from_receipts_and_never_contain_words(self):
        def event(stage, reason, gate):
            return (f"[AudioRevision] stage={stage} reason={reason} before=4 after=4 matched=3 "
                    f"coveragePct=75 modelConfidencePct=93 gate={gate}")

        self.write_logs("retrace.log",
                        (3900, event("quality", "loss", "keep")),
                        (2280, event("quality", "protectedTerm", "keep")),
                        (2200, event("context", "correction", "eligible")),
                        (2100, event("quality", "equivalent", "eligible")),
                        (2000, "[AudioRevision] outcome=review_receipt_failed"),
                        (1950, "[AudioRevision] outcome=review_receipt_deferred"),
                        (1890, event("quality", "namesPrivate", "keep")),
                        (1850, event("quality", "confidence", "eligible")),
                        (1800, event("quality", "loss", "keep") + " private words"),
                        (1700, "private " + event("quality", "loss", "keep")))
        logs = self.collect()["logs"]
        self.assertEqual(logs["revision_checks"], {
            "preview": {"kept": {}, "eligible": {}},
            "firstPass": {"kept": {}, "eligible": {}},
            "quality": {"kept": {"protectedTerm": 1}, "eligible": {"equivalent": 1}},
            "context": {"kept": {}, "eligible": {"correction": 1}},
        })
        self.assertEqual(logs["review_receipt_errors"], {"failed": 1, "deferred": 1})
        self.assertIn("malformed_event", logs["gaps"])
        self.assertNotIn("private", json.dumps(logs).lower())

    def test_counts_only_allowed_governor_events_with_queued_review(self):
        self.write_logs("retrace.log",
                        (3700, "section"),
                        (2500, "[Governor] Work denied: reason=cpuBudget waiting=1 kinds=freshOCR"),
                        (2400, "[Governor] Work denied: reason=systemBusy waiting=2 kinds=freshOCR,localAudioRefinement"),
                        (2300, "[Governor] Work denied: reason=private waiting=1 kinds=localAudioRefinement"),
                        (2200, "[Governor] Automatic audio review started"),
                        (2100, "[Governor] Automatic audio review revoked reason=input elapsedMs=100"),
                        (2000, "[Governor] Automatic audio review released elapsedMs=101"))
        logs = self.collect()["logs"]
        self.assertEqual(logs["denials_with_review_waiting"], {"systemBusy": 1})
        self.assertEqual(logs["review_permits"], {"started": 1, "revoked": 1, "released": 1})
        self.assertNotIn("private", json.dumps(logs))

    def test_review_revocation_reasons_and_release_elapsed_use_exact_events(self):
        prefix = "[Governor] Automatic audio review "
        reasons = ("liveSpeech", "input", "thermalOrMemory", "measurement", "systemBusy",
                   "timeout", "spool", "explicit", "deferral", "shutdown", "caller")
        events = [(3600, f"{prefix}revoked reason={reason} elapsedMs=14999") for reason in reasons]
        events += [(10, prefix + event) for event in (
            "started", "revoked", "released",
            "revoked reason=timeout elapsedMs=15000",
            "revoked reason=input elapsedMs=15001",
            "released elapsedMs=0", "released elapsedMs=14999",
            "released elapsedMs=15000", "released elapsedMs=15001",
        )]
        events += [(5, prefix + event) for event in (
            "revoked reason=PrivateData elapsedMs=15001",
            "revoked reason=timeout", "revoked elapsedMs=15000",
            "revoked reason=timeout elapsedMs=-1", "revoked reason=Timeout elapsedMs=15000",
            "released reason=caller elapsedMs=15001", "started elapsedMs=1",
            "released elapsedMs=1234567890123", "released elapsedMs=15010 extra",
        )]
        self.write_logs("retrace.log", (3600.001, prefix + "revoked reason=timeout elapsedMs=15001"),
                        *events, (-1, prefix + "revoked reason=timeout elapsedMs=15001"))
        logs = self.collect()["logs"]
        self.assertEqual(logs["review_permits"], {"started": 1, "revoked": 14, "released": 5})
        self.assertEqual(logs["review_revocations_by_reason"], {**dict.fromkeys(reasons, 1), "input": 2, "timeout": 2})
        self.assertEqual(logs["review_turn_budget_exhaustions"], 1)
        self.assertEqual(logs["review_release_elapsed_ms"], {"samples": 4, "at_least_15s": 2, "max": 15001})
        self.assertEqual(logs["gaps"], ["malformed_event"])
        self.assertNotIn("PrivateData", json.dumps(logs))

    def test_resource_usage_weights_app_cpu_and_reports_independent_measurements(self):
        self.create_resource_table()
        self.add_resource(5, sampled=15, average=20, peak=40, host=80, memory=None, drops=2)
        self.add_resource(65, sampled=45, average=180, peak=270, host=20, memory=500, drops=1)
        self.add_resource(125, sampled=0, average=None, peak=None, host=None, memory=700)
        self.add_resource(3601, peak=500, memory=900)
        self.add_resource(-1, peak=600, memory=1000)
        self.add_resource(5, peak=700, memory=1100, metric_type="searches")
        result = self.collect()["resource_usage"]
        self.assertEqual(result["status"], "partial")
        self.assertAlmostEqual(result["app_cpu_one_core_percent"]["sample_time_weighted_mean"], 140)
        self.assertEqual(result["app_cpu_one_core_percent"]["peak_sample"], 270)
        self.assertEqual(result["app_cpu_one_core_percent"]["minute_readings"], 2)
        self.assertEqual(result["system_cpu_whole_machine_percent"], {
            "mean_of_measured_minutes": 50, "peak_minute_mean": 80, "minute_readings": 2,
        })
        self.assertEqual(result["app_memory_physical_footprint_bytes"], {
            "latest": 500, "latest_age_seconds": 65, "peak_sample": 700,
            "point_readings": 2, "missing_readings_in_valid_aggregates": 1,
        })
        coverage = result["coverage"]
        self.assertEqual(coverage["rows_read"], 3)
        self.assertEqual(coverage["valid_minute_aggregates"], 3)
        self.assertEqual(coverage["app_cpu_sampled_seconds"], 60)
        self.assertEqual(coverage["app_cpu_unmeasured_seconds"], 3540)
        self.assertEqual(coverage["app_cpu_unsampled_seconds_in_accepted_windows"], 120)
        self.assertEqual(coverage["cadence_gap_seconds"], 3420)
        self.assertEqual(coverage["cadence_gap_count"], 2)
        self.assertEqual(coverage["latest_minute_age_seconds"], 5)
        self.assertEqual(coverage["rows_reporting_delivery_drops"], 2)
        self.assertEqual(coverage["largest_reported_delivery_drop_run"], 2)
        self.assertNotIn("outside the output contract", json.dumps(result, allow_nan=False))

    def test_resource_usage_can_report_complete_coverage_and_measured_zero(self):
        self.create_resource_table()
        for age in range(0, 3600, 60):
            self.add_resource(age, average=0, peak=0, host=0, memory=0)
        result = self.collect()["resource_usage"]
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["gaps"], [])
        self.assertEqual(result["coverage"]["app_cpu_sampled_seconds"], 3600)
        self.assertEqual(result["coverage"]["app_cpu_unmeasured_seconds"], 0)
        self.assertEqual(result["coverage"]["cadence_gap_count"], 0)
        self.assertEqual(result["app_cpu_one_core_percent"]["sample_time_weighted_mean"], 0)
        self.assertEqual(result["system_cpu_whole_machine_percent"]["mean_of_measured_minutes"], 0)
        self.assertEqual(result["app_memory_physical_footprint_bytes"]["peak_sample"], 0)

    def test_resource_usage_excludes_overlapping_and_boundary_cpu_but_keeps_memory_points(self):
        self.create_resource_table()
        self.add_resource(10, average=100, peak=120, host=50, memory=800)
        self.add_resource(40, average=400, peak=800, host=90, memory=900)
        self.add_resource(3590, average=300, peak=600, host=95, memory=1000)
        result = self.collect()["resource_usage"]
        self.assertEqual(result["coverage"]["app_cpu_sampled_seconds"], 60)
        self.assertEqual(result["coverage"]["app_cpu_window_edge_rows"], 1)
        self.assertEqual(result["coverage"]["app_cpu_overlap_rows"], 1)
        self.assertEqual(result["coverage"]["system_cpu_window_edge_rows"], 1)
        self.assertEqual(result["coverage"]["system_cpu_overlap_rows"], 1)
        self.assertEqual(result["app_cpu_one_core_percent"]["peak_sample"], 120)
        self.assertEqual(result["system_cpu_whole_machine_percent"]["peak_minute_mean"], 50)
        self.assertEqual(result["app_memory_physical_footprint_bytes"]["point_readings"], 3)
        self.assertEqual(result["app_memory_physical_footprint_bytes"]["peak_sample"], 1000)
        self.assertIn("window_edge_aggregates", result["gaps"])
        self.assertIn("overlapping_aggregates", result["gaps"])

    def test_resource_usage_rejects_malformed_values_and_limits_bytes_and_rows(self):
        self.create_resource_table()
        self.add_resource(20, metadata="a sensitive syntax error")
        self.add_resource(21, metadata="a sensitive oversized value" + "界" * 1400)
        self.add_resource(22, metadata=sqlite3.Binary(b"private blob"))
        self.add_resource(23, sampled=61)
        self.add_resource(24, average=float("nan"))
        self.add_resource(25, peak=1)
        self.add_resource(26, host=101)
        self.add_resource(27, memory=True)
        self.add_resource(28, drops=-1)
        self.add_resource(29, metadata=json.dumps({"timestamp": 0}))
        self.add_resource(99)
        result = self.collect()["resource_usage"]
        self.assertEqual(result["coverage"]["malformed_metadata_rows"], 9)
        self.assertEqual(result["coverage"]["oversized_metadata_rows"], 1)
        self.assertEqual(result["coverage"]["valid_minute_aggregates"], 1)
        self.assertEqual(result["coverage"]["latest_minute_age_seconds"], 99)
        encoded = json.dumps(result, allow_nan=False)
        for private in ("sensitive syntax", "sensitive oversized", "private blob", "private field"):
            self.assertNotIn(private, encoded)

        for age in (10, 11, 12):
            self.add_resource(age)
        with patch.object(health, "RESOURCE_ROW_LIMIT", 2):
            result = self.collect()["resource_usage"]
        self.assertEqual(result["coverage"]["rows_read"], 2)
        self.assertEqual(result["coverage"]["valid_minute_aggregates"], 2)
        self.assertEqual(result["coverage"]["latest_minute_age_seconds"], 10)
        self.assertIn("row_limit", result["gaps"])

    def test_resource_usage_is_optional_and_uses_the_required_index(self):
        self.assertEqual(self.collect()["resource_usage"], {
            "status": "unavailable", "gaps": ["telemetry_table_missing"],
        })
        self.create_resource_table()
        result = self.collect()["resource_usage"]
        self.assertEqual(result["status"], "unavailable")
        self.assertEqual(result["coverage"]["app_cpu_unmeasured_seconds"], 3600)
        self.assertIsNone(result["app_cpu_one_core_percent"]["sample_time_weighted_mean"])
        with patch.object(health.sqlite3, "sqlite_version_info", (3, 42, 0)):
            self.assertEqual(self.collect()["resource_usage"], {
                "status": "unavailable", "gaps": ["telemetry_byte_limit_unavailable"],
            })
        with closing(sqlite3.connect(self.database)) as db, db:
            detail = " ".join(row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + health.RESOURCE_QUERY,
                dict.fromkeys(("hour", "now", "bytes", "limit"), 0),
            ))
            self.assertIn("SEARCH main.daily_metrics USING INDEX index_daily_metrics_on_type_timestamp", detail)
            self.assertNotIn("TEMP B-TREE", detail)
            db.execute("DROP INDEX index_daily_metrics_on_type_timestamp")
            db.execute("CREATE INDEX index_daily_metrics_on_type_timestamp ON daily_metrics(timestamp, metricType)")
        result = self.collect()
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["resource_usage"], {
            "status": "unavailable", "gaps": ["telemetry_index_unavailable"],
        })

    def test_queries_require_intended_indexes_and_database_open_is_read_only(self):
        with closing(sqlite3.connect(self.database)) as db:
            db.create_function("retrace_has_words", 1, health._has_words, deterministic=True)
            detail = " ".join(row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + health.WINDOW_QUERY,
                dict.fromkeys(("day", "quarter", "hour", "now"), 0),
            ))
            self.assertIn("SEARCH main.audio_captures USING INDEX idx_audio_captures_time", detail)
            detail = " ".join(row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + health.BACKLOG_QUERY,
                {"minimum": health.MIN_UNIX_SECONDS * 1000, "now": NOW * 1000, "prior": (NOW - 60) * 1000},
            ))
            self.assertIn("USING COVERING INDEX idx_audio_captures_transcript_status", detail)
            self.assertNotIn("TEMP B-TREE", detail)
        sqlite_connect = sqlite3.connect

        def read_only_connect(database_uri, **kwargs):
            self.assertTrue(database_uri.endswith("?mode=ro"))
            self.assertTrue(kwargs["uri"])
            self.assertLessEqual(kwargs["timeout"], 0.25)
            db = sqlite_connect(database_uri, **kwargs)
            with self.assertRaises(sqlite3.OperationalError):
                db.execute("CREATE TABLE test_write_allowed(value INTEGER)")
            return db

        with patch.object(health.sqlite3, "connect", side_effect=read_only_connect):
            self.assertEqual(self.collect()["status"], "ok")

    def test_missing_or_malformed_database_fails_closed(self):
        self.database.unlink()
        self.assertEqual(self.collect(), {"status": "database_unavailable"})
        self.assertFalse(self.database.exists())
        self.database.write_bytes(b"this is not sqlite private payload")
        self.assertEqual(self.collect(), {"status": "database_unavailable"})
        self.assertEqual(health._collect(self.database, self.logs, now=float("nan")),
                         {"status": "invalid_time"})
        with patch.object(health, "TOTAL_BUDGET_SECONDS", 0):
            self.assertEqual(self.collect(), {"status": "deadline_exceeded"})

    def test_read_deadlines_distinguish_selection_from_reviewing_one_recording(self):
        def event(lane, phase):
            return f"[{lane}] phase={phase} reason=read_budget_exceeded outcome=deferred"

        self.write_logs("retrace.old.log", (3500, event("AudioRefinement", "recording")))
        self.write_logs("retrace.log",
                        (1900, event("ContextualRefinement", "selection")),
                        (1800, event("ContextualRefinement", "selection")),
                        (1700, event("ContextualRefinement", "recording")),
                        (1680, event("ContextualRefinement", "context")),
                        (1640, event("AudioRefinement", "context")),
                        (1600, event("AudioRefinement", "recording") + " extra"),
                        (1500, event("AudioRefinement", "private_phase")))
        logs = self.collect()["logs"]
        self.assertEqual(logs["read_budget_exceeded"], 5)
        self.assertEqual(logs["read_budget_by_phase"], {
            "quality": {"selection": 0, "recording": 1},
            "context": {"selection": 2, "recording": 1, "context": 1},
        })
        self.assertNotIn("private_phase", json.dumps(logs))

    def test_log_counts_only_exact_allowlist_uses_rotated_file_and_notes_malformed(self):
        audio = "[AudioRefinement] Complete: attempted=5 deferred=1 kept=2 skipped=1 3 refined, 1 failed, 8 sentences"
        context = "[ContextualRefinement] Complete: attempted=3 deferred=1 2 refined, 1 skipped, 0 failed, 5 sentences"
        self.write_logs("retrace.old.log", (3700, audio), (3600, audio), (1700, context))
        self.write_logs(
            "retrace.log",
            (1500, audio),
            (1300, "[ContextualRefinement] Complete: attempted=2 deferred=0 kept=1 1 refined, 0 skipped, 0 failed, 3 sentences"),
            (1000, "irrelevant logged words " + audio),
            (900, "irrelevant reason=read_budget_exceeded"),
            (800, "[AudioRefinement] phase=selection reason=read_budget_exceeded outcome=deferred"),
            (700, "[LiveDraft] source=microphone state=interrupted reason=do not output me"),
            (600, "[LiveDraft] source=system state=resourcePressure"),
            (500, "[LiveDraft] Preview overflow phase=recogniser packetFrames=1024"),
            (400, "[AudioRefinement] Complete: attempted=NaN"),
            (-1, audio),
        )
        logs = self.collect()["logs"]
        self.assertEqual(logs["status"], "partial")
        self.assertEqual(logs["gaps"], ["malformed_event"])
        self.assertEqual(logs["audio_refinement"], {
            "completions": 2, "attempted": 10, "deferred": 2, "kept": 4,
            "skipped": 2, "refined": 6, "failed": 2,
        })
        self.assertEqual(logs["contextual_refinement"], {
            "completions": 2, "attempted": 5, "deferred": 1, "kept": 1,
            "skipped": 1, "refined": 3, "failed": 0,
        })
        self.assertEqual(logs["live_draft"], {"interruptions": 1, "resource_pressure": 1, "overflows": 1})
        self.assertEqual(logs["read_budget_exceeded"], 1)
        self.assertNotIn("do not output me", json.dumps(logs))

    def test_native_draft_counts_proof_lookup_and_save_separately_across_rotation(self):
        ack_timeout = "[NativeDraft] source=microphone stage=lookup outcome=ack_timeout"
        commit = "[NativeDraft] source=system stage=save outcome=committed"
        self.write_logs("retrace.old.log", (3601, commit), (3600, ack_timeout),
                        (1700, "[NativeDraft] source=microphone stage=proof outcome=eligible"),
                        emitter="[INFO] [Processing] AudioProcessingManager.swift:100")
        self.write_logs("retrace.log", (1400, ack_timeout), (1300, commit),
                        (1200, "[NativeDraft] source=microphone stage=lookup outcome=empty"),
                        (1100, "[NativeDraft] source=microphone stage=lookup outcome=covered"),
                        (1000, "[NativeDraft] source=system stage=analyser outcome=finalise_failed"),
                        (1, "[NativeDraft] source=system stage=save outcome=write_failed"),
                        (-1, commit))
        logs = self.collect()["logs"]
        self.assertEqual(logs["gaps"], [])
        self.assertEqual(logs["native_draft"], {
            "microphone": {"proof": {"eligible": 1}, "lookup": {"ack_timeout": 2, "empty": 1, "covered": 1}},
            "system": {"save": {"committed": 1, "write_failed": 1}, "analyser": {"finalise_failed": 1}},
        })

    def test_native_draft_accepts_every_allowed_outcome_at_its_stage(self):
        outcomes = {
            "proof": ("disabled provider_missing save_missing audio_missing mapping_missing "
                      "mapping_split mapping_incomplete ineligible eligible"),
            "lookup": ("disabled no_admission windowed unavailable pressure interrupted cancelled "
                       "request_failed input_timeout ack_timeout interval_gap unsliceable empty covered"),
            "queue": "full",
            "save": ("windowed proof_expired media_changed reader_missing decode_failed provider_failed "
                     "reader_busy read_budget privacy_check verification_failed "
                     "no_result empty invalid stale_row cancelled write_failed committed"),
            "analyser": "finalise_failed",
        }
        events = [(100, f"[NativeDraft] source=system stage={stage} outcome={outcome}")
                  for stage, items in outcomes.items() for outcome in items.split()]
        self.write_logs("retrace.log", (3600, "boundary"), *events)
        logs = self.collect()["logs"]
        self.assertEqual(logs["gaps"], [])
        self.assertEqual(logs["native_draft"], {
            "system": {stage: dict.fromkeys(items.split(), 1) for stage, items in outcomes.items()},
        })

    def test_native_draft_rejects_malformed_and_private_payloads(self):
        event = "[NativeDraft] source=microphone stage=lookup outcome=covered"
        for rejected in (
            event.replace("microphone", "private_source"),
            event.replace("lookup", "private_stage"),
            event.replace("covered", "private_outcome"),
            event.replace("lookup", "save"),
            event.replace("covered", "committed"),
            event.replace("source=", "source_id="),
            event.replace(" stage=", "\tstage="),
            event + " ",
            event + "_suffix",
            event + " details=private-path.aac",
            "[NativeDraft] " + event,
        ):
            with self.subTest(rejected=rejected):
                self.write_logs("retrace.log", (3600, "boundary"), (100, rejected))
                logs = self.collect()["logs"]
                self.assertEqual(logs["gaps"], ["malformed_event"])
                self.assertNotIn("native_draft", logs)
                self.assertNotIn("private", json.dumps(logs))

    def test_native_draft_ignores_embedded_messages_and_other_emitters(self):
        event = "[NativeDraft] source=system stage=save outcome=committed"
        for emitter, message in (
            ("[INFO] [Processing] Fixture.swift:10", "quoted private words " + event),
            ("[INFO] [Storage] Fixture.swift:10", event),
            ("[DEBUG] [Processing] Fixture.swift:10", event),
        ):
            with self.subTest(emitter=emitter, message=message):
                self.write_logs("retrace.log", (3600, "boundary"), (100, message), emitter=emitter)
                logs = self.collect()["logs"]
                self.assertEqual(logs["gaps"], [])
                self.assertNotIn("native_draft", logs)

    def test_preview_uses_newest_summary_per_track_and_path_only_once(self):
        def sample(source, run, p95):
            return (f"[PERF] audio.live.{source}.{run}.sample_to_draw_ms "
                    f"n=20 total=20 latest=1260.0ms p50=1250.0ms p95={p95}.0ms min=900.0ms max=4120.0ms")

        earlier = sample("microphone", "cold", 3200)
        current = sample("microphone", "cold", 1540)
        self.write_logs("retrace.old.log", (3700, "older"), (1900, earlier))
        self.write_logs("retrace.log", (1200, current), (1100, sample("system", "windowedFallback", 2340)),
                        (1000, sample("microphone", "warm", 1530).replace("sample_to_draw", "sample_to_append")),
                        (500, "quoted words " + earlier), (200, sample("private", "cold", 4120)),
                        (150, earlier + " private suffix"), (-1, earlier))
        logs = self.collect()["logs"]
        metrics = logs["preview_summaries"]
        self.assertEqual(set(metrics), {"microphone.cold", "microphone.warm", "system.windowedFallback"})
        self.assertEqual(metrics["microphone.cold"]["sample_to_draw"], {
            "age_seconds": 1200, "samples": 20, "latest_ms": 1260, "p50_ms": 1250, "p95_ms": 1540})
        self.assertNotIn("sample_to_draw", metrics["microphone.warm"])
        self.assertIn("malformed_event", logs["gaps"])
        self.assertNotIn("private", json.dumps(logs))

    def test_log_unavailable_and_truncated_coverage(self):
        self.assertEqual(self.collect()["logs"]["status"], "unavailable")
        self.write_logs("retrace.log", (3610, "section"), (100, "X" * 192), (10, "section"))
        with patch.object(health, "LOG_BYTES_PER_FILE", 120):
            logs = self.collect()["logs"]
        self.assertEqual(logs["status"], "partial")
        self.assertEqual(logs["gaps"], ["byte_limit", "hour_start_not_covered"])

    def test_audio_persistence_counts_stages_and_fallback_independently_across_rotation(self):
        self.add(4)
        self.write_logs("retrace.old.log",
                        (3700, MEDIA_SAVE_FAILED + "older private path"),
                        (3600, MEDIA_SAVE_FAILED + "a private path"),
                        (3500, FALLBACK),
                        emitter=MANAGER_ERROR)
        self.write_logs("retrace.log",
                        (100, PENDING_ROW_FAILED + "private SQLite error"),
                        (100, FALLBACK),
                        (99, IMMEDIATE_ERROR + "private recognition error"),
                        (-1, PENDING_ROW_FAILED + "future private error"),
                        emitter=MANAGER_ERROR)
        result = self.collect()
        self.assertLess(result["sources"]["microphone"]["last_recording_end_age_seconds"], 60)
        self.assertEqual(result["logs"]["status"], "ok")
        self.assertEqual(result["logs"]["audio_persistence"], {
            "media_save_failures": 1,
            "pending_row_registration_failures": 1,
            "fallback_invocations": 2,
            "immediate_transcription_errors": 1,
        })
        self.assertNotIn("private", json.dumps(result))

    def test_audio_persistence_requires_the_exact_source_and_message_shape(self):
        for emitter in (MANAGER_ERROR.replace(".swift", "Backup.swift"),
                        MANAGER_ERROR.replace("[Processing]", "[Storage]"),
                        MANAGER_ERROR.replace("[❌ ERROR]", "[INFO]")):
            with self.subTest(emitter=emitter):
                self.write_logs("retrace.log", (3650, "boundary"),
                                (100, MEDIA_SAVE_FAILED + "quoted detail"),
                                (99, PENDING_ROW_FAILED + "quoted detail"),
                                (98, FALLBACK), (97, IMMEDIATE_ERROR + "quoted detail"),
                                emitter=emitter)
                self.assertEqual(self.collect()["logs"]["audio_persistence"], {
                    "media_save_failures": 0, "pending_row_registration_failures": 0,
                    "fallback_invocations": 0, "immediate_transcription_errors": 0,
                })

        self.write_logs("retrace.log", (3650, "boundary"),
                        (100, "quoted " + PENDING_ROW_FAILED + "private detail"),
                        (99, "[AudioProcessingManager] Failed to load queued batch audio: private detail"),
                        (98, "[AudioProcessingManager] Saved audio context registration failed; recording remains available"),
                        (97, PENDING_ROW_FAILED),
                        (96, FALLBACK + " private detail"),
                        emitter=MANAGER_ERROR)
        logs = self.collect()["logs"]
        self.assertEqual(logs["gaps"], ["malformed_event"])
        self.assertEqual(logs["audio_persistence"], {
            "media_save_failures": 0, "pending_row_registration_failures": 0,
            "fallback_invocations": 0, "immediate_transcription_errors": 0,
        })
        self.assertNotIn("private", json.dumps(logs))


if __name__ == "__main__":
    unittest.main()
