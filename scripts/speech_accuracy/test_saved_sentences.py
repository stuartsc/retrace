"""Regression checks for the saved sentence score and input gates."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from speech_accuracy import saved_sentences as saved


EXIT_LINE = "RETRACE_XCTEST_EXIT status=0"
INVENTORY = Path(saved.__file__).with_name("saved_sentence_sources.json")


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

    def preview_rows(self):
        return [
            {"index": index, "samples": row[4], "text": "No more"}
            for index, row in enumerate(saved.load_inventory(INVENTORY))
        ]

    def preview_results(self, preview):
        rows = []
        for entry in preview:
            index = entry["index"]
            first, quality, context = self.rows[index * 3:index * 3 + 3]
            rows.extend([first | dict.fromkeys(saved.COUNTS, 0) | {"stage": 0, "words": entry["text"]},
                         first.copy(), quality.copy(), context.copy()])
        return rows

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

    def replay_log(self, results, preview_sha256=None):
        start = "2026-12-30 04:12:29.490"
        end = "2026-12-30 04:12:30.512"
        case = saved.PREVIEW_CASE if preview_sha256 is not None else saved.REPLAY_CASE
        stages = 96 if preview_sha256 is not None else 72
        suites = ("Selected tests", "RetracePackageTests.xctest", "RecordedSentenceReplayTests")
        summary = "\t Executed 1 test, with 0 failures (0 unexpected) in 1.022 (1.022) seconds"
        return [
            *(f"Test Suite '{suite}' started at {start}." for suite in suites),
            f"Test Case '{case}' started.",
            "Local diagnostic with private words.",
            f"Test Case '{case}' passed (1.022 seconds).",
            *(line for suite in reversed(suites) for line in (f"Test Suite '{suite}' passed at {end}.", summary)),
            *([f"PREVIEW_INPUT clips=24 sha256={preview_sha256}"] if preview_sha256 is not None else []),
            f"SAVED_REPLAY stages={stages} awaiting=0",
            f"CONVERSATION_PROJECTION stages={stages} sha256={hashlib.sha256(results).hexdigest()}",
        ]

    def complete_log(self, lines, newline="\n"):
        return newline.join([*lines, EXIT_LINE, ""]).encode()

    def test_accepts_single_direct_pass_with_in_run_or_buffered_receipts(self):
        raw = json.dumps(self.rows).encode()
        digest = hashlib.sha256(raw).hexdigest()
        lines = self.replay_log(raw)
        for ordering in (lines, lines[:4] + lines[-2:] + lines[4:-2]):
            for newline in ("\n", "\r\n"):
                with self.subTest(newline=newline):
                    self.assertEqual(saved.validate_replay_log(self.complete_log(ordering, newline), digest),
                                     {"xctest_passed": True, "stages": 72, "awaiting": 0})

    def test_rejects_unrelated_incomplete_or_ambiguous_xctest_runs(self):
        raw = json.dumps(self.rows).encode()
        digest = hashlib.sha256(raw).hexdigest()
        lines = self.replay_log(raw)
        failures = {
            "wrong_test": ([line.replace("testOrdinarySavedSentenceThroughAutomaticReview", "testOther")
                            for line in lines], "replay_xctest"),
            "wrong_module": ([line.replace("-[RetraceTests.", "-[AppTests.") for line in lines], "replay_xctest"),
            "missing_start": (lines[:3] + lines[4:], "replay_xctest"),
            "missing_pass": (lines[:5] + lines[6:], "replay_xctest"),
            "missing_summary": (lines[:-3] + lines[-2:], "replay_xctest"),
            "skipped_case": ([line.replace("passed (1.022 seconds)", "skipped (1.022 seconds)")
                              for line in lines], "replay_xctest"),
            "skip_summary": ([line.replace("0 failures", "1 test skipped and 0 failures") for line in lines],
                             "replay_xctest"),
            "failing_summary": ([line.replace("0 failures", "1 failure") for line in lines], "replay_xctest"),
            "duplicate_run": (lines + lines, "replay_xctest"),
            "two_runs_one_receipt": (lines[:-2] + lines, "replay_xctest"),
            "abort_after_pass": (lines + ["zsh: abort trap  xcrun xctest"], "replay_interrupted"),
            "signal_after_pass": (lines + ["error: Exited with unexpected signal code 6"], "replay_interrupted"),
            "swift_testing": (lines + ["◇ Test run started."], "replay_interrupted"),
            "pending_requests": (lines + ["PUBLIC_REQUESTS stage=2 count=1"], "replay_interrupted"),
        }
        for name, (changed, error) in failures.items():
            with self.subTest(name=name), self.assertRaisesRegex(saved.InputError, error):
                saved.validate_replay_log(self.complete_log(changed), digest)

    def test_rejects_stale_or_malformed_replay_receipts(self):
        raw = json.dumps(self.rows).encode()
        digest = hashlib.sha256(raw).hexdigest()
        lines = self.replay_log(raw)
        failures = {
            "missing_progress": (lines[:-2] + lines[-1:], "replay_completion"),
            "partial_replay": (lines[:-2] + [lines[-2].replace("awaiting=0", "awaiting=1"), lines[-1]],
                               "replay_completion"),
            "duplicate_progress": (lines + [lines[-2]], "replay_completion"),
            "missing_projection": (lines[:-1], "replay_projection"),
            "duplicate_projection": (lines + [lines[-1]], "replay_projection"),
            "wrong_stage_count": (lines[:-1] + [lines[-1].replace("stages=72", "stages=71")], "replay_projection"),
            "uppercase_digest": (lines[:-1] + [lines[-1].replace(digest, digest.upper())], "replay_projection"),
            "extra_projection_data": (lines[:-1] + [lines[-1] + " extra"], "replay_projection"),
            "premature_receipts": (lines[-2:] + lines[:-2], "replay_completion"),
            "stale_digest": (self.replay_log(raw + b" "), "replay_results_digest"),
        }
        for name, (changed, error) in failures.items():
            with self.subTest(name=name), self.assertRaisesRegex(saved.InputError, error):
                saved.validate_replay_log(self.complete_log(changed), digest)

    def test_rejects_missing_or_nonfinal_xctest_exit(self):
        raw = json.dumps(self.rows).encode()
        digest = hashlib.sha256(raw).hexdigest()
        lines = self.replay_log(raw)
        failures = {
            "absent": lines,
            "repeated": [*lines, EXIT_LINE, EXIT_LINE],
            "before_projection": [*lines[:-1], EXIT_LINE, lines[-1]],
            "before_final_summary": [*lines[:-3], EXIT_LINE, *lines[-3:]],
            "followed_by_output": [*lines, EXIT_LINE, "Private diagnostic"],
            "nonzero_exit": [*lines, "RETRACE_XCTEST_EXIT status=1"],
            "malformed": [*lines, EXIT_LINE + " "],
        }
        for name, changed in failures.items():
            with self.subTest(name=name), self.assertRaisesRegex(saved.InputError, "replay_exit"):
                saved.validate_replay_log("\n".join(changed).encode(), digest)

    def test_cli_requires_log_and_emits_only_content_free_receipt(self):
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            raw = json.dumps(self.rows).encode()
            results = folder / "results.json"
            results.write_bytes(raw)
            log = folder / "direct.log"
            log.write_bytes(self.complete_log(self.replay_log(raw)))
            args = ["score", "--inventory", str(folder / "holdout.json"), "--results", str(results)]
            output, errors = io.StringIO(), io.StringIO()
            references = [saved.tokens("No, no more.")] * saved.CLIPS
            with patch.object(saved, "load_references", return_value=references), redirect_stdout(output):
                with patch.object(saved.sys, "argv", args), redirect_stderr(errors), self.assertRaises(SystemExit) as cm:
                    saved.main()
                self.assertEqual(cm.exception.code, 2)
                self.assertIn("--log", errors.getvalue())
                with patch.object(saved.sys, "argv", args + ["--log", str(log)]):
                    saved.main()
                summary = json.loads(output.getvalue())
                self.assertEqual(summary["replay_receipt"], {"xctest_passed": True, "stages": 72, "awaiting": 0})
                self.assertNotIn("Local diagnostic", output.getvalue())
                self.assertNotIn("No, no more.", output.getvalue())
                self.assertNotIn(str(folder), output.getvalue())

    def test_cli_rejects_symlink_oversize_and_mismatched_log(self):
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            raw = json.dumps(self.rows).encode()
            results = folder / "results.json"
            results.write_bytes(raw)
            log = folder / "direct.log"
            log.write_bytes(self.complete_log(self.replay_log(raw)))
            link = folder / "link.log"
            link.symlink_to(log)
            stale = folder / "stale.log"
            stale.write_bytes(self.complete_log(self.replay_log(raw + b" ")))
            for path, limit, error in ((link, saved.REPLAY_LOG_LIMIT, "unreadable_input"),
                                       (log, 32, "input_size"),
                                       (stale, saved.REPLAY_LOG_LIMIT, "replay_results_digest")):
                output, errors = io.StringIO(), io.StringIO()
                args = ["score", "--inventory", "unused", "--results", str(results), "--log", str(path)]
                with self.subTest(error=error), patch.object(saved, "REPLAY_LOG_LIMIT", limit):
                    with patch.object(saved.sys, "argv", args), redirect_stdout(output), redirect_stderr(errors):
                        with self.assertRaises(SystemExit) as cm:
                            saved.main()
                    self.assertEqual(cm.exception.code, 2)
                    self.assertEqual(output.getvalue(), "")
                    self.assertEqual(errors.getvalue(), f"Saved-sentence report rejected ({error}).\n")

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

    def test_preview_input_binds_exact_bytes_clean_sample_counts_and_text(self):
        rows = self.preview_rows()
        rows[-1]["text"] = "Café " + "é" * 2045
        with TemporaryDirectory() as directory:
            path = Path(directory) / "preview.json"

            def write_preview(candidate):
                raw = json.dumps(candidate, ensure_ascii=True).encode()
                path.write_bytes(raw)
                return hashlib.sha256(raw).hexdigest()

            digest = write_preview(rows)
            self.assertEqual(saved.load_preview(path, digest, INVENTORY), [row["text"] for row in rows])
            for expected, error in ((digest.upper(), "preview_expected_digest"), ("0" * 64, "preview_input_digest")):
                with self.subTest(expected=expected), self.assertRaisesRegex(saved.InputError, error):
                    saved.load_preview(path, expected, INVENTORY)

            changes = (
                ({"index": False}, "preview_position"), ({"index": 1}, "preview_position"),
                ({"samples": rows[1]["samples"]}, "preview_samples"), ({"samples": 80_001}, "preview_samples"),
                ({"samples": float(rows[0]["samples"])}, "preview_samples"), ({"samples": True}, "preview_samples"),
                ({"unexpected": 1}, "preview_fields"),
                *(({"text": text}, "preview_text") for text in (
                    "", " ", " No", "No ", "No\nmore", "No\rmore", "No\u2028more", "No\0more", "\ud800", "é" * 2049,
                )),
            )
            for change, error in changes:
                expected = write_preview([rows[0] | change, *rows[1:]])
                with self.subTest(change=change), self.assertRaisesRegex(saved.InputError, error):
                    saved.load_preview(path, expected, INVENTORY)
            for changed, error in ((rows[1:], "preview_count"), ([rows[1], rows[0], *rows[2:]], "preview_position")):
                expected = write_preview(changed)
                with self.assertRaisesRegex(saved.InputError, error):
                    saved.load_preview(path, expected, INVENTORY)

    def test_preview_grid_requires_exact_controlled_words_and_same_aac(self):
        inputs = self.preview_rows()
        preview = [entry["text"] for entry in inputs]
        rows = self.preview_results(inputs)
        self.assertEqual(len(saved.validate_results(rows, preview=preview)), 96)
        with self.assertRaisesRegex(saved.InputError, "result_count"):
            saved.validate_results(rows)
        with self.assertRaisesRegex(saved.InputError, "result_count"):
            saved.validate_results(self.rows, preview=preview)
        failures = (
            ([rows[1], rows[0], *rows[2:]], "result_order"),
            ([rows[0], rows[0], *rows[2:]], "result_duplicate"),
            ([rows[0] | {"words": "NO MORE"}, *rows[1:]], "preview_projection"),
            ([rows[0] | {"modelCalls": 1}, *rows[1:]], "preview_counters"),
            ([rows[0] | {"aacSHA256": "f" * 64}, *rows[1:]], "result_audio_changed"),
            ([rows[0], rows[1] | {"kept": 0, "skipped": 1}, *rows[2:]], "preview_not_preserved"),
        )
        for changed, error in failures:
            with self.subTest(error=error), self.assertRaisesRegex(saved.InputError, error):
                saved.validate_results(changed, preview=preview)

    def test_preview_later_reviews_must_explain_word_changes(self):
        inputs = self.preview_rows()
        preview = [entry["text"] for entry in inputs]
        for stage in (2, 3):
            for outcome, calls, error in (("kept", 1, "kept_words_changed"),
                                          ("skipped", 0, "skipped_words_added"),
                                          ("refined", 0, "missing_refinement_call")):
                rows = self.preview_results(inputs)
                for row in rows[stage:4]:
                    row["words"] = "Changed in review"
                rows[stage].update(attempts=1, modelCalls=calls, **{outcome: 1})
                with self.subTest(stage=stage, outcome=outcome), self.assertRaisesRegex(saved.InputError, error):
                    saved.validate_results(rows, preview=preview)
            rows = self.preview_results(inputs)
            for row in rows[stage:4]:
                row["words"] = ""
            rows[stage].update(attempts=1, skipped=1)
            self.assertEqual(saved.validate_results(rows, preview=preview)[0, stage]["words"], "")

    def test_preview_report_distinguishes_words_changed_from_model_calls(self):
        inputs = self.preview_rows()
        rows = self.preview_results(inputs)
        # One full reading has the same normalised text as the preview.
        for offset in (1, 5):
            for row in rows[offset:offset + 3]:
                row["words"] = "No more" if offset == 1 else "NO, MORE."
        rows[1].update(kept=0, skipped=1)
        rows[6].update(words="Go home", attempts=1, refined=1, modelCalls=1)
        rows[7].update(words="Go home")
        refs = [saved.tokens("No, no more.")] * saved.CLIPS
        result = saved.report(refs, saved.validate_results(rows, preview=[entry["text"] for entry in inputs]))
        stages, pairs = result["stages"], result["comparisons"]
        self.assertEqual(stages[0]["source"], "controlled previously measured preview")
        self.assertEqual(stages[0]["clips_with_inference"], 0)
        self.assertEqual(stages[0]["counters"], dict.fromkeys(saved.COUNTS, 0))
        self.assertNotIn("not_selected", stages[0])
        self.assertEqual(stages[1]["clips_with_inference"], 24)
        self.assertEqual(stages[1]["counters"]["kept"], 23)
        self.assertEqual(pairs["0_to_1"]["clips_with_word_changes"], 22)
        self.assertEqual(pairs["0_to_2"]["clips_with_word_changes"], 23)
        self.assertEqual(pairs["0_to_3"]["clips_with_word_changes"], 23)
        self.assertEqual(pairs["1_to_2"]["clips_with_word_changes"], 1)
        self.assertEqual(pairs["2_to_3"]["clips_with_word_changes"], 0)
        self.assertNotIn("No more", json.dumps(result))

    def test_preview_log_requires_exact_test_and_one_ordered_input_receipt(self):
        raw = json.dumps(self.preview_results(self.preview_rows())).encode()
        results_sha = hashlib.sha256(raw).hexdigest()
        preview_sha = "a" * 64
        lines = self.replay_log(raw, preview_sha)
        receipt = saved.validate_replay_log(self.complete_log(lines), results_sha, preview_sha256=preview_sha)
        self.assertEqual(receipt, {"xctest_passed": True, "stages": 96, "awaiting": 0,
                                   "preview_input_sha256": preview_sha})
        failures = (
            (self.replay_log(raw), "replay_xctest"),
            (lines[:-3] + lines[-2:], "replay_preview_order"),
            (lines + [lines[-3]], "replay_preview_order"),
            (lines[:-3] + [lines[-2], lines[-3], lines[-1]], "replay_preview_order"),
            (lines[:-3] + [lines[-3], lines[-1], lines[-2]], "replay_preview_order"),
            (lines[:-3] + [lines[-3].replace("clips=24", "clips=23"), *lines[-2:]], "replay_preview_digest"),
            (lines[:-3] + [lines[-3].replace(preview_sha, "b" * 64), *lines[-2:]], "replay_preview_digest"),
            (lines[:-2] + [lines[-2].replace("stages=96", "stages=72"), lines[-1]], "replay_completion"),
        )
        for changed, error in failures:
            with self.subTest(error=error), self.assertRaisesRegex(saved.InputError, error):
                saved.validate_replay_log(self.complete_log(changed), results_sha, preview_sha256=preview_sha)
        with self.assertRaisesRegex(saved.InputError, "unexpected_preview"):
            saved.validate_replay_log(self.complete_log([*self.replay_log(raw), lines[-3]]), results_sha)

    def test_preview_cli_requires_both_options_and_emits_no_transcripts(self):
        with TemporaryDirectory() as directory:
            folder = Path(directory)
            inputs = self.preview_rows()
            preview = folder / "preview.json"
            preview_bytes = json.dumps(inputs).encode()
            preview.write_bytes(preview_bytes)
            digest = hashlib.sha256(preview_bytes).hexdigest()
            results = folder / "results.json"
            result_bytes = json.dumps(self.preview_results(inputs)).encode()
            results.write_bytes(result_bytes)
            log = folder / "direct.log"
            log.write_bytes(self.complete_log(self.replay_log(result_bytes, digest)))
            args = ["score", "--inventory", str(INVENTORY), "--results", str(results), "--log", str(log)]
            kwargs = ["--preview-input", str(preview), "--preview-sha256", digest]
            for fragment in (kwargs[:2], kwargs[2:]):
                output, errors = io.StringIO(), io.StringIO()
                with patch.object(saved.sys, "argv", args + fragment), redirect_stdout(output), redirect_stderr(errors):
                    with self.assertRaises(SystemExit) as cm:
                        saved.main()
                self.assertEqual(cm.exception.code, 2)
                self.assertEqual(output.getvalue(), "")
                self.assertEqual(errors.getvalue(), "Saved-sentence report rejected (preview_options).\n")

            output = io.StringIO()
            references = [saved.tokens("No, no more.")] * saved.CLIPS
            with patch.object(saved.sys, "argv", args + kwargs), redirect_stdout(output):
                with patch.object(saved, "load_references", return_value=references):
                    saved.main()
            self.assertEqual(json.loads(output.getvalue())["replay_receipt"]["preview_input_sha256"], digest)
            self.assertNotIn("No more", output.getvalue())
            self.assertNotIn("Local diagnostic", output.getvalue())
            self.assertNotIn(str(folder), output.getvalue())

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
