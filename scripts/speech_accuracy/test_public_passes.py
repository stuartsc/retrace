"""Offline regressions for the pinned public XCTest transcript report."""

from hashlib import sha256
import json
import struct
from unittest import TestCase, mock

from speech_accuracy import public_passes as replay


class PublicPassesTests(TestCase):
    clips = [
        ["vctk_sentences", "a", "Bob took one, not two.", "a.f32", "digest"],
        ["attenuated_45dbfs", "a", "Bob took one, not two.", "a_-45.f32", "digest"],
    ]

    def row(self, index):
        return {
            "index": index, "corpus": replay.PCM_SHA256, "samples": 100,
            "baseline": "Bob took one", "draft": "He took one, not two",
            "quality": "Bob took one, not two", "selected": "Bob took one, not two",
            "decision": "stage=quality reason=correction gate=eligible",
            "baseline_ms": 40 + index, "draft_ms": 20 + index, "quality_ms": 80 + index,
        }

    def log(self, rows, case_result="passed", tail="trailing stdout"):
        case = replay.CASE
        return "\n".join([
            "Test Suite 'Selected tests' started at 2026-12-29 12:34:56.000.",
            f"Test Case '{case}' started.",
            *["PUBLIC_REPLAY " + json.dumps(row) for row in rows],
            f"Test Case '{case}' {case_result} (1.000 seconds).",
            "Test Suite 'Selected tests' passed at 2026-12-29 12:34:57.000.",
            "    Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            tail,
        ])

    def test_pcm_conversion_encodes_clamped_int16_and_length_prefix(self):
        samples = [-2, -1, -0.5, 0, 0.5, 1, 2]
        raw = struct.pack("<7f", *samples)
        self.assertEqual(replay.pcm_clip(raw, 7), struct.pack("<I7h", 7, -32767, -32767, -16383, 0,
                                                             16383, 32767, 32767))
        with self.assertRaises(ValueError):
            replay.pcm_clip(struct.pack("<f", float("nan")), 1)
        with self.assertRaises(ValueError):
            replay.pcm_clip(raw[:-1], 7)

    def test_inventory_rejects_reference_changes_reordering_and_missing_rows(self):
        digest = sha256(replay.canonical_json(self.clips)).hexdigest()
        changed = [row[:] for row in self.clips]
        changed[0][2] = "different reference"
        with mock.patch.multiple(replay, INVENTORY_SHA256=digest, SAMPLE_COUNTS=(100, 100)):
            self.assertEqual(replay.validate_inventory(self.clips), self.clips)
            for rows in (changed, self.clips[::-1], self.clips[:1]):
                with self.subTest(rows=rows), self.assertRaisesRegex(ValueError, "inventory"):
                    replay.validate_inventory(rows)

    def test_reads_direct_xctest_log_and_reports_only_grouped_aggregates(self):
        with mock.patch.object(replay, "SAMPLE_COUNTS", (100, 100)):
            rows = replay.parse_log(self.log([self.row(0), self.row(1)]))
        report = replay.report(self.clips, rows)
        original = report["cohorts"]["vctk_sentences"]
        quiet = report["cohorts"]["attenuated_45dbfs"]
        self.assertEqual(original["passes"]["baseline"]["wer_percent"], 40.0)
        self.assertEqual(original["passes"]["selected"]["exact_first_word"], 1)
        self.assertEqual(original["passes"]["selected"]["entities_correct"], 1)
        self.assertEqual(original["passes"]["selected"]["numbers_correct"], 2)
        self.assertEqual(original["passes"]["selected"]["negations_correct"], 1)
        self.assertEqual(original["comparisons"]["selected_vs_draft"]["improved"], 1)
        self.assertEqual(original["selection"]["quality_selected"], 1)
        self.assertEqual(original["timing"]["first_clip_ms"]["draft"], 20)
        self.assertIsNone(quiet["timing"]["first_clip_ms"])
        self.assertEqual(quiet["timing"]["subsequent_clips_ms"]["draft"]["median"], 21)
        self.assertNotIn("Bob", json.dumps(report))
        self.assertNotIn("He took", json.dumps(report))

    def test_accepts_replay_rows_flushed_after_the_xctest_summary(self):
        rows = [self.row(0), self.row(1)]
        lines = self.log(rows).splitlines()
        replay_lines = [line for line in lines if line.startswith(replay.PREFIX)]
        other_lines = [line for line in lines if not line.startswith(replay.PREFIX)]
        with mock.patch.object(replay, "SAMPLE_COUNTS", (100, 100)):
            self.assertEqual(replay.parse_log("\n".join(other_lines + replay_lines)), rows)

    def test_rejects_missing_repeated_mismatched_and_failed_replays(self):
        rows = [self.row(0), self.row(1)]
        invalid = [
            self.log(rows[:1]),
            self.log([*rows, self.row(1)]),
            self.log([rows[0], dict(rows[1], samples=101)]),
            self.log([rows[0], dict(rows[1], draft_ms=float("inf"))]),
            self.log([rows[0], dict(rows[1], selected="unrelated")]),
            self.log(rows, case_result="failed"),
            self.log(rows).split(f"Test Case '{replay.CASE}' passed")[0],
            self.log(rows).replace("'Selected tests' passed", "'Selected tests' failed"),
            self.log(rows).replace("0 failures (0 unexpected)", "1 failure (1 unexpected)"),
        ]
        with mock.patch.object(replay, "SAMPLE_COUNTS", (100, 100)):
            for log in invalid:
                with self.subTest(log=log), self.assertRaises(ValueError):
                    replay.parse_log(log)
