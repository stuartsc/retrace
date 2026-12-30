"""Regression checks for raw-reading attribution and replay evidence."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from speech_accuracy import reading_choices as choices
from speech_accuracy import saved_sentences as saved


INVENTORY = Path(saved.__file__).with_name("saved_sentence_sources.json")
SMALL = "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
TURBO = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"


class ReadingChoicesTests(unittest.TestCase):
    def setUp(self):
        self.preview = [
            {"index": index, "samples": row[4], "text": "private can stay"}
            for index, row in enumerate(saved.load_inventory(INVENTORY))
        ]
        self.rows = {
            (index, stage): dict.fromkeys(saved.COUNTS, 0) | {
                "index": index, "stage": stage, "words": entry["text"],
                "attempts": int(stage == 1), "kept": int(stage == 1), "modelCalls": int(stage == 1),
                "aacSHA256": format(index + 1, "064x"),
            }
            for index, entry in enumerate(self.preview) for stage in range(4)
        }
        self.answers = {
            (index, 1): self.answer(index, 1, "private can stay")
            for index in range(saved.CLIPS)
        }
        self.references = [saved.tokens("private can't stay")] * saved.CLIPS

    @staticmethod
    def answer(index, stage, text, coverage="complete"):
        parts = text.split()
        timed = parts if coverage == "complete" else parts[:1] if coverage == "partial" else []
        return {
            "request": {"index": index, "stage": stage, "number": 0, "input": "a" * 64, "wordLevel": True},
            "modelSHA256": SMALL if stage == 1 else TURBO,
            "text": text, "duration": 15, "language": "en", "coverage": coverage,
            "words": [{"text": word, "start": (40 + 30 * i) / 100, "end": (65 + 30 * i) / 100,
                       "confidence": 0.9} for i, word in enumerate(timed)],
        }

    def add_review(self, index, raw, projected, *, outcome="refined", coverage="complete"):
        self.rows[index, 2].update(words=projected, attempts=1, modelCalls=1, **{outcome: 1})
        self.rows[index, 3].update(words=projected)
        self.answers[index, 2] = self.answer(index, 2, raw, coverage)

    def write_answers(self, directory):
        digest = hashlib.sha256()
        for (index, stage), answer in sorted(self.answers.items()):
            raw = json.dumps(answer).encode()
            (directory / f"{index}-{stage}-0.answer").write_bytes(raw)
            digest.update(hashlib.sha256(raw).digest())
        return digest.hexdigest()

    def write_run(self, directory):
        preview = json.dumps(self.preview).encode()
        (directory / "previews.json").write_bytes(preview)
        results = json.dumps(list(self.rows.values())).encode()
        (directory / "results.json").write_bytes(results)
        stamp = "2026-12-30 04:12:29.490"
        suites = ("Selected tests", "RetracePackageTests.xctest", "RecordedSentenceReplayTests")
        preview_sha256 = hashlib.sha256(preview).hexdigest()
        answer_sha256 = self.write_answers(directory)
        log = "\n".join([
            *(f"Test Suite '{suite}' started at {stamp}." for suite in suites),
            f"Test Case '{saved.PREVIEW_CASE}' started.",
            f"Test Case '{saved.PREVIEW_CASE}' passed (1 seconds).",
            *(line for suite in reversed(suites) for line in (
                f"Test Suite '{suite}' passed at {stamp}.",
                "Executed 1 test, with 0 failures (0 unexpected) in 1 (1) seconds",
            )),
            f"PREVIEW_INPUT clips=24 sha256={preview_sha256}",
            "SAVED_REPLAY stages=96 awaiting=0",
            f"PUBLIC_ANSWERS count={len(self.answers)} sha256={answer_sha256}",
            f"CONVERSATION_PROJECTION stages=96 sha256={hashlib.sha256(results).hexdigest()}",
            "RETRACE_XCTEST_EXIT status=0",
            "",
        ])
        (directory / "direct.log").write_text(log)
        return [
            "reading_choices.py", "--inventory", str(INVENTORY), "--results", str(directory / "results.json"),
            "--preview-input", str(directory / "previews.json"), "--preview-sha256", preview_sha256,
            "--log", str(directory / "direct.log"), "--answers-dir", str(directory),
        ]

    def invoke(self, arguments, error=None):
        out, err = io.StringIO(), io.StringIO()
        with patch("sys.argv", arguments), patch.object(choices.saved, "load_references", return_value=self.references), \
                redirect_stderr(err), redirect_stdout(out):
            if error is None:
                choices.main()
                self.assertEqual(err.getvalue(), "")
                self.assertNotIn("private", out.getvalue())
                return json.loads(out.getvalue())
            with self.assertRaises(SystemExit) as failure:
                choices.main()
            self.assertEqual(failure.exception.code, 2)
            self.assertEqual(out.getvalue(), "")
            self.assertEqual(err.getvalue(), f"Reading-choice report rejected ({error}).\n")

    def test_distinguishes_raw_quality_from_visible_outcome(self):
        self.add_review(0, "private can't stay", "private can stay", outcome="kept")
        self.add_review(1, "private can", "private can stay", outcome="kept", coverage="partial")
        self.add_review(2, "private can't stay", "private can't")
        self.add_review(3, "private can't stay", "private can't stay")
        self.add_review(4, "private can stay", "private must leave")
        self.add_review(5, "...", "private can stay", outcome="kept", coverage="unavailable")
        self.add_review(6, "private can stay", "private must stay")
        self.rows[7, 2].update(attempts=1, kept=1)
        self.rows[2, 3].update(words="private can't stay", attempts=1, refined=1, modelCalls=1)
        self.answers[2, 3] = self.answer(2, 3, "private can't stay")
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            arguments = self.write_run(directory)
            # Old answers for a slot that made no model call are never consumed.
            (directory / "8-2-0.answer").write_text("unrelated evidence")
            report = self.invoke(arguments)

        quality = report["stages"]["2"]
        self.assertEqual((quality["attempted"], quality["not_attempted"], quality["model_calls"],
                          quality["attempted_without_model_call"], quality["abstentions"]), (8, 16, 7, 1, 1))
        self.assertEqual(quality["declared_timing_coverage"], {"complete": 5, "partial": 1, "unavailable": 1})
        called = quality["called_clips"]
        self.assertEqual((called["clips"], called["reference_words"]), (7, 21))
        raw = called["raw_vs_previous_visible"]
        self.assertEqual((raw["better"], raw["equal"], raw["worse"]), (3, 2, 2))
        self.assertEqual((raw["edit_errors"], raw["deletions"]), (7, 4))
        called_visible = called["visible_vs_previous_visible"]
        self.assertEqual((called_visible["better"], called_visible["equal"], called_visible["worse"]), (1, 5, 1))
        conditional = quality["non_abstaining_raw_vs_previous_visible"]
        self.assertEqual((conditional["clips"], conditional["reference_words"], conditional["edit_errors"]), (6, 18, 4))
        visible = quality["visible_vs_previous_visible"]
        self.assertEqual((visible["better"], visible["equal"], visible["worse"]), (1, 22, 1))
        self.assertEqual((visible["correct_words_lost"], visible["correct_words_recovered"]), (2, 2))
        self.assertEqual(visible["changed_at_same_score"], 2)
        self.assertEqual(quality["decisions"]["improvements_held_back"], 2)
        self.assertEqual(quality["decisions"]["regressions_prevented"], 1)
        self.assertEqual(quality["decisions"]["regressions_introduced"], 1)
        agreement = report["first_second_full_reading_agreement"]
        self.assertEqual((agreement["comparable_clips"], agreement["agree"], agreement["differ"],
                          agreement["agree_with_errors"]), (6, 2, 4, 2))
        targeted = report["stages"]["3"]
        self.assertEqual((targeted["attempted"], targeted["not_attempted"], targeted["model_calls"]), (1, 23, 1))
        self.assertEqual(targeted["visible_vs_previous_visible"]["correct_words_recovered"], 1)

    def test_rejects_changed_file_missing_receipt_and_duplicate_receipt(self):
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            arguments = self.write_run(directory)
            answer = directory / "0-1-0.answer"
            answer.write_bytes(answer.read_bytes() + b" ")
            self.invoke(arguments, "answers_digest")
            self.write_answers(directory)
            log = directory / "direct.log"
            raw = log.read_text()
            receipt = next(line for line in raw.splitlines() if line.startswith("PUBLIC_ANSWERS"))
            for replacement in ("", receipt + "\n" + receipt + "\n", receipt.replace("count=24", "count=23") + "\n"):
                log.write_text(raw.replace(receipt + "\n", replacement))
                self.invoke(arguments, "answer_receipt")
            log.write_text(raw.replace(receipt + "\n", "").replace("SAVED_REPLAY", receipt + "\nSAVED_REPLAY"))
            self.invoke(arguments, "answer_receipt")

    def test_rejects_pinned_malformed_answer_without_echoing_content(self):
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            self.answers[0, 1]["words"][0]["start"] = True
            self.invoke(self.write_run(directory), "answer_word")
            self.answers[0, 1]["words"][0]["start"] = 0.4
            self.answers[0, 1]["words"] = []
            self.invoke(self.write_run(directory), "answer_coverage")

    def test_rejects_wrong_answer_identity_and_multiple_calls(self):
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            self.answers[0, 1]["request"]["number"] = 1
            self.invoke(self.write_run(directory), "answer_identity")
            self.answers[0, 1]["request"]["number"] = 0
            self.rows[0, 1]["modelCalls"] = 2
            self.invoke(self.write_run(directory), "multiple_model_calls")


if __name__ == "__main__":
    unittest.main()
