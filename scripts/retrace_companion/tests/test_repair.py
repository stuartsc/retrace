from copy import deepcopy
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import test_companion
from audio_worker.contract import Job, JobError, load_result, quality_evidence_sha256
from audio_worker.readiness import HERE
from audio_worker.speakers import align_words
from retrace_companion.contract import CompanionError, MAX_RESULT, decode, encode
from retrace_companion.contract import validate_result as validate_companion_result
from retrace_companion.queue import CompanionQueue, publish_file
from retrace_companion.repair import (
    accept_repair,
    missing_tail,
    needs_repair,
    restore_tail,
    review_reasons,
)
from retrace_companion.worker import Processor, audio_request


class RepairTests(unittest.TestCase):
    def test_third_pass_only_for_uncertainty(self):
        self.assertFalse(
            needs_repair({"text": "Clear speech", "unplacedWords": 0}, -0.3)
        )
        self.assertTrue(
            needs_repair({"text": "Faint speech", "unplacedWords": 0}, -1.2)
        )
        self.assertTrue(needs_repair({"text": "Words", "unplacedWords": 2}))

    def test_failed_or_critical_change_cannot_replace_good_text(self):
        old = {"text": "Do not pay 125 dollars", "unplacedWords": 1}
        for text in ["", "Pay 125 dollars", "Do not pay 150 dollars"]:
            self.assertFalse(
                accept_repair(old, {"text": text, "unplacedWords": 0}, -2, -0.1)
            )
        self.assertTrue(
            accept_repair(
                old,
                {"text": "Please do not pay 125 dollars", "unplacedWords": 0},
                -2,
                -0.1,
            )
        )

    def test_higher_average_confidence_cannot_erase_a_recovered_reply(self):
        prefix = "Please update the files before the afternoon distribution and send us confirmation"
        settled = {"text": prefix + ". That sounds fine.", "unplacedWords": 0}
        for shortened in (prefix, prefix + ". ... ... ...", prefix + ". That sounds."):
            self.assertFalse(accept_repair(settled, {"text": shortened}, -1.4, -0.1))

    def test_earlier_insertions_do_not_compensate_for_losing_a_reply(self):
        before = "Please update the files before afternoon distribution. That sounds fine."
        after = "Please update the archived project files before final afternoon distribution."
        self.assertFalse(accept_repair({"text": before}, {"text": after}, -1.4, -0.2))
        # Even identical words earlier in the recording cannot replace a later turn.
        a = {"text": "Good morning. Good morning.", "words": [
            {"text": w, "start": float(i), "end": i + .5}
            for i, w in zip((0, 1, 7, 8), ("Good", "morning.", "Good", "morning."))]}
        b = {"text": "Good morning. Lovely morning.", "words": [
            {"text": w, "start": float(i), "end": i + .5}
            for i, w in enumerate(("Good", "morning.", "Lovely", "morning."))]}
        self.assertFalse(accept_repair(a, b, -1.4, -0.2))

    def test_targeted_disagreement_and_overlap_preserve_critical_words(self):
        quality = {
            "text": "Please approve the payment",
            "unplacedWords": 0,
            "turns": [],
        }
        self.assertTrue(
            needs_repair(quality, -0.4, preview="Please disapprove the payment")
        )
        self.assertFalse(
            needs_repair(quality, -0.4, preview="Please approve the payment")
        )
        self.assertFalse(
            accept_repair(
                quality, dict(quality, text="Please prove the payment"), -1.4, -0.2
            )
        )
        self.assertTrue(needs_repair(quality, -0.4, faint=True))
        quality["turns"] = [
            {"start": 0, "end": 1.4, "cluster": "A"},
            {"start": 1.1, "end": 2, "cluster": "B"},
        ]
        self.assertTrue(needs_repair(quality, -0.4))
        self.assertFalse(
            accept_repair(
                {"text": "", "turns": []},
                {"text": "Thank you", "words": []},
                None,
                -0.3,
            )
        )


    def test_accepted_retry_rechecks_the_words_that_leave_the_worker(self):
        # A higher mean score can still conceal one weak word.
        job = SimpleNamespace(identifier="a" * 64, sample_count=32000, source="microphone")
        processor = Processor(Path("."), None)
        original = {"text": "blue", "language": "en", "segments": [{"words": [
            {"text": "blue", "start": 0.1, "end": 0.4, "asrProbability": 0.95}
        ]}], "unplacedWords": 0, "reviewReasons": ["faint", "disagreement"],
            "qualityEvidence": {"averageLogprob": -0.8, "continuity": {},
                                "turns": [{"start": 0, "end": 2, "cluster": "A"}]},
            "processingSeconds": 0.1, "totalSeconds": 0.2, "processPeakResidentBytes": 1}
        for confidence, expected in [(None, True), (0.15, True), (0.99, False)]:
            with self.subTest(confidence=confidence):
                def retry(_wav, _duration, baseline):
                    baseline["text"] = "blue bird"
                    word = {"text": "bird", "start": 0.5, "end": 1.0}
                    if confidence is not None:
                        word["asrProbability"] = confidence
                    baseline["words"].append(word)
                    return baseline, -0.2

                processor.audio = SimpleNamespace(repair=retry)
                repaired = processor.repair(job, None, original)
                self.assertEqual(repaired["repairDisposition"], "accepted")
                self.assertIn("faint", repaired["reviewReasons"])
                self.assertIn("disagreement", repaired["reviewReasons"])
                self.assertEqual("lowConfidence" in repaired["reviewReasons"], expected)
                self.assertEqual(original["reviewReasons"], ["faint", "disagreement"])
                self.assertEqual(repaired["repairQualityEvidenceSHA256"], quality_evidence_sha256(original))

    def test_resolved_blank_has_new_word_evidence_and_keeps_voice_uncertainty(self):
        processor = Processor(Path("."), None)
        job = SimpleNamespace(source="microphone", sample_count=32000, identifier="a" * 64)
        first = {"text": "", "language": "en", "segments": [], "unplacedWords": 0,
                 "reviewReasons": ["blank", "uncertainName", "faint", "lowConfidence"],
                 "qualityEvidence": {"averageLogprob": None, "continuity": {},
                                     "turns": [{"start": 0.0, "end": 2.0, "cluster": "A"}]},
                 "processingSeconds": 0.2, "totalSeconds": 0.3, "processPeakResidentBytes": 1}

        def retry(_wav, _duration, candidate):
            candidate.update(text="Hello", words=[
                {"text": "Hello", "start": 0.1, "end": 1.1, "asrProbability": .98}
            ])
            return candidate, -0.12

        processor.audio = SimpleNamespace(repair=retry)
        result = processor.repair(job, None, first)
        self.assertEqual(result["repairDisposition"], "accepted")
        self.assertCountEqual(result["reviewReasons"], ["uncertainName", "faint"])
        self.assertIn("blank", first["reviewReasons"])

    def test_specific_reasons_and_unchanged_retry(self):
        ordinary = {"text": "Send it to Stuart.", "words": [{"asrProbability": .22}], "turns": []}
        self.assertEqual(review_reasons(ordinary, -.4, preview="Send it to Stewart"), ["disagreement", "lowConfidence"])
        self.assertNotIn("disagreement", review_reasons(ordinary, preview="send it to stuart"))
        self.assertFalse(accept_repair(ordinary, dict(ordinary), -2, -.1))

    def test_acoustic_retry_preserves_typographic_negations_spoken_values_and_currency(self):
        for old, changed in (("We can’t approve the payment", "We can approve the payment"),
                             ("transfer fifteen thousand dollars", "transfer fifty thousand dollars"),
                             ("send one hundred euros", "send one hundred dollars"),
                             ("They won’t confirm", "They will confirm")):
            self.assertFalse(accept_repair({"text": old, "unplacedWords": 1}, {"text": changed, "unplacedWords": 0}, -.6, -.1))
        self.assertFalse(accept_repair({"text":"release the parcel", "unplacedWords": 1},
                                       {"text":"release the marble", "unplacedWords": 0}, -.2, -2))


class TailRepairTests(unittest.TestCase):
    duration = 10.0

    def setUp(self):
        self.original = self.reading(
            ("Good", 1.15, 1.47, 0.98),
            ("morning,", 1.48, 2.16, 0.98),
            ("everyone.", 2.75, 3.74, 0.99),
        )
        self.original["turns"] = [
            {"cluster": "A", "start": 1.14, "end": 3.95},
            {"cluster": "B", "start": 6.11, "end": 9.43},
        ]
        tail = self.reading(
            ("Next", 6.01, 6.37, 0.78),
            ("league", 6.37, 6.61, 0.98),
            ("matches,", 6.61, 6.99, 0.99),
            ("Motherwell,", 7.23, 7.87, 0.94),
            ("Dundee", 8.01, 8.61, 0.998),
            ("United.", 8.61, 8.93, 0.97),
        )
        self.readings = [tail, deepcopy(tail)]

    @staticmethod
    def reading(*words):
        return {
            "text": " ".join(word[0] for word in words),
            "language": "en",
            "words": [
                {"text": text, "start": start, "end": end, "asrProbability": probability}
                for text, start, end, probability in words
            ],
            "unplacedWords": 0,
        }

    def assert_rejected(self, readings):
        self.assertIs(restore_tail(self.original, self.duration, readings), self.original)

    def test_recovers_an_isolated_trailing_turn_and_preserves_original_words(self):
        self.assertEqual(missing_tail(self.original, self.duration), (6.11, 9.43))
        original_snapshot = deepcopy(self.original)

        restored = restore_tail(self.original, self.duration, self.readings)

        self.assertIsNot(restored, self.original)
        self.assertEqual(
            restored["text"], original_snapshot["text"] + " " + self.readings[0]["text"]
        )
        self.assertEqual(restored["words"], original_snapshot["words"] + self.readings[0]["words"])
        self.assertIs(restored["turns"], self.original["turns"])
        self.assertEqual(restored["unplacedWords"], 0)
        self.assertEqual(self.original, original_snapshot)

    def test_requires_two_agreeing_reads(self):
        conflicting = deepcopy(self.readings[1])
        conflicting["text"] = conflicting["text"].replace("Motherwell", "Aberdeen")
        conflicting["words"][3]["text"] = "Aberdeen,"
        self.assert_rejected(self.readings[:1])
        self.assert_rejected([self.readings[0], conflicting])

    def test_uncorroborated_text_repetition_and_missing_timings_stay_out(self):
        for extra in ["", "Thank you for watching.", "Next league matches."]:
            reading = deepcopy(self.readings[0])
            reading["text"] += extra
            if not extra:
                reading["unplacedWords"] = 1
            self.assert_rejected([reading, deepcopy(reading)])
        self.original["text"] = self.readings[0]["text"]
        self.original["words"] = [
            dict(w, start=w["start"] - 5, end=w["end"] - 5) for w in self.readings[0]["words"]
        ]
        self.assert_rejected(self.readings)

    def test_consensus_needs_word_evidence_from_both_reads(self):
        second = self.readings[1]
        second["words"][1]["asrProbability"] = 0.48
        self.assert_rejected(self.readings)
        for reading in self.readings:
            reading["words"][1]["asrProbability"] = 0.59
        self.assert_rejected(self.readings)

    def test_word_evidence_cannot_insert_protected_text_hidden_from_the_summary(self):
        for spelling in ("$Next", "[Next]", "Next*", "Next\n"):
            with self.subTest(spelling=spelling):
                for reading in self.readings:
                    reading["words"][0]["text"] = spelling
                self.assert_rejected(self.readings)

    def test_short_recovered_turn_cannot_borrow_an_earlier_voice_or_name(self):
        from audio_worker.speakers import align_words

        for turn in self.original["turns"]:
            turn.update(cluster="A", personID="p", candidateName="Authored example", score=0.9)
        self.original["turns"][1].update(start=8.62, end=9.97)
        partial = self.reading(
            ("Next", 8.50, 8.90, .78),
            ("league", 8.90, 9.12, .58),
            ("matches.", 9.12, 9.46, .98),
        )
        wider = deepcopy(partial)
        wider["words"][0]["start"] = 8.37
        wider["words"][1]["asrProbability"] = .69
        recovered = restore_tail(self.original, self.duration, [partial, wider])
        self.assertEqual(recovered["words"], self.original["words"] + partial["words"])
        rows = align_words(recovered["words"], recovered["turns"], job_id="a" * 64,
                           continuity={"A": {"continuitySpeakerID": "c" * 64, "continuitySpeakerLabel": "Speaker A"}})
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["personID"], "p")
        self.assertEqual(rows[0]["continuitySpeakerID"], "c" * 64)
        self.assertEqual(rows[1]["speakerLabel"], "Unknown speaker")
        self.assertIsNone(rows[1]["personID"])
        self.assertNotIn("continuitySpeakerID", rows[1])
        self.assertEqual(len(self.original["turns"]), 2)

    def test_an_earlier_missed_turn_or_unrelated_language_is_not_a_tail(self):
        self.original["turns"].insert(1, {"cluster": "A", "start": 4.2, "end": 5.8})
        self.assertIsNone(missing_tail(self.original, self.duration))
        self.original["turns"].pop(1)
        self.original["language"] = "de"
        self.assertIsNone(missing_tail(self.original, self.duration))

    def test_missing_turn_is_recovered_before_quality_is_sealed_or_requests_review(self):
        from audio_worker.contract import MediaRange, validate_result

        job = Job("b" * 64, "c" * 32, "microphone", 0, 1_700_000_000_000,
                  (MediaRange("c" * 64, 12, 0, 160000, 1_700_000_000_000, "d" * 64),),
                  recording_generation="d" * 32, continuity_id="e" * 32, start_sample=0)
        self.original.update(processingSeconds=0.01, voiceReferenceCount=0)
        processor = Processor(Path("."), None)
        reassess = Mock(return_value=self.readings)
        processor.audio = SimpleNamespace(
            transcribe=lambda *_: deepcopy(self.original),
            last_average_logprob=-0.11, read_tail=reassess,
            pins=json.loads((HERE / "runtime-pins.json").read_bytes()),
        )
        result = processor.quality(job, "authored")
        reassess.assert_called_once_with("authored", 10.0, (6.11, 9.43))
        self.assertEqual(result["text"], self.original["text"] + " " + self.readings[0]["text"])
        self.assertEqual(result["reviewReasons"], [])
        self.assertNotIn("tailRecovery", result["qualityEvidence"])
        self.assertEqual(len(result["segments"]), 2)
        self.assertEqual(result["segments"][-1]["speakerLabel"], "Speaker B")
        validate_result(result, job)
        reassess.return_value = []
        retained = processor.quality(job, "authored")
        self.assertEqual(retained["text"], self.original["text"])
        self.assertIn("disagreement", retained["reviewReasons"])
        self.assertNotIn("tailRecovery", retained["qualityEvidence"])
        validate_result(retained, job)
        reassess.side_effect = RuntimeError("optional crop failed")
        failed = processor.quality(job, "authored")
        self.assertEqual(failed["text"], self.original["text"])
        self.assertIn("disagreement", failed["reviewReasons"])
        validate_result(failed, job)
        for exception in (TimeoutError, InterruptedError):
            reassess.side_effect = exception()
            with self.assertRaises(exception):
                processor.quality(job, "authored")
        reassess.reset_mock(side_effect=True)
        self.original["turns"].pop()
        processor.quality(job, "authored")
        reassess.assert_not_called()

    def test_tail_receipt_round_trips_and_never_leaves_repair(self):
        self.original["text"] = "Good morning, and welcome."
        self.original["words"][-1]["text"] = "and"
        self.original["words"].append({"text": "welcome.", "start": 3.75, "end": 3.9, "asrProbability": 0.95})
        self.original.update(processingSeconds=0.0, voiceReferenceCount=0)
        self.readings[1]["words"][0].update(start=5.96, asrProbability=0.86)
        near, wide = (deepcopy(reading["words"]) for reading in self.readings)
        for reading in self.readings:
            for word in reading["words"]:
                word["text"] = " " + word["text"]

        def mutating_retry(_wav, _duration, candidate):
            self.assertNotIn("tailRecovery", candidate)
            candidate["turns"][0]["cluster"] = "altered"
            candidate["words"][0]["text"] = "altered"
            return {"words": []}, None

        with TemporaryDirectory() as directory:
            root = Path(directory)
            queue = CompanionQueue(root)
            self.addCleanup(queue.close)
            fixture = test_companion.CompanionTests()
            fixture.store = "6a6b46ea-551c-42a5-b760-a8c20a47aa9a"
            job = fixture.speaker_job()
            job["speaker"]["sourceIdentity"]["sampleCount"] = 160000
            job["speaker"]["media"][0]["countSamples"] = 160000
            job["speaker"]["firstPassText"] = self.original["text"]
            job_id = hashlib.sha256(encode(job)).hexdigest()
            request = audio_request(job)
            audio_id = hashlib.sha256(encode(request)).hexdigest()
            parsed = Job.parse(request, audio_id)
            processor = Processor(root, None)
            processor.audio = SimpleNamespace(
                transcribe=Mock(return_value=self.original), read_tail=Mock(return_value=self.readings),
                last_average_logprob=-0.11, repair=mutating_retry,
                pins=json.loads((HERE / "runtime-pins.json").read_bytes()),
            )

            with patch("retrace_companion.worker.decode_window"):
                result = processor.process(job_id, job)
                cache = processor.cache("quality") / (audio_id + ".json")
                saved = cache.read_bytes()
                cached = load_result(cache, parsed)
                response = decode(encode(result), MAX_RESULT)
                validate_companion_result(response, job, job_id)
                enrichment = response["speakerEnrichment"]
                proof = enrichment["qualityEvidenceSHA256"]
                self.assertEqual(proof, quality_evidence_sha256(cached))
                receipt = enrichment["tailRecovery"]
                self.assertEqual(receipt, {
                    "version": 1, "prefixWordCount": 4, "start": 6.11, "end": 9.43,
                    "alternate": wide,
                })
                self.assertEqual(cached["qualityEvidence"]["tailRecovery"], receipt)
                self.assertEqual(enrichment["turns"][-1]["words"], near)
                without_receipt = deepcopy(cached)
                del without_receipt["qualityEvidence"]["tailRecovery"]
                self.assertNotEqual(quality_evidence_sha256(without_receipt), proof)
                self.assertEqual(processor.process(job_id, job), result)
                processor.audio.transcribe.assert_called_once()
                processor.audio.read_tail.assert_called_once()

                retry = dict(job, processingStage="repair",
                             repairBaselineSHA256=hashlib.sha256(cached["text"].encode()).hexdigest(),
                             repairQualityEvidenceSHA256=proof)
                retry_id = hashlib.sha256(encode(retry)).hexdigest()
                repaired = processor.process(retry_id, retry)["speakerEnrichment"]
                self.assertEqual(repaired["repairDisposition"], "retained")
                self.assertIn("disagreement", enrichment["reviewReasons"])
                self.assertEqual(repaired["reviewReasons"], enrichment["reviewReasons"])
                self.assertEqual(repaired["turns"], enrichment["turns"])
                self.assertNotIn("tailRecovery", repaired)
                self.assertEqual(repaired["qualityEvidenceSHA256"], proof)
                self.assertEqual(cache.read_bytes(), saved)

                self.assert_rejects_malformed_receipt(cache, parsed, cached, response, job, job_id, retry, retry_id)
                publish_file(root / "results" / (job_id + ".json"), encode(result))
                cache.unlink()
                self.assertEqual(processor.process(job_id, job), result)

            def altered_alignment(*args, **kwargs):
                rows = align_words(*args, **kwargs)
                rows[-1]["words"][0]["asrProbability"] = 0.9
                return rows

            with patch("retrace_companion.worker.align_words", side_effect=altered_alignment):
                altered = processor.quality(parsed, root / "authored.wav")
            self.assertEqual(altered["text"], cached["text"])
            self.assertNotIn("tailRecovery", altered["qualityEvidence"])

            del self.original["words"][0]["asrProbability"]
            unproved_prefix = processor.quality(parsed, root / "authored.wav")
            self.assertEqual(unproved_prefix["text"], cached["text"])
            self.assertNotIn("tailRecovery", unproved_prefix["qualityEvidence"])

    def assert_rejects_malformed_receipt(self, cache, parsed, cached, response, job, job_id, retry, retry_id):
        from audio_worker.contract import validate_result as validate_audio_result

        for bad_receipt in (
            None,
            {"version": True},
            {"prefixWordCount": 3},
            {"prefixWordCount": 5},
            {"start": 2.0},
            {"end": 9.95, "wordCount": 6},
            {"alternate": [{"text": "Next"}] * 3},
        ):
            with self.subTest(receipt=bad_receipt):
                bad_cache, bad_response = deepcopy(cached), deepcopy(response)
                receipt = cached["qualityEvidence"]["tailRecovery"]
                value = None if bad_receipt is None else receipt | bad_receipt
                bad_cache["qualityEvidence"]["tailRecovery"] = value
                bad_response["speakerEnrichment"]["tailRecovery"] = value
                with self.assertRaises(JobError):
                    validate_audio_result(bad_cache, parsed)
                with self.assertRaises(CompanionError):
                    validate_companion_result(bad_response, job, job_id)

        for update in ({"text": "New"}, {"asrProbability": 0.5}, {"start": 5.86, "end": 6.10}):
            with self.subTest(word=update):
                bad_cache, bad_response = deepcopy(cached), deepcopy(response)
                receipt = bad_cache["qualityEvidence"]["tailRecovery"]
                receipt["alternate"][0].update(update)
                bad_response["speakerEnrichment"]["tailRecovery"] = receipt
                corrupt_cache = cache.with_name("malformed.json")
                corrupt_cache.write_bytes(encode(bad_cache))
                with self.assertRaises(JobError):
                    load_result(corrupt_cache, parsed)
                with self.assertRaises(CompanionError):
                    validate_companion_result(bad_response, job, job_id)

        invalid = deepcopy(response)
        del invalid["speakerEnrichment"]["qualityEvidenceSHA256"]
        with self.assertRaises(CompanionError):
            validate_companion_result(invalid, job, job_id)
        invalid = deepcopy(response)
        invalid["jobID"] = retry_id
        with self.assertRaises(CompanionError):
            validate_companion_result(invalid, retry, retry_id)
        invalid = deepcopy(response)
        del invalid["speakerEnrichment"]["turns"][-1]["words"]
        with self.assertRaises(CompanionError):
            validate_companion_result(invalid, job, job_id)

    def test_rejects_new_protected_terms_even_when_the_reads_agree(self):
        for protected_term in ("12", "not"):
            with self.subTest(protected_term=protected_term):
                reading = deepcopy(self.readings[0])
                reading["text"] = reading["text"].replace("league", protected_term)
                reading["words"][1]["text"] = protected_term
                self.assert_rejected([reading, deepcopy(reading)])

    def test_rejects_weak_invalid_untimed_or_out_of_range_words(self):
        for field, value in (
            ("asrProbability", 0.22),
            ("asrProbability", float("nan")),
            ("asrProbability", 1.1),
            ("end", 10.01),
            ("end", 5.99),
            ("start", None),
        ):
            with self.subTest(field=field, value=value):
                reading = deepcopy(self.readings[1])
                reading["words"][0][field] = value
                self.assert_rejected([self.readings[0], reading])

    def test_rejects_agreement_when_read_timestamps_drift(self):
        shifted = deepcopy(self.readings[1])
        for word in shifted["words"]:
            word["start"] += 0.4
            word["end"] += 0.4
        self.assert_rejected([self.readings[0], shifted])

    def test_rejects_results_with_preexisting_unplaced_words(self):
        self.original["unplacedWords"] = 1
        self.assertIsNone(missing_tail(self.original, self.duration))
        self.assert_rejected(self.readings)

    def test_rejects_overlapping_voices(self):
        self.original["turns"].append({"cluster": "A", "start": 7.6, "end": 8.15})
        self.assertIsNone(missing_tail(self.original, self.duration))
        self.assert_rejected(self.readings)

    def test_does_not_duplicate_final_speech_already_covered(self):
        self.original["text"] += " " + self.readings[0]["text"]
        self.original["words"].extend(self.readings[0]["words"])
        self.assertIsNone(missing_tail(self.original, self.duration))
        self.assert_rejected(self.readings)

    def test_ignores_a_short_isolated_event(self):
        self.original["turns"][1]["end"] = 7.31
        self.assertIsNone(missing_tail(self.original, self.duration))
        self.assert_rejected(self.readings)

    def test_requires_useful_words_in_original_and_repeat_reads(self):
        empty_reading = self.reading()
        self.assert_rejected([empty_reading, deepcopy(empty_reading)])
        self.original.update(empty_reading)
        self.assertIsNone(missing_tail(self.original, self.duration))
        self.assert_rejected(self.readings)
