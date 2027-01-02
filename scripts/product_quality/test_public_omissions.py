import hashlib
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from product_quality.public_omissions import (
    Match,
    evidence_for,
    load_reading,
    occurrence,
    summarize,
    verify_pair,
)
from speech_accuracy.score import InputError


def reading(text, frames, spans):
    return load_reading({
        "text": text,
        "sample_count": frames,
        "sha256": "a" * 64,
        "elapsed": 1.0,
        "words": spans,
    }, frames)


class PublicOmissionsTests(unittest.TestCase):
    def test_pcm_verification_requires_both_members_and_exact_gap(self):
        first, second = bytes([1, 0, 2, 0]), bytes([3, 0, 4, 0])
        digest = hashlib.sha256(first + bytes(12800) + second).hexdigest()
        self.assertTrue(verify_pair(first, second, digest))
        self.assertFalse(verify_pair(first, None, digest))
        with self.assertRaisesRegex(InputError, "pair_pcm_digest"):
            verify_pair(second, first, digest)

    def test_pair_word_span_is_translated_back_to_the_utterance_clock(self):
        first = reading("Here.", 16000, [[" Here.", 0.2, 0.5, 0.9]])
        second = reading("There.", 16000, [[" There.", 0.1, 0.3, 0.8]])
        pair = reading("Here. There.", 38400, [[" Here.", 0.2, 0.5, 0.9],
                                              [" There.", 1.51, 1.68, 0.95]])
        measurements = evidence_for(((1, 0),), [["here"], ["there"]],
                                    [first, second], [pair], [16000, 16000], [False])
        self.assertEqual(measurements, [(Match("definite", (1600, 4800), 0.8),
                                         Match("definite", (1760, 4480), 0.95), False)])
        result = summarize(measurements)
        supplied = result["supplied_readings"]
        self.assertEqual(supplied["same_model_overlapping_spans"], 1)
        self.assertEqual(result["pair_pcm_reverified"]["cases"], 0)
        self.assertEqual(supplied["max_start_difference_frames"], 160)
        self.assertEqual(supplied["max_end_difference_frames"], 320)

    def test_ambiguous_or_out_of_clip_word_spans_supply_no_timing(self):
        ambiguous = reading("Here.", 16000, [[" Here.", 0.2, 0.5, 0.9]])
        self.assertEqual(occurrence(["here", "here"], ambiguous, 0, 0, 16000), Match("ambiguous"))
        self.assertEqual(occurrence(["here"], ambiguous, 0, 4000, 16000), Match("definite"))
        repeated = reading("Here here.", 16000, [[" Here", 0.2, 0.5, 0.9],
                                                  [" here.", 0.6, 0.9, 0.95]])
        self.assertEqual(occurrence(["here"], repeated, 0, 0, 16000), Match("definite"))

    def test_duplicate_label_across_the_cut_withholds_timing(self):
        repeated = reading("Here here.", 16000, [[" Here", 0.2, 0.4, 0.9],
                                                  [" here.", 0.6, 0.9, 0.95]])
        self.assertEqual(occurrence(["here"], repeated, 0, 8000, 16000), Match("definite"))

    def test_receipt_only_measurements_do_not_influence_reverified_metrics(self):
        result = summarize([
            (Match("definite", (100, 200), 0.8), Match("definite", (110, 210), 0.85), True),
            (Match("definite", (100, 200), 0.4), Match("definite", (300, 500), 0.99), False),
        ])
        supplied, reverified = result["supplied_readings"], result["pair_pcm_reverified"]
        self.assertEqual([supplied["cases"], reverified["cases"]], [2, 1])
        self.assertEqual([supplied["same_model_clip_contained_spans"],
                          reverified["same_model_clip_contained_spans"]], [2, 1])
        self.assertEqual([supplied["same_model_overlapping_spans"],
                          reverified["same_model_overlapping_spans"]], [1, 1])
        self.assertEqual([supplied["max_start_difference_frames"],
                          reverified["max_start_difference_frames"]], [200, 10])
        self.assertEqual([supplied["max_end_difference_frames"],
                          reverified["max_end_difference_frames"]], [300, 10])
        self.assertEqual(supplied["isolated_probability_range"], [0.4, 0.8])
        self.assertEqual(reverified["isolated_probability_range"], [0.8, 0.8])
        self.assertEqual(supplied["paired_probability_range"], [0.85, 0.99])
        self.assertEqual(reverified["paired_probability_range"], [0.85, 0.85])

    def test_missing_reading_does_not_count_as_same_model_support(self):
        measurements = [(Match("missing"), Match("definite", (800, 1000), 0.95), True)]
        result = summarize(measurements)["pair_pcm_reverified"]
        self.assertEqual(result["isolated_definite_matches"], 0)
        self.assertEqual(result["paired_definite_matches"], 1)
        self.assertEqual(result["cases"], 1)
        self.assertEqual(result["same_model_definite_matches"], 0)
        self.assertIsNone(result["max_start_difference_frames"])


if __name__ == "__main__":
    unittest.main()
