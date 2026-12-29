"""Offline regressions for the pinned public XCTest transcript report."""

from hashlib import sha256
import json
import struct
from unittest import TestCase, mock

from speech_accuracy import public_passes as replay


class PublicPassesTests(TestCase):
    executable_sha256 = sha256(b"synthetic test executable").hexdigest()
    clips = [
        ["vctk_sentences", "a", "Bob took one, not two.", "a.f32", "digest"],
        ["attenuated_45dbfs", "a", "Bob took one, not two.", "a_-45.f32", "digest"],
    ]
    receipt = {
        "version": 1, "corpus_sha256": replay.PCM_SHA256,
        "preview_model_sha256": replay.PREVIEW_MODEL_SHA256, "quality_model_sha256": replay.QUALITY_MODEL_SHA256,
        "test_executable_sha256": executable_sha256, "use_gpu": False, "threads": 1,
    }

    def row(self, index):
        return {
            "index": index, "corpus": replay.PCM_SHA256, "samples": 100,
            "baseline": "Bob took one", "draft": "He took one, not two",
            "quality": "Bob took one, not two", "selected": "Bob took one, not two",
            "decision": "stage=quality reason=correction before=5 after=5 matched=4 "
                        "coveragePct=80 modelConfidencePct=90 gate=eligible",
            "changes_words": True,
            "baseline_ms": 40 + index, "draft_ms": 20 + index, "quality_ms": 80 + index,
        }

    def log(self, rows, case_result="passed", tail="trailing stdout", receipt=None):
        case = replay.CASE
        receipt = self.receipt if receipt is None else receipt
        return "\n".join([
            "Test Suite 'Selected tests' started at 2026-12-29 12:34:56.000.",
            "Test Suite 'RetracePackageTests.xctest' started at 2026-12-29 12:34:56.000.",
            "Test Suite 'PublicTranscriptReplayTests' started at 2026-12-29 12:34:56.000.",
            f"Test Case '{case}' started.",
            replay.RECEIPT_PREFIX + json.dumps(receipt),
            *["PUBLIC_REPLAY " + json.dumps(row) for row in rows],
            f"Test Case '{case}' {case_result} (1.000 seconds).",
            "Test Suite 'PublicTranscriptReplayTests' passed at 2026-12-29 12:34:57.000.",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            "Test Suite 'RetracePackageTests.xctest' passed at 2026-12-29 12:34:57.000.",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            "Test Suite 'Selected tests' passed at 2026-12-29 12:34:57.000.",
            "    Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            tail,
        ])

    def parse(self, log, executable_sha256=None):
        with mock.patch.object(replay, "SAMPLE_COUNTS", (100, 100)):
            return replay.parse_log(log, self.executable_sha256 if executable_sha256 is None else executable_sha256)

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
        receipt, rows = self.parse(self.log([self.row(0), self.row(1)]))
        report = replay.report(self.clips, rows, receipt)
        self.assertEqual(report["replay_receipt"], self.receipt)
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

    def test_accepts_replay_receipt_and_rows_flushed_after_the_xctest_summary(self):
        rows = [self.row(0), self.row(1)]
        lines = self.log(rows).splitlines()
        prefixes = (replay.PREFIX, replay.RECEIPT_PREFIX)
        replay_lines = [line for line in lines if line.startswith(prefixes)]
        other_lines = [line for line in lines if not line.startswith(prefixes)]
        self.assertEqual(self.parse("\n".join(other_lines + replay_lines)), (self.receipt, rows))

    def test_receipt_rejects_missing_repeated_unbound_and_non_strict_metadata(self):
        rows = [self.row(0), self.row(1)]
        log = self.log(rows)
        receipt_line = next(line for line in log.splitlines() if line.startswith(replay.RECEIPT_PREFIX))
        invalid = [
            log.replace(receipt_line + "\n", ""),
            log.replace(receipt_line, receipt_line + "\n" + receipt_line),
            log.replace(receipt_line, receipt_line.replace('"version": 1', '"version": 1, "version": 1')),
            receipt_line + "\n" + log.replace(receipt_line + "\n", ""),
            log.replace(receipt_line + "\n", "") + "\n" + receipt_line,
            self.log(rows, receipt={key: value for key, value in self.receipt.items() if key != "version"}),
            *[self.log(rows, receipt=dict(self.receipt, **change)) for change in (
                {"version": True}, {"preview_model_sha256": "a" * 64}, {"quality_model_sha256": "b" * 64},
                {"corpus_sha256": "c" * 64}, {"test_executable_sha256": "d" * 64}, {"threads": 2},
                {"threads": 1.0}, {"use_gpu": True}, {"use_gpu": 0}, {"path": "unexpected"},
            )],
        ]
        for log in invalid:
            with self.subTest(log=log), self.assertRaises(ValueError):
                self.parse(log)
        with self.assertRaisesRegex(ValueError, "XCTest executable"):
            self.parse(self.log(rows), executable_sha256="f" * 64)

    def test_enforces_both_gate_and_swift_word_change_decisions(self):
        first = self.row(0)
        second = self.row(1)
        keep_decision = second["decision"].replace("gate=eligible", "gate=keep")
        for valid in (
            dict(second, decision=keep_decision, selected=second["draft"]),
            dict(second, changes_words=False, quality=second["draft"] + ".", selected=second["draft"]),
        ):
            self.assertEqual(self.parse(self.log([first, valid]))[1], [first, valid])
        for invalid in (
            dict(second, selected=second["draft"]),
            dict(second, decision=keep_decision),
            dict(second, changes_words=False),
            dict(second, changes_words=1),
            dict(second, changes_words=True, quality=second["draft"], selected=second["draft"]),
        ):
            with self.subTest(row=invalid), self.assertRaisesRegex(ValueError, "selection"):
                self.parse(self.log([first, invalid]))

    def test_rejects_missing_repeated_mismatched_and_failed_replays(self):
        rows = [self.row(0), self.row(1)]
        log = self.log(rows)
        lines = log.splitlines()
        invalid = [
            self.log(rows[:1]),
            self.log([*rows, self.row(1)]),
            self.log([rows[0], dict(rows[1], samples=101)]),
            self.log([rows[0], dict(rows[1], draft_ms=float("inf"))]),
            self.log([rows[0], dict(rows[1], selected="unrelated")]),
            self.log(rows, case_result="failed"),
            log.split(f"Test Case '{replay.CASE}' passed")[0],
            log.replace("'Selected tests' passed", "'Selected tests' failed"),
            log.replace("0 failures (0 unexpected)", "1 failure (1 unexpected)"),
            "\n".join(lines[:1] + lines[2:]),
            "\n".join(lines[:1] + [lines[2], lines[1]] + lines[3:]),
            "\n".join(lines[:1] + [lines[1], *lines[1:]]),
            "\n".join(lines[:-2] + lines[-1:]),
            "\n".join(lines[:-3] + [lines[-2], lines[-3], lines[-1]]),
            log.replace("trailing stdout", "Test Case '-[OtherTests testRun]' started."),
        ]
        for log in invalid:
            with self.subTest(log=log), self.assertRaises(ValueError):
                self.parse(log)
