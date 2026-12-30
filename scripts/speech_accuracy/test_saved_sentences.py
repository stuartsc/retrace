"""Regression checks for the saved sentence score and input gates."""

import hashlib
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from speech_accuracy import saved_sentences as saved


class SavedSentencesTests(unittest.TestCase):
    def setUp(self):
        self.rows = [
            dict.fromkeys(saved.COUNTS, 0) | {
                "index": index, "stage": stage, "words": "No, no more.",
                "attempts": int(stage == 1), "kept": int(stage == 1), "modelCalls": int(stage == 1),
                "aacSHA256": format(index + 1, "064x"),
            }
            for index in range(saved.CLIPS) for stage in saved.STAGES
        ]

    def test_report_tracks_lexical_changes_and_genuine_losses(self):
        self.rows[1].update(words="No more please", attempts=1, refined=1, modelCalls=1)
        self.rows[2].update(words="", attempts=1, refined=1, modelCalls=1)
        refs = [saved.tokens("No, no more.")] * saved.CLIPS
        report = saved.report(refs, saved.validate_results(self.rows))
        self.assertEqual(report["reference_words"], 72)
        stages = report["stages"]
        self.assertEqual((stages[2]["deletions"], stages[2]["insertions"]), (1, 1))
        self.assertEqual(stages[2]["wer_percent"], 2.78)
        self.assertEqual(stages[2]["counters"]["modelCalls"], 1)
        self.assertEqual(stages[2]["not_selected"], 23)
        self.assertEqual(stages[3]["clips_with_inference"], 1)
        self.assertEqual(stages[3]["empty_outputs"], 1)
        self.assertEqual(stages[3]["first_word_mismatches"], 1)
        self.assertEqual(stages[3]["unmatched_opening_words"], 1)
        pair = report["comparisons"]["1_to_2"]
        self.assertEqual((pair["improved"], pair["worse"], pair["equal"]), (0, 1, 23))
        # The dropped repeated word cannot be assigned to either reference position.
        self.assertEqual(pair["correct_words_lost"], 0)
        self.assertEqual(pair["aligned_word_count_decrease"], 1)
        self.assertEqual(report["comparisons"]["2_to_3"]["correct_words_lost"], 1)
        self.assertEqual(report["comparisons"]["1_to_3"]["correct_negations_lost"], 2)
        self.assertNotIn("No, no more.", json.dumps(report))

    def test_negations_and_recovered_words(self):
        ref = saved.tokens("I can’t go and I will not.")
        self.assertEqual(ref[1], "can't")
        before, after = saved.measure(ref, "I can go and I will."), saved.measure(ref, "I can't go and I will not")
        pair = saved.compare([ref], [before], [after])
        self.assertEqual(pair["improved"], 1)
        self.assertEqual(pair["correct_words_recovered"], 2)
        self.assertEqual(pair["correct_negations_recovered"], 2)

    def test_misplaced_negation_is_not_a_recovery(self):
        ref = saved.tokens("not a b")
        before, after = saved.measure(ref, "d e f"), saved.measure(ref, "d e not")
        self.assertEqual(after.counts["correct"], 0)
        self.assertFalse(after.possible)
        self.assertEqual(saved.compare([ref], [before], [after])["correct_negations_recovered"], 0)

    def test_reject_empty_run_duplicate_audio_and_unattributed_changes(self):
        for pos, change in (
            (0, {"attempts": 0, "kept": 0, "modelCalls": 0}),
            (0, {"modelCalls": 0}), (0, {"modelCalls": 5}), (0, {"refined": 1, "kept": 0}),
            (1, {"attempts": 1}), (1, {"modelCalls": 1}), (1, {"words": "invented"}),
        ):
            bad = self.rows.copy()
            bad[pos] = bad[pos] | change
            with self.subTest(change=change), self.assertRaises(saved.InputError):
                saved.validate_results(bad)
        with self.assertRaisesRegex(saved.InputError, "repeated_clip"):
            saved.validate_results([row | {"aacSHA256": "0" * 64} for row in self.rows])

    def test_real_empty_reading_is_still_measured(self):
        for row in self.rows[:3]:
            row.update(words="")
        self.rows[0].update(kept=0, skipped=1)
        refs = [saved.tokens("No, no more.")] * saved.CLIPS
        result = saved.report(refs, saved.validate_results(self.rows))
        for stage in result["stages"].values():
            self.assertEqual(stage["deletions"], 3)

    def test_bounded_reader_rejects_named_pipe(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "input"
            os.mkfifo(path)
            with self.assertRaisesRegex(saved.InputError, "regular_file"):
                saved.read_bounded(path, 100)

    def test_invalid_result_grid(self):
        for rows in (self.rows[:-1], self.rows[:-1] + self.rows[:1], {}):
            with self.subTest(size=len(rows)), self.assertRaises(saved.InputError):
                saved.validate_results(rows)
        for change in (
            {"failed": 1}, {"deferred": 1}, {"attempts": -1}, {"attempts": True},
            {"index": True}, {"stage": 1.0}, {"words": ["no"]}, {"words": "\ud800"},
            {"aacSHA256": "A" * 64}, {"aacSHA256": "a" * 64}, {"extra": 1},
        ):
            with self.subTest(change=change), self.assertRaises(saved.InputError):
                saved.validate_results([self.rows[0] | change, *self.rows[1:]])

    def test_duplicate_json_fields(self):
        with self.assertRaises(saved.InputError):
            saved.decode_json(b'[{"words":"first","words":"second"}]')

    def test_inventory_and_reference_pins(self):
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            reference, audio = b"No, no.", b"example audio bytes"
            (folder / "decoded-case.txt").write_bytes(reference)
            (folder / "decoded-case.flac").write_bytes(audio)
            def sha(data):
                return hashlib.sha256(data).hexdigest()

            row = ["txt/case.txt", "audio/case.flac", sha(reference), sha(audio), 100, 2, "0" * 64]
            content = json.dumps([row]).encode()
            inventory = folder / "holdout.json"
            inventory.write_bytes(content)
            with patch.object(saved, "CLIPS", 1), patch.object(saved, "INVENTORY_SHA256", sha(content)):
                self.assertEqual(saved.load_references(inventory), [["no", "no"]])
                inventory.write_bytes(content + b"\n")
                with self.assertRaisesRegex(saved.InputError, "inventory_digest"):
                    saved.load_references(inventory)
                inventory.write_bytes(content)
                (folder / "decoded-case.txt").write_bytes(b"No, go.")
                with self.assertRaisesRegex(saved.InputError, "reference_digest"):
                    saved.load_references(inventory)
                (folder / "decoded-case.txt").write_bytes(reference)
                (folder / "decoded-case.flac").write_bytes(b"other audio")
                with self.assertRaisesRegex(saved.InputError, "audio_digest"):
                    saved.load_references(inventory)


if __name__ == "__main__":
    unittest.main()
