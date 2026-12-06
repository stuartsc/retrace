"""Authored samples exercise real v2 worker publication and the offline scoring CLI."""

import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from audio_worker.contract import RATE, load_job, publish_result
from audio_worker.speakers import align_words
from speech_accuracy.score import InputError, evaluate


def phrase(start, end, text, *critical):
    return {
        "startSample": int(start * RATE),
        "endSample": int(end * RATE),
        "text": text,
        "critical": list(critical),
    }


def turn(start, end, kind, person=None, clean=True):
    row = {
        "startSample": int(start * RATE),
        "endSample": int(end * RATE),
        "kind": kind,
        "clean": clean,
    }
    if person is not None:
        row["personID"] = person
    return row


class ScoringTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.jobs = self.root / "jobs"
        self.results = self.root / "results"
        self.jobs.mkdir()
        self.results.mkdir()
        self.reference = self.root / "private-input.json"
        self.rows = []

    def add(self, source="microphone", start=10, seconds=25):
        request = {
            "version": 2,
            "storeID": "11111111-1111-4111-8111-111111111111",
            "recordingGeneration": "22222222-2222-4222-8222-222222222222",
            "continuityID": "33333333-3333-4333-8333-333333333333",
            "source": source,
            "startSample": start * RATE,
            "startMilliseconds": 1700000000000 + start * 1000,
            "media": [
                {
                    "sha256": "a" * 64,
                    "byteCount": 1,
                    "offsetSamples": 0,
                    "countSamples": seconds * RATE,
                    "startMilliseconds": 1700000000000 + start * 1000,
                    "mediaID": "b" * 64,
                }
            ],
        }
        raw = json.dumps(request).encode()
        key = hashlib.sha256(raw).hexdigest()
        path = self.jobs / (key + ".job.json")
        path.write_bytes(raw)
        self.rows.append({"jobID": key, "source": source, "phrases": None, "turns": []})
        return load_job(path), self.rows[-1]

    def publish(self, job, fragments, full=None, unplaced=0):
        # Give authored words known time slots, then let the production worker merge them.
        words = []
        turns = []
        for index, (start, end, text, person, similarity) in enumerate(fragments):
            parts = text.split()
            boundaries = [
                start + (end - start) * i / len(parts) for i in range(len(parts))
            ]
            for word, lo, hi in zip(parts, boundaries, boundaries[1:] + [end]):
                words.append(dict(start=lo, end=hi, text=word))
            if person is not None:
                turns.append(
                    dict(
                        start=start,
                        end=end,
                        cluster=str(index),
                        personID=person,
                        candidateName="Private Candidate",
                        score=similarity,
                    )
                )
        segments = align_words(words, turns, job_id=job.identifier)
        pins = Path(__file__).parents[1] / "audio_worker" / "runtime-pins.json"
        result = dict(
            jobID=job.identifier,
            storeID=job.store_id,
            source=job.source,
            startMilliseconds=job.start_ms,
            endMilliseconds=job.end_ms,
            sampleCount=job.sample_count,
            status="complete",
            automaticNamesCalibrated=False,
            segments=segments,
            text=" ".join(w["text"] for w in words) if full is None else full,
            language="en",
            models=json.loads(pins.read_text()),
            unplacedWords=unplaced,
            voiceReferenceCount=2,
            processingSeconds=1.0,
            totalSeconds=1.5,
            processPeakResidentBytes=1024,
            **job.result_identity,
        )
        publish_result(self.results, job.identifier, result)

    def write_reference(self):
        self.reference.write_text(
            json.dumps(
                {
                    "version": 1,
                    "referenceKind": "authored",
                    "recordings": self.rows,
                }
            )
        )

    def score(self, threshold=None):
        self.write_reference()
        return evaluate(self.reference, self.jobs, self.results, threshold)

    def test_occurrences_contiguous_entities_numerals_and_negations(self):
        job, row = self.add()
        row["phrases"] = [
            phrase(
                11,
                13,
                "No no Keira Lee 19.",
                {"kind": "entity", "startWord": 2, "endWord": 4},
            ),
            phrase(15, 16, "Don’t pay -5."),
        ]
        self.publish(
            job,
            [
                (1, 3, "NO Keira M Lee 90", None, None),
                (5.125, 6, "don't pay 5", None, None),
            ],
        )
        out = self.score()["sources"]["microphone"]
        self.assertEqual(
            out["anchored_word_error_rate"],
            {"numerator": 4, "denominator": 8, "rate": 0.5},
        )
        ratios = out["critical_recall"]
        self.assertEqual(
            (ratios["negation"]["numerator"], ratios["negation"]["denominator"]), (2, 3)
        )
        self.assertEqual(
            (ratios["numeral"]["numerator"], ratios["numeral"]["denominator"]), (0, 2)
        )
        self.assertEqual(ratios["entity"]["numerator"], 0)
        self.assertEqual(out["timing"]["start_absolute_error_ms"]["p95"], 125)

    def test_moved_repeated_words_and_sources_never_cross_match(self):
        mic, m = self.add()
        system, s = self.add(source="system")
        m["phrases"] = [phrase(11, 12, "No"), phrase(16, 17, "No")]
        s["phrases"] = [phrase(11, 12, "Yes")]
        self.publish(mic, [(1, 2, "No", None, None), (10, 11, "No", None, None)])
        self.publish(system, [(1, 2, "No", None, None)])
        out = self.score()["sources"]
        self.assertEqual(out["microphone"]["lexical_word_error_rate"]["rate"], 0)
        self.assertEqual(out["system"]["lexical_word_error_rate"]["rate"], 1)
        self.assertEqual(out["microphone"]["anchored_word_counts"]["deletions"], 1)
        self.assertEqual(out["microphone"]["anchored_word_counts"]["insertions"], 1)
        self.assertEqual(
            out["microphone"]["critical_recall"]["negation"]["numerator"], 1
        )
        self.assertEqual(out["system"]["anchored_word_counts"]["substitutions"], 1)
        self.assertEqual(out["system"]["critical_recall"]["negation"]["denominator"], 0)
        s["source"] = "microphone"
        with self.assertRaises(InputError):
            self.score()

    def test_crossing_or_long_segments_and_unplaced_words_cannot_pass(self):
        job, row = self.add()
        row["phrases"] = [
            phrase(11, 12, "Not"),
            phrase(12, 13, "12"),
            phrase(18, 20, "Keira"),
        ]
        self.publish(
            job,
            [(1, 3, "Not 12", None, None), (6, 14, "Keira", None, None)],
            full="Not 12 secret Keira",
            unplaced=1,
        )
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["anchored_word_counts"]["deletions"], 3)
        self.assertEqual(out["anchored_word_counts"]["insertions"], 4)
        self.assertEqual(out["timing"]["unassigned_segments"], 2)
        self.assertEqual(out["timing"]["phrases_without_candidate"], 3)
        self.assertEqual(out["timing"]["start_absolute_error_ms"]["p95"], None)

    def test_two_microphone_routes_keep_independent_word_and_coverage_denominators(
        self,
    ):
        wide, a = self.add()
        narrow, b = self.add(start=40)
        _, unknown = self.add(source="system")
        a.update(route="wideband_microphone", phrases=[phrase(10, 11, "No fee")])
        b.update(route="narrowband_bluetooth", phrases=[phrase(40, 41, "No")])
        unknown["phrases"] = [phrase(10, 11, "Another")]
        self.publish(wide, [(0, 1, "No fee", None, None)])
        self.publish(narrow, [(0, 1, "Yes", None, None)])
        out = self.score()
        routes, sources = out["routes"], out["sources"]
        self.assertEqual(
            routes["wideband_microphone"]["anchored_word_error_rate"]["rate"], 0
        )
        self.assertEqual(
            routes["narrowband_bluetooth"]["anchored_word_error_rate"]["rate"], 1
        )
        self.assertEqual(
            sources["microphone"]["anchored_word_error_rate"]["rate"], 1 / 3
        )
        self.assertEqual(sources["microphone"]["recordings"], 2)
        self.assertEqual(
            routes["wideband_microphone"]["critical_recall"]["negation"]["rate"], 1
        )
        self.assertEqual(
            routes["narrowband_bluetooth"]["critical_recall"]["negation"]["rate"], 0
        )
        self.assertEqual(routes["unreported"]["missing_results"], 1)
        self.assertEqual(routes["unreported"]["lexical_word_error_rate"]["rate"], 1)
        self.assertEqual(routes["voip"]["recordings"], 0)
        b["route"] = "private-room-name"
        with self.assertRaisesRegex(InputError, "^invalid_reference_route$"):
            self.score()

    def test_suggestion_and_locked_trial_name_fractions_handle_abstentions_and_unknown(
        self,
    ):
        job, row = self.add(seconds=40)
        row["turns"] = [
            turn(10, 14, "enrolled", "p1"),
            turn(15, 19, "enrolled", "p1"),
            turn(20, 24, "enrolled", "p2"),
            turn(25, 29, "enrolled", "p2"),
            turn(30, 32, "unknown"),
            turn(33, 36, "enrolled", "p1"),
            turn(37, 41, "overlap"),
            turn(42, 46, "enrolled", "p2", clean=False),
        ]
        self.publish(
            job,
            [
                (0, 4, "A", "p1", 0.95),
                (5, 9, "B", "p2", 0.98),
                (10, 14, "C", "p2", 0.7),
                (20, 22, "D", "p2", 0.93),
                (23, 26, "E", "p1", 0.99),
                (27, 31, "F", "p2", 0.96),
                (32, 36, "G", "p2", 0.97),
                (37, 38, "H", "p2", 0.99),
            ],
        )
        base = self.score()["sources"]["microphone"]
        self.assertIsNone(base["names"]["enrolled_precision"]["rate"])
        out = self.score(0.9)["sources"]["microphone"]
        names, suggestions = out["names"], out["suggestions"]
        self.assertEqual(names["enrolled_precision"]["rate"], 1 / 2)
        self.assertEqual(names["enrolled_recall"]["rate"], 1 / 4)
        self.assertEqual(names["open_set_precision"]["rate"], 1 / 3)
        self.assertEqual(names["unknown_false_claim_rate"]["rate"], 1)
        self.assertEqual(names["overlap_turns_with_claim"], 1)
        self.assertEqual(names["excluded_enrolled_turns_with_claim"], 2)
        self.assertEqual(names["unannotated_claim_samples"], RATE)
        self.assertEqual(suggestions["enrolled_precision"]["rate"], 2 / 3)
        self.assertEqual(suggestions["enrolled_recall"]["rate"], 2 / 4)
        self.assertEqual(
            out["speaker_coverage"]["eligible_turns_without_timed_output"], 1
        )

    def test_missing_results_are_deletions_abstentions_and_null_timing(self):
        _, row = self.add()
        row["phrases"] = [
            phrase(10, 11, "nine", {"kind": "numeral", "startWord": 0, "endWord": 1})
        ]
        row["turns"] = [turn(10, 14, "enrolled", "p1"), turn(15, 19, "unknown")]
        out = self.score(0.9)["sources"]["microphone"]
        self.assertEqual(out["missing_results"], 1)
        self.assertEqual(out["anchored_word_error_rate"]["rate"], 1)
        self.assertEqual(out["critical_recall"]["numeral"]["rate"], 0)
        self.assertEqual(out["names"]["enrolled_recall"]["rate"], 0)
        self.assertIsNone(out["names"]["enrolled_precision"]["rate"])
        self.assertEqual(out["names"]["unknown_false_claim_rate"]["denominator"], 1)
        self.assertEqual(
            out["speaker_coverage"]["unknown_turns_without_timed_output"], 1
        )

    def test_missing_text_reference_and_reviewed_silence_are_different(self):
        unlabelled, _ = self.add()
        silent, row = self.add(start=40)
        row["phrases"] = []
        self.publish(unlabelled, [(1, 2, "Cannot count these", None, None)])
        self.publish(silent, [(1, 2, "Unexpected", None, None)])
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["timing"]["recordings_without_text_reference"], 1)
        self.assertEqual(
            out["anchored_word_error_rate"],
            {"numerator": 1, "denominator": 0, "rate": None},
        )

    def test_partial_and_conflicting_names_remain_in_precision_denominator(self):
        job, row = self.add()
        row["turns"] = [
            turn(20, 24, "enrolled", "p3"),
            turn(10, 14, "enrolled", "p1"),
            turn(15, 19, "enrolled", "p2"),
        ]
        self.publish(
            job,
            [
                (0, 1, "partial", "p1", 0.9),
                (5, 7.5, "correct", "p2", 0.9),
                (8, 9, "conflicting", "p3", 0.9),
                (10, 12, "half", "p3", 0.9),
            ],
        )
        out = self.score(0.9)["sources"]["microphone"]["names"]
        self.assertEqual(out["enrolled_precision"]["rate"], 3 / 4)
        self.assertEqual(out["enrolled_recall"]["rate"], 1)
        self.assertEqual(out["supported_turn_precision"]["rate"], 1 / 3)
        self.assertEqual(out["supported_turn_recall"]["rate"], 1 / 3)
        self.assertEqual(out["insufficient_correct_coverage"], 1)
        self.assertEqual(out["wrong_or_conflicting_enrolled"], 1)

    def test_inconsistent_full_text_is_rejected_and_untimed_speech_cannot_match(self):
        job, row = self.add()
        row["phrases"] = [phrase(10, 11, "No")]
        self.publish(job, [], full="No", unplaced=1)
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["anchored_word_error_rate"]["numerator"], 2)
        self.assertEqual(out["critical_recall"]["negation"]["numerator"], 0)
        path = self.results / (job.identifier + ".json")
        path.unlink()
        self.publish(job, [(0, 1, "No", None, None)], full="Yes")
        with self.assertRaisesRegex(InputError, "timed_and_full_text_disagree"):
            self.score()

    def test_overlapping_source_jobs_or_human_windows_fail_closed(self):
        _, a = self.add()
        self.add(start=15)
        with self.assertRaises(InputError):
            self.score()
        self.rows.pop()
        a["turns"] = [turn(11, 15, "enrolled", "p1"), turn(12, 14, "unknown")]
        with self.assertRaises(InputError):
            self.score()
        a["turns"] = []
        a["phrases"] = [phrase(9, 11, "wrong sample origin")]
        with self.assertRaises(InputError):
            self.score()

    def test_worker_split_punctuation_currency_and_unspaced_writing(self):
        job, row = self.add()
        row["phrases"] = [
            phrase(10, 12, "Don’t pay $19.95."),
            phrase(14, 15, "你好世界"),
        ]
        self.publish(
            job,
            [
                (0, 2, "Don ' t pay $ 19 . 95 .", None, None),
                (4, 5, "你 好 世 界", None, None),
            ],
            full="Don’t pay $19.95. 你好世界",
        )
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["lexical_word_error_rate"]["rate"], 0)
        self.assertEqual(
            out["anchored_word_error_rate"],
            {"numerator": 0, "denominator": 4, "rate": 0},
        )
        self.assertEqual(out["critical_recall"]["negation"]["rate"], 1)
        self.assertEqual(out["critical_recall"]["numeral"]["rate"], 1)
        self.assertEqual(out["timing"]["retokenised_recordings"], 1)

    def test_canonical_token_split_across_worker_speakers_stays_unlocated(self):
        job, row = self.add()
        row["phrases"] = [phrase(10, 12, "Pay 3.50")]
        self.publish(
            job,
            [(0, 1, "Pay 3 .", "p1", 0.8), (1, 2, "50", "p2", 0.8)],
            full="Pay 3.50",
        )
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["lexical_word_error_rate"]["rate"], 0)
        self.assertEqual(out["anchored_word_counts"]["correct"], 1)
        self.assertEqual(out["anchored_word_counts"]["insertions"], 1)
        self.assertEqual(out["anchored_word_counts"]["deletions"], 1)
        self.assertEqual(out["timing"]["unlocated_full_text_words"], 1)
        self.assertEqual(out["critical_recall"]["numeral"]["rate"], 0)

    def test_missing_fragment_inside_an_unspaced_token_has_lexical_but_no_timed_credit(
        self,
    ):
        job, row = self.add()
        row["phrases"] = [phrase(10, 12, "漢字語")]
        self.publish(job, [(0, 2, "漢 語", None, None)], full="漢字語", unplaced=1)
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["lexical_word_error_rate"]["rate"], 0)
        self.assertEqual(out["anchored_word_error_rate"]["rate"], 2)
        self.assertEqual(out["timing"]["unresolved_tokenisation_recordings"], 1)
        self.assertEqual(out["timing"]["phrases_without_candidate"], 1)

    def test_outer_quotes_and_decimal_fragments_share_only_their_true_segment(self):
        job, row = self.add()
        row["phrases"] = [phrase(10, 12, "Say ‘hello’ then $1.25")]
        self.publish(
            job,
            [(0, 2, "Say ‘ hello ’ then $ 1 . 25", None, None)],
            full="Say ‘hello’ then $1.25",
        )
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["lexical_word_error_rate"]["rate"], 0)
        self.assertEqual(out["anchored_word_error_rate"]["rate"], 0)

    def test_different_numeric_content_is_rejected_with_a_fixed_category(self):
        job, row = self.add()
        row["phrases"] = [phrase(10, 12, "Pay 1995")]
        self.publish(job, [(0, 2, "Pay 19 . 95", None, None)], full="Pay 1995")
        with self.assertRaisesRegex(InputError, "^timed_and_full_text_disagree$"):
            self.score()

    def test_adjacent_integral_samples_survive_production_second_round_trips(self):
        job, row = self.add()
        first, second = phrase(13, 14, "No"), phrase(14, 15, "Yes")
        first["endSample"] = second["startSample"] = job.start_sample + 64480
        row["phrases"] = [first, second]
        self.publish(job, [(3, 4.03, "No", "p1", 0.8), (4.03, 5, "Yes", "p2", 0.8)])
        out = self.score()["sources"]["microphone"]
        self.assertEqual(out["anchored_word_error_rate"]["rate"], 0)
        self.assertEqual(out["timing"]["start_absolute_error_ms"]["p95"], 0)
        self.assertEqual(out["timing"]["end_absolute_error_ms"]["p95"], 0)

    def test_lexical_wer_and_timed_wer_separate_a_correct_long_merged_utterance(self):
        job, row = self.add()
        row.update(
            route="voip",
            phrases=[phrase(10, 14, "One two"), phrase(14, 18, "three four")],
        )
        self.publish(job, [(0, 8, "One two three four", None, None)])
        out = self.score()
        for stats in (out["routes"]["voip"], out["sources"]["microphone"]):
            self.assertEqual(
                stats["lexical_word_error_rate"],
                {"numerator": 0, "denominator": 4, "rate": 0},
            )
            self.assertEqual(
                stats["anchored_word_error_rate"],
                {"numerator": 8, "denominator": 4, "rate": 2},
            )
            self.assertEqual(stats["timing"]["phrases_without_candidate"], 2)

    def test_full_job_lexical_distance_handles_insert_delete_and_substitute_past_64_words(
        self,
    ):
        job, row = self.add()
        words = [f"term{i}" for i in range(130)]
        row["phrases"] = [
            phrase(10 + i, 11 + i, " ".join(words[i * 10 : i * 10 + 10]))
            for i in range(13)
        ]
        hypothesis = words[1:64] + ["replacement"] + words[65:] + ["extra"]
        self.publish(job, [(0, 13, " ".join(hypothesis), None, None)])
        out = self.score()["sources"]["microphone"]
        self.assertEqual(
            out["lexical_word_error_rate"],
            {"numerator": 3, "denominator": 130, "rate": 3 / 130},
        )

    def test_malformed_cli_arguments_have_a_fixed_content_free_error(self):
        command = [
            sys.executable,
            "-m",
            "speech_accuracy.score",
            "--reference",
            str(self.reference),
            "--jobs",
            str(self.jobs),
            "--results",
            str(self.results),
        ]
        for arguments in (
            ["--misspelled-option", str(self.root)],
            ["--name-threshold", str(self.reference)],
        ):
            with self.subTest(case=arguments[0]):
                bad = subprocess.run(
                    command + arguments, capture_output=True, text=True
                )
                self.assertEqual(bad.returncode, 2)
                self.assertEqual(bad.stdout, "")
                self.assertEqual(json.loads(bad.stderr), {"error": "invalid_arguments"})

    def test_cli_emits_only_aggregate_fields_and_rejects_mismatched_result(self):
        job, row = self.add()
        row["phrases"] = [phrase(10, 11, "Private phrase")]
        self.publish(job, [(0, 1, "Private phrase", "private-person", 0.99)])
        self.write_reference()
        command = [
            sys.executable,
            "-m",
            "speech_accuracy.score",
            "--reference",
            str(self.reference),
            "--jobs",
            str(self.jobs),
            "--results",
            str(self.results),
        ]
        run = subprocess.run(command, capture_output=True, text=True, check=True)
        self.assertEqual(run.stderr, "")
        for value in (
            "private",
            str(self.root),
            job.identifier,
            job.store_id,
            'phrase"',
            "0.99",
        ):
            self.assertNotIn(value.lower(), run.stdout.lower())
        self.assertEqual(json.loads(run.stdout)["reference_kind"], "authored")
        path = self.results / (job.identifier + ".json")
        raw = json.loads(path.read_text())
        raw["source"] = "system"
        path.write_text(json.dumps(raw))
        bad = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(bad.returncode, 0)
        self.assertNotIn(str(self.root), bad.stdout + bad.stderr)
        self.assertNotIn("Private", bad.stdout + bad.stderr)


if __name__ == "__main__":
    unittest.main()
