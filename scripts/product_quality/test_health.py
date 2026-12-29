from contextlib import closing
from datetime import datetime, timezone
import json
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import health


NOW = 1_800_000_000
SCHEMA = """
CREATE TABLE audio_captures (
    id INTEGER PRIMARY KEY, start_time INTEGER, end_time INTEGER, source TEXT,
    transcript_status TEXT, transcription_pass INTEGER, quality_flags TEXT,
    text TEXT, batch_audio_path TEXT, audio_path TEXT
);
CREATE INDEX idx_audio_captures_time ON audio_captures(start_time, end_time);
CREATE INDEX idx_audio_captures_transcript_status ON audio_captures(transcript_status, start_time);
"""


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
            flags=None, text="sensitive words", batch="private input batch", raw=None):
        start = (NOW - age) * 1000
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute(
                "INSERT INTO audio_captures VALUES (NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (start, start + 100, source, status, stage, flags, text, batch, raw),
            )

    def collect(self):
        return health._collect(self.database, self.logs, now=NOW)

    def write_logs(self, name, *events):
        with (self.logs / name).open("wb") as handle:
            for age, message in events:
                instant = datetime.fromtimestamp(NOW - age, timezone.utc)
                prefix = instant.isoformat(timespec="milliseconds").replace("+00:00", "Z")
                handle.write(f"[{prefix}] [INFO] [Processing] Fixture.swift:10 - {message}\n".encode())

    def test_privacy_table_with_even_one_row_blocks_all_content_and_logs(self):
        self.add(100)
        with closing(sqlite3.connect(self.database)) as db, db:
            db.executescript(
                "CREATE TABLE retrace_audio_privacy_interval(state TEXT);"
                "INSERT INTO retrace_audio_privacy_interval VALUES ('deleted_interval');"
                "DROP INDEX idx_audio_captures_time;"
            )
        with patch("health._read_logs", side_effect=AssertionError("logs accessed")):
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
            "pending_without_words": 1,
        })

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

    def test_queries_require_intended_indexes_and_database_open_is_read_only(self):
        with closing(sqlite3.connect(self.database)) as db:
            detail = " ".join(row[3] for row in db.execute(
                "EXPLAIN QUERY PLAN " + health.WINDOW_QUERY,
                dict.fromkeys(("day", "quarter", "hour", "now"), 0),
            ))
            self.assertIn("SEARCH main.audio_captures USING INDEX idx_audio_captures_time", detail)
            detail = " ".join(row[3] for row in db.execute("EXPLAIN QUERY PLAN " + health.BACKLOG_QUERY))
            self.assertIn("USING COVERING INDEX idx_audio_captures_transcript_status", detail)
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

    def test_log_unavailable_and_truncated_coverage(self):
        self.assertEqual(self.collect()["logs"]["status"], "unavailable")
        self.write_logs("retrace.log", (3610, "section"), (100, "X" * 192), (10, "section"))
        with patch.object(health, "LOG_BYTES_PER_FILE", 120):
            logs = self.collect()["logs"]
        self.assertEqual(logs["status"], "partial")
        self.assertEqual(logs["gaps"], ["byte_limit", "hour_start_not_covered"])


if __name__ == "__main__":
    unittest.main()
