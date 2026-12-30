import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

from paced_report import (
    DraftWindow, InputError, PRESENTATION_TEST, REPLAY_TEST, SavedRow, load_reference, passage_texts,
    reconstruct_live, replay_records, score_layers, validate_recordings, verify_linkage, verify_test_receipts,
    verify_xctest, wire,
)


def span(start, end, text):
    return {"start": start, "end": end, "text": text}


def snapshot(seen, *spans):
    return {"seenFrames": seen, "spans": list(spans)}


def encoded(obj):
    return base64.b64encode(json.dumps(obj).encode()).decode()


class PacedLiveTests(unittest.TestCase):
    def test_archives_only_spans_entirely_before_the_new_snapshot(self):
        changes = [
            snapshot(1),
            snapshot(26, span(2, 10, "kept"), span(10, 20, "withdrawn"), span(20, 25, "old")),
            snapshot(31, span(15, 20, "revised"), span(20, 30, "longer")),
            snapshot(41, span(20, 30, "longest"), span(30, 40, "new")),
        ]
        result, final = reconstruct_live(changes, 100)
        self.assertEqual([row.text for row in result], ["kept", "revised", "longest", "new"])
        self.assertEqual([row.text for row in final], ["longest", "new"])

    def test_rejects_overlapping_snapshot_ranges(self):
        changes = [snapshot(1), snapshot(30, span(2, 20, "first"), span(19, 27, "second"))]
        with self.assertRaisesRegex(InputError, "snapshot_overlap"):
            reconstruct_live(changes, 100)

    def test_rejects_a_new_snapshot_overlapping_an_evicted_span(self):
        changes = [
            snapshot(1),
            snapshot(15, span(2, 12, "first")),
            snapshot(21, span(12, 19, "second")),
            snapshot(24, span(11, 22, "overlapping")),
        ]
        with self.assertRaisesRegex(InputError, "evicted_span_overlap"):
            reconstruct_live(changes, 100)

    def test_rejects_missing_baseline_and_future_samples(self):
        cases = (
            ([snapshot(5, span(2, 4, "first")), snapshot(10, span(2, 8, "second"))], "snapshot_baseline"),
            ([snapshot(1), snapshot(5, span(2, 6, "future"))], "receipt_integer"),
        )
        for changes, category in cases:
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                reconstruct_live(changes, 100)


class PacedReceiptTests(unittest.TestCase):
    def setUp(self):
        self.lines = [
            "[2026-12-30T12:20:00Z] [DEBUG] [ProcessinPACED_PUBLIC " + encoded(snapshot(2)),
            "PACED_PUBLIC " + encoded(snapshot(30, span(2, 20, "first"))),
            "PACED_METRICS {}",
            "PACED_DELAY_NS 123",
            "PACED_ROWS 1 PENDING 1",
            "PACED_SAVED " + encoded(span(2, 20, "first")),
            "PACED_PROOF indexed=1 verified=1 recovery=1 covered=50",
            "PACED_PRESENTATION_INPUT " + encoded({}),
        ]

    def test_recovers_first_snapshot_from_combined_log(self):
        records = replay_records("\n".join(self.lines).encode())
        self.assertEqual(wire(records["PUBLIC"][0]), snapshot(2))
        self.assertEqual(len(records["PUBLIC"]), 2)

    def test_restores_metrics_interrupted_by_the_snapshot_block(self):
        first = "PACED_PUBLIC " + encoded(snapshot(2))
        lines = [
            'PACED_METRICS {"submitted' + first,
            self.lines[1],
            'Results":1}',
            *self.lines[3:],
        ]
        records = replay_records("\n".join(lines).encode())
        self.assertEqual(json.loads(records["METRICS"][0]), {"submittedResults": 1})
        self.assertEqual(wire(records["PUBLIC"][0]), snapshot(2))
        with self.assertRaisesRegex(InputError, "replay_marker"):
            replay_records("\n".join(lines[:2] + lines[3:]).encode())

    def test_rejects_missing_duplicate_unexpected_and_failed_receipts(self):
        jobs = (
            (self.lines[:-1], "replay_receipt_count"),
            (self.lines + [self.lines[-1]], "replay_receipt_count"),
            (self.lines + ["PACED_UNEXPECTED xyz"], "replay_marker"),
            (self.lines + ["Test Case 'replay' failed (5 seconds)."], "test_failure"),
            (self.lines + ["RETRACE_XCTEST_EXIT status=1"], "test_failure"),
        )
        for lines, category in jobs:
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                replay_records("\n".join(lines).encode())

    def test_rejects_duplicate_json_fields(self):
        duplicate = base64.b64encode(b'{"seenFrames":1,"seenFrames":2}').decode()
        with self.assertRaisesRegex(InputError, "duplicate_reference_field"):
            wire(duplicate)

    def test_saved_text_must_match_handoff_and_recording_coverage(self):
        row = {
            "id": 1, "text": "first turn", "startTime": 10, "endTime": 20, "createdAt": 20,
            "path": "fixture/audio", "status": "pending",
            "original": {
                "recordingGeneration": "generation", "continuityID": "continuity", "startSample": 0,
                "sampleCount": 50, "sampleRate": 16_000, "approximateOrigin": 10,
            },
            "excerpt": {"samples": [2, 20], "windows": [[2, 12], [12, 20]], "lengths": [5, 4], "grant": 0},
        }
        saved, _ = reconstruct_live([snapshot(1), snapshot(21, span(2, 20, "first turn"))], 50)
        recordings, _, _ = validate_recordings([row], saved, 50)
        self.assertEqual(recordings[0]["fileSamples"], [0, 50])
        with self.assertRaisesRegex(InputError, "saved_receipt_mismatch"):
            validate_recordings([row], [], 50)
        row["original"]["startSample"] = 1
        row["original"]["sampleCount"] = 49
        with self.assertRaisesRegex(InputError, "recording_coverage"):
            validate_recordings([row], saved, 50)

    def test_projection_checks_sources_without_scoring_alternatives(self):
        saved = {
            1: SavedRow("first turn first turn", (
                DraftWindow(0, 0, ("first", "turn")), DraftWindow(10, 0, ("first", "turn")),
            )),
            2: SavedRow("first turn onward", (DraftWindow(10, 0, ("first", "turn", "onward")),)),
            3: SavedRow("other wording"),
        }
        preview = {"current": "open turn"}
        earlier = {
            "rowID": 1, "live": False, "text": "first turn", "originalRecordingWording": saved[1].text,
            "alternatives": [{"rowID": 3, "text": "other wording"}],
        }
        current = {"live": True, "trace": "current", "text": "open turn", "alternatives": []}
        reading = passage_texts([earlier, current], saved, preview, live_allowed=True)
        self.assertEqual(reading.texts, ["first turn", "open turn"])
        self.assertEqual(reading.earlier_endings, 0)
        with self.assertRaisesRegex(InputError, "passage_source"):
            passage_texts([current], saved, preview, live_allowed=False)
        with self.assertRaisesRegex(InputError, "passage_preview"):
            passage_texts([current], saved, {}, live_allowed=True)
        with self.assertRaisesRegex(InputError, "passage_preview"):
            passage_texts([current, current], saved, preview, live_allowed=True)
        changed = {**current, "text": "Open turn"}
        with self.assertRaisesRegex(InputError, "passage_preview"):
            passage_texts([changed], saved, preview, live_allowed=True)

    def test_rejects_fabricated_wording_and_unverified_omissions(self):
        saved = {1: SavedRow("the red bicycle arrived", (DraftWindow(0, 5, ("the", "red", "bicycle", "arrived")),))}
        source = {"rowID": 1, "live": False, "originalRecordingWording": saved[1].text, "alternatives": []}
        for fabricated in ("the blue bicycle", "the bicycle arrived", "red bicycle arrive", "The red bicycle"):
            with self.subTest(fabricated=fabricated), self.assertRaisesRegex(InputError, "passage_fabricated_wording"):
                passage_texts([{**source, "text": fabricated}], saved, {}, live_allowed=False)
        legitimate_words = {**source, "text": "the red bicycle"}
        for start, grant in ((1, 5), (0, 6)):
            saved[2] = SavedRow(saved[1].text, (DraftWindow(start, grant, tuple(saved[1].text.split())),))
            with self.subTest(start=start, grant=grant), self.assertRaisesRegex(InputError, "passage_unproven_trim"):
                passage_texts([legitimate_words], saved, {}, live_allowed=False)

    def test_contiguous_middle_needs_evidence_for_both_edges(self):
        saved = {
            1: SavedRow("opening middle ending", (
                DraftWindow(0, 1, ("opening",)), DraftWindow(5, 1, ("middle",)), DraftWindow(10, 1, ("ending",)),
            )),
            2: SavedRow("opening", (DraftWindow(0, 1, ("opening",)),)),
            3: SavedRow("ending", (DraftWindow(10, 1, ("ending",)),)),
        }
        row = {
            "rowID": 1, "live": False, "text": "middle", "originalRecordingWording": saved[1].text,
            "alternatives": [],
        }
        self.assertEqual(passage_texts([row], saved, {}, live_allowed=False).texts, ["middle"])
        saved.pop(3)
        with self.assertRaisesRegex(InputError, "passage_unproven_trim"):
            passage_texts([row], saved, {}, live_allowed=False)

    def test_earlier_raw_ending_is_counted_and_not_scored_as_primary_text(self):
        old = "We saw the waves turn around."
        new = "We saw the waves turn round. Then we left."
        saved = {
            1: SavedRow("Opening. " + old, (
                DraftWindow(0, 0, ("Opening.",)), DraftWindow(20, 0, tuple(old.split())),
            )),
            2: SavedRow(new, (DraftWindow(20, 0, tuple(new.split())),)),
        }
        row = {
            "rowID": 1, "live": False, "text": "Opening.", "originalRecordingWording": saved[1].text,
            "earlierDraftEnding": "around.", "alternatives": [],
        }
        reading = passage_texts([row], saved, {}, live_allowed=False)
        self.assertEqual(reading.texts, ["Opening."])
        self.assertEqual(reading.earlier_endings, 1)
        with self.assertRaisesRegex(InputError, "earlier_draft_ending"):
            passage_texts([{**row, "earlierDraftEnding": "around"}], saved, {}, live_allowed=False)
        row.pop("earlierDraftEnding")
        with self.assertRaisesRegex(InputError, "passage_unproven_trim"):
            passage_texts([row], saved, {}, live_allowed=False)
        legacy = passage_texts([row], saved, {}, live_allowed=False, legacy_unlinked=True)
        self.assertEqual(legacy.earlier_endings, 0)
        self.assertEqual(legacy.hidden_endings, 1)


class PacedLinkageTests(unittest.TestCase):
    def setUp(self):
        self.snapshots = [
            encoded(snapshot(1)),
            encoded(snapshot(10, span(3, 5, "first"))),
            encoded(snapshot(20, span(4, 14, "second"))),
        ]
        lines = "".join(f"PACED_PUBLIC {payload}\n" for payload in self.snapshots)
        self.sequence = hashlib.sha256(lines.encode()).hexdigest()
        self.handoff = {"spacing": "room", "sequenceSHA256": self.sequence}
        self.handoff_bytes = json.dumps(self.handoff, indent=2).encode()
        self.view = {"inputSHA256": hashlib.sha256(self.handoff_bytes).hexdigest()}
        self.records = {"PUBLIC": list(self.snapshots), "SEQUENCE": [f"3 {self.sequence}"]}

    def verify(self):
        return verify_linkage(self.records, self.handoff, self.handoff_bytes, self.view)

    def test_valid_hashes_link_exact_handoff_bytes_and_sequence(self):
        self.assertEqual(self.verify(), "verified")

    def test_old_replays_are_explicitly_unlinked(self):
        self.records.pop("SEQUENCE")
        self.handoff.pop("sequenceSHA256")
        self.view.pop("inputSHA256")
        self.assertEqual(self.verify(), "legacy_unlinked")

    def test_rejects_each_missing_linkage_field(self):
        for obj, field in ((self.records, "SEQUENCE"), (self.handoff, "sequenceSHA256"),
                           (self.view, "inputSHA256")):
            with self.subTest(field=field):
                prior = obj.pop(field)
                with self.assertRaisesRegex(InputError, "receipt_linkage_incomplete"):
                    self.verify()
                obj[field] = prior

    def test_rejects_a_dropped_snapshot(self):
        self.records["PUBLIC"].pop(1)
        with self.assertRaisesRegex(InputError, "sequence_receipt_count"):
            self.verify()

    def test_rejects_tampered_or_reordered_snapshots(self):
        for payloads in (
            [self.snapshots[0], self.snapshots[2], self.snapshots[1]],
            [*self.snapshots[:2], encoded(snapshot(20, span(4, 14, "changed")))],
        ):
            with self.subTest(payloads=payloads):
                self.records["PUBLIC"] = payloads
                with self.assertRaisesRegex(InputError, "sequence_digest"):
                    self.verify()

    def test_rejects_wrong_handoff_hash_even_if_parsed_values_agree(self):
        self.handoff_bytes = json.dumps(self.handoff).encode()
        with self.assertRaisesRegex(InputError, "presentation_input_digest"):
            self.verify()

    def test_rejects_wrong_sequence_hash_inside_handoff(self):
        self.handoff["sequenceSHA256"] = "a" * 64
        with self.assertRaisesRegex(InputError, "sequence_digest"):
            self.verify()

    def test_sequence_marker_must_immediately_follow_the_snapshot_block(self):
        public = [f"PACED_PUBLIC {payload}" for payload in self.snapshots]
        marker = f"PACED_SEQUENCE 3 {self.sequence}"
        tail = [
            "PACED_DELAY_NS 123",
            "PACED_ROWS 1 PENDING 1",
            "PACED_SAVED " + encoded(span(3, 14, "saved")),
            "PACED_PROOF indexed=1 verified=1 recovery=1 covered=50",
            "PACED_PRESENTATION_INPUT " + encoded(self.handoff),
        ]
        spliced = ['PACED_METRICS {"submitted' + public[0], *public[1:], marker, 'Results":1}', *tail]
        records = replay_records("\n".join(spliced).encode())
        self.assertEqual(records["SEQUENCE"], self.records["SEQUENCE"])
        misplaced = [*public, "PACED_METRICS {}", marker, *tail]
        with self.assertRaisesRegex(InputError, "sequence_receipt_order"):
            replay_records("\n".join(misplaced).encode())


def test_envelope(test, *, exit_code=0):
    module, suite, method = test
    bundle = "RetracePackageTests.xctest"
    when = "2026-12-31 01:08:00.068"
    summary = "Executed 1 test, with 0 failures (0 unexpected) in 1.001 (1.002) seconds"
    return [
        *(f"Test Suite '{name}' started at {when}." for name in ("Selected tests", bundle, suite)),
        f"Test Case '-[{module}.{suite} {method}]' started.",
        f"Test Case '-[{module}.{suite} {method}]' passed (1.000 seconds).",
        *(line for name in (suite, bundle, "Selected tests")
          for line in (f"Test Suite '{name}' passed at {when}.", summary)),
        f"PACED_EXIT {exit_code}",
    ]


class PacedCompletionTests(unittest.TestCase):
    def test_requires_a_passing_envelope_for_the_expected_test(self):
        replay = "\n".join(test_envelope(REPLAY_TEST)).encode()
        verify_xctest(replay, REPLAY_TEST)
        with self.assertRaisesRegex(InputError, "xctest_result"):
            verify_xctest(replay, PRESENTATION_TEST)

    def test_rejects_failure_incomplete_suite_and_ambiguous_exit(self):
        baseline = test_envelope(REPLAY_TEST)
        cases = (
            (test_envelope(REPLAY_TEST, exit_code=1), "xctest_exit"),
            (baseline[:-1], "xctest_exit"),
            (baseline + ["PACED_EXIT 0"], "xctest_exit"),
            (baseline[:-3] + baseline[-1:], "xctest_result"),
            ([line.replace("0 failures", "1 failure") for line in baseline], "xctest_result"),
            (["** TEST FAILED", *baseline], "xctest_interrupted"),
        )
        for lines, category in cases:
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                verify_xctest("\n".join(lines).encode(), REPLAY_TEST)

    def test_requires_both_explicit_receipts_for_a_linked_run(self):
        verify_test_receipts("legacy_unlinked", None, None)
        with self.assertRaisesRegex(InputError, "xctest_receipts_required"):
            verify_test_receipts("verified", None, None)
        with TemporaryDirectory() as folder:
            replay = Path(folder) / "replay.err"
            presentation = Path(folder) / "presentation.err"
            replay.write_text("\n".join(test_envelope(REPLAY_TEST)) + "\n")
            presentation.write_text("\n".join(test_envelope(PRESENTATION_TEST)) + "\n")
            with self.assertRaisesRegex(InputError, "xctest_receipts_required"):
                verify_test_receipts("verified", replay, None)
            verify_test_receipts("verified", replay, presentation)


class PacedScoringTests(unittest.TestCase):
    def test_reports_insertions_and_counts_lost_reference_occurrences(self):
        expected = ["one", "two", "three", "two"]
        layers = {
            "live": ["one two three two"],
            "raw_saved": ["one two three two two"],
            "history": ["one three two"],
            "live_and_history": ["one three two"],
        }
        score = score_layers(expected, layers)
        self.assertEqual(score["raw_saved"]["insertions"], 1)
        self.assertEqual(score["raw_saved"]["correct_live_words_lost"], 0)
        self.assertEqual(score["history"]["matching_words"], 3)
        self.assertEqual(score["history"]["correct_live_words_lost"], 1)
        self.assertEqual(score["live_and_history"]["word_error_rate"], .25)

    def test_rejects_unpinned_pcm(self):
        with TemporaryDirectory() as folder:
            pcm = Path(folder) / "fixture.bin"
            pcm.write_bytes(b"not the public fixture")
            with self.assertRaisesRegex(InputError, "pcm_digest"):
                load_reference(Path(folder) / "inventory", pcm)

    def test_cli_reports_only_a_category_for_unreadable_input(self):
        script = Path(__file__).with_name("paced_report.py")
        unknown = "/fixture/PRIVATE-INPUT-NAME"
        result = subprocess.run(
            [sys.executable, "-B", str(script), "--inventory", unknown, "--pcm", unknown,
             "--replay-log", unknown, "--presentation", unknown],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stdout, "")
        self.assertEqual(json.loads(result.stderr), {"error": "unreadable_input"})


if __name__ == "__main__":
    unittest.main()
