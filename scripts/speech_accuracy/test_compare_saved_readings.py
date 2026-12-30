"""Check paired replay receipts, independent regressions and private output."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from speech_accuracy import compare_saved_readings as paired
from speech_accuracy import reading_choices as choices
from speech_accuracy import saved_sentences as saved


REFERENCE = "first never stop again"
PREVIEW = "first never pause late"
LATE_CLIP = saved.CLIPS - 1


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


class PairedReadingTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory(prefix="private-pair-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.inventory = self.directory / "inventory.json"
        self.preview = self.directory / "preview.json"
        self.answers = self.directory / "answers"
        self.runs = {name: self.directory / name for name in ("baseline", "candidate")}
        for directory in (self.answers, *self.runs.values()):
            directory.mkdir()
        inventory, preview = [], []
        for index in range(saved.CLIPS):
            name, audio_name = f"{index}.txt", f"{index}.wav"
            text, audio = REFERENCE.encode(), f"synthetic audio {index}".encode()
            (self.directory / f"decoded-{name}").write_bytes(text)
            (self.directory / f"decoded-{audio_name}").write_bytes(audio)
            inventory.append([name, audio_name, digest(text), digest(audio), 16_000, 4, None])
            preview.append({"index": index, "samples": 16_000, "text": PREVIEW})
            self.write_answer(index, 1)
            self.write_answer(index, 2)
        self.inventory.write_text(json.dumps(inventory))
        self.preview.write_text(json.dumps(preview))
        self.preview_hash = digest(self.preview.read_bytes())
        rows = {
            (index, stage): dict.fromkeys(saved.COUNTS, 0) | {
                "index": index, "stage": stage, "words": PREVIEW, "aacSHA256": f"{index + 1:064x}",
                "attempts": int(stage in (1, 2)), "kept": int(stage in (1, 2)),
                "modelCalls": int(stage in (1, 2)),
            }
            for index in range(saved.CLIPS) for stage in range(4)
        }
        self.rows = {name: {key: row.copy() for key, row in rows.items()} for name in self.runs}
        self.write_answer(LATE_CLIP, 3)
        for rows in self.rows.values():
            rows[LATE_CLIP, 3].update(attempts=1, kept=1, modelCalls=1)
        self.args = [
            "compare_saved_readings.py", "--inventory", str(self.inventory), "--preview-input", str(self.preview),
            "--preview-sha256", self.preview_hash, "--answers-dir", str(self.answers),
            "--baseline", str(self.runs["baseline"]), "--candidate", str(self.runs["candidate"]),
        ]

    def write_answer(self, index, stage):
        answer = {
            "request": {"index": index, "stage": stage, "number": 0, "input": "b" * 64, "wordLevel": False},
            "modelSHA256": choices.SMALL_SHA256 if stage == 1 else choices.TURBO_SHA256,
            "text": "synthetic answer to be kept private", "coverage": "unavailable", "words": [],
        }
        (self.answers / f"{index}-{stage}-0.answer").write_text(json.dumps(answer))

    def update_stage(self, name, index, stage, words):
        rows = self.rows[name]
        if stage != 1:
            rows[index, stage].update(kept=0, refined=1, attempts=1, modelCalls=1)
        for following in range(stage, 4):
            rows[index, following]["words"] = words

    def write_runs(self):
        for name, rows in self.rows.items():
            directory = self.runs[name]
            raw = json.dumps(list(rows.values())).encode()
            (directory / "results.json").write_bytes(raw)
            positions = [key for key, row in rows.items() if row["modelCalls"]]
            answers_digest = hashlib.sha256()
            for index, stage in positions:
                answer = (self.answers / f"{index}-{stage}-0.answer").read_bytes()
                answers_digest.update(hashlib.sha256(answer).digest())
            stamp = "2026-12-30 04:12:29.490"
            suites = ("Selected tests", "RetracePackageTests.xctest", saved.REPLAY_CLASS)
            log = "\n".join([
                *(f"Test Suite '{suite}' started at {stamp}." for suite in suites),
                f"Test Case '{saved.PREVIEW_CASE}' started.",
                "Private diagnostics for first never stop again.",
                f"Test Case '{saved.PREVIEW_CASE}' passed (1 seconds).",
                *(line for suite in reversed(suites) for line in (
                    f"Test Suite '{suite}' passed at {stamp}.",
                    "Executed 1 test, with 0 failures (0 unexpected) in 1 (1) seconds",
                )),
                f"PREVIEW_INPUT clips={saved.CLIPS} sha256={self.preview_hash}",
                f"SAVED_REPLAY stages={4 * saved.CLIPS} awaiting=0",
                f"PUBLIC_ANSWERS count={len(positions)} sha256={answers_digest.hexdigest()}",
                f"CONVERSATION_PROJECTION stages={4 * saved.CLIPS} sha256={digest(raw)}",
                "RETRACE_XCTEST_EXIT status=0",
                "",
            ])
            (directory / "direct.log").write_text(log)

    def invoke(self, code, error=None, arguments=None):
        out, err = io.StringIO(), io.StringIO()
        with patch("sys.argv", self.args if arguments is None else arguments), \
                patch.object(saved, "INVENTORY_SHA256", digest(self.inventory.read_bytes())), \
                redirect_stdout(out), redirect_stderr(err):
            if code == 2:
                with self.assertRaises(SystemExit) as rejection:
                    paired.main()
                self.assertEqual(rejection.exception.code, 2)
            else:
                self.assertEqual(paired.main(), code)
        for private in (REFERENCE, PREVIEW, "private-pair-", "kept private"):
            self.assertNotIn(private, out.getvalue() + err.getvalue())
        if code == 2:
            self.assertEqual(out.getvalue(), "")
            if error is not None:
                self.assertEqual(err.getvalue(), f"Paired saved-reading check rejected ({error}).\n")
            return None
        self.assertEqual(err.getvalue(), "")
        return json.loads(out.getvalue())

    def test_equal_is_clean_without_claiming_improvement(self):
        self.write_runs()
        report = self.invoke(0)
        self.assertEqual(report["status"], "no_improvement")
        self.assertEqual(report["reference_words"], 96)
        self.assertEqual(report["stages"]["2"]["candidate"]["model_calls"], 24)
        self.assertEqual(report["stages"]["2"]["paired"]["unchanged"], 24)
        self.assertEqual(report["stages"]["3"]["candidate"]["model_calls"], 1)
        self.assertEqual(report["baseline"], report["candidate"])

    def test_early_correction_can_eliminate_a_later_call(self):
        self.write_answer(0, 3)
        self.update_stage("baseline", 0, 3, REFERENCE)
        self.update_stage("candidate", 0, 2, REFERENCE)
        self.write_runs()
        report = self.invoke(0)
        self.assertEqual(report["status"], "improved")
        self.assertEqual(report["stage_three_omissions_after_early_improvement"], [0])
        self.assertEqual(report["stage_three_omission_count"], 1)
        late = report["stages"]["3"]
        self.assertEqual((late["baseline"]["model_calls"], late["candidate"]["model_calls"]), (2, 1))
        self.assertEqual(report["stages"]["2"]["paired"]["improved"], 1)
        self.assertEqual(report["stages"]["2"]["clips"][0]["candidate"]["wer_percent"], 0)
        self.assertNotEqual(report["baseline"]["answers"]["sha256"], report["candidate"]["answers"]["sha256"])

    def test_rejects_missing_late_coverage_without_an_earlier_gain(self):
        self.write_answer(0, 3)
        self.update_stage("baseline", 0, 3, REFERENCE)
        self.write_runs()
        self.invoke(2, "stage_three_incomplete_coverage")

    def test_better_aggregate_cannot_mask_worse_clip(self):
        self.update_stage("candidate", 0, 2, REFERENCE)
        self.update_stage("candidate", 1, 2, "first never")
        self.update_stage("candidate", 2, 2, "first never")
        self.update_stage("candidate", 3, 2, "first never pause late now")
        self.write_runs()
        report = self.invoke(1)
        self.assertEqual(report["status"], "regression")
        stage = report["stages"]["2"]
        self.assertLess(stage["candidate"]["wer_percent"], stage["baseline"]["wer_percent"])
        self.assertEqual(stage["paired"]["worse"], 1)
        self.assertEqual(stage["clips"][3]["paired"]["worse"], 1)

    def test_better_clip_can_still_lose_first_word_or_negation(self):
        for output, metric in (("well first never stop again", "new_first_word_mismatches"),
                               ("first ever stop again", "correct_negations_lost")):
            with self.subTest(output=output):
                self.update_stage("candidate", 0, 1, output)
                self.write_runs()
                report = self.invoke(1)
                first = report["stages"]["1"]["clips"][0]
                self.assertEqual(first["paired"]["improved"], 1)
                self.assertEqual(first["paired"][metric], 1)
                self.assertEqual(first["candidate_progression"][metric], 1)

    def test_correct_word_swap_at_same_error_count_is_a_regression(self):
        self.update_stage("baseline", 0, 2, "first never stop late")
        self.update_stage("candidate", 0, 2, "first never pause again")
        self.write_runs()
        stage = self.invoke(1)["stages"]["2"]["clips"][0]
        self.assertEqual(stage["paired"]["unchanged"], 1)
        self.assertEqual(stage["paired"]["correct_words_lost"], 1)
        self.assertEqual(stage["candidate_progression"]["correct_words_lost"], 0)

    def test_identical_but_worsening_stage_fails_progression(self):
        for name in self.rows:
            self.update_stage(name, 0, 2, "first never pause late now")
        self.write_runs()
        report = self.invoke(1)
        stage = report["stages"]["2"]
        self.assertEqual(stage["paired"]["worse"], 0)
        self.assertEqual(stage["candidate_progression"]["worse"], 1)

    def test_rejects_compromised_pair_inputs(self):
        self.write_runs()
        results = self.runs["candidate"] / "results.json"
        log = self.runs["baseline"] / "direct.log"
        answer = self.answers / "0-2-0.answer"
        for path, expected in ((results, "replay_results_digest"), (log, "replay_exit"),
                               (answer, "answers_digest"), (self.preview, "preview_input_digest")):
            with self.subTest(category=expected):
                original = path.read_bytes()
                path.write_bytes(original + b" ")
                self.invoke(2, expected)
                path.write_bytes(original)

        for stage in range(4):
            self.rows["candidate"][0, stage]["aacSHA256"] = "a" * 64
        self.write_runs()
        self.invoke(2, "paired_audio_digest")

    def test_rejects_changed_early_opportunity_or_actual_call(self):
        row = self.rows["candidate"][0, 2]
        row.update(attempts=0, kept=0, modelCalls=0)
        self.write_runs()
        self.invoke(2, "paired_early_opportunities")
        row.update(attempts=1, kept=1)
        self.write_runs()
        self.invoke(2, "paired_early_opportunities")

    def test_rejects_matched_early_coverage_loss(self):
        for attempts in (0, 1):
            with self.subTest(attempts=attempts):
                for rows in self.rows.values():
                    rows[0, 2].update(attempts=attempts, kept=attempts, modelCalls=0)
                self.write_runs()
                self.invoke(2, "early_stage_incomplete_coverage")

    def test_rejects_missing_baseline_third_call(self):
        for rows in self.rows.values():
            rows[LATE_CLIP, 3].update(modelCalls=0)
        self.write_runs()
        self.invoke(2, "baseline_stage_three_incomplete_coverage")

    def test_rejects_added_third_stage_attempt_or_call(self):
        self.write_answer(0, 3)
        for calls in (0, 1):
            with self.subTest(calls=calls):
                self.rows["candidate"][0, 3].update(attempts=1, kept=1, modelCalls=calls)
                self.write_runs()
                self.invoke(2, "stage_three_added_opportunity")
        self.rows["candidate"][0, 3].update(modelCalls=1)
        self.rows["baseline"][0, 3].update(attempts=1, kept=1)
        self.write_runs()
        self.invoke(2, "stage_three_added_opportunity")

    def test_rejects_malformed_late_answer_even_with_valid_receipts(self):
        answer = self.answers / f"{LATE_CLIP}-3-0.answer"
        body = json.loads(answer.read_bytes())
        body["request"]["stage"] = 2
        answer.write_text(json.dumps(body))
        self.write_runs()
        self.invoke(2, "answer_identity")

    def test_invalid_command_does_not_echo_unrecognised_path(self):
        self.invoke(2, arguments=[*self.args, str(self.directory / "private string")])


if __name__ == "__main__":
    unittest.main()
