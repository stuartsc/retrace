"""Pure tests for exact MLX word placement on the original audio clock."""

import unittest
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from audio_worker.contract import JobError
from product_quality.word_placement import PlacedReading, PlacedWord, place_reading


def word(label, start, end, probability=None):
    return {"word": label, "start": start, "end": end, "probability": probability}


def reading(*words, text=None):
    if text is None:
        text = "".join(item["word"] for item in words)
    return {"text": text, "segments": [{"words": list(words)}]}


class WordPlacementTests(unittest.TestCase):
    def place(self, value):
        return place_reading(
            value, start=80_003, end=144_003, keep_start=96_003, keep_end=128_003
        )

    def assert_unproven(self, value):
        with self.assertRaisesRegex(JobError, "^unproven_word_placement$"):
            self.place(value)

    def test_preserves_exact_labels_and_all_timed_context_across_segments(self):
        value = reading(
            word("  Earlier,", 0, 0.40, 0.93),
            word(" Jo", 0.99999, 1.25, 1),
            word(" didn't", 1.25, 1.75, 0.82),
            word("\tapprove", 1.75, 2),
            word(" $4.50", 2.00004, 2.5),
            word("!", 2.5, 3.10),
            word(" Later.", 3.2, 4, 0),
            text="Earlier, Jo didn't\napprove   $4.50! Later.\n",
        )
        words = value["segments"][0]["words"]
        value["segments"] = [{"words": words[:4]}, {"words": words[4:]}]
        del words[3]["probability"]
        self.assertEqual(
            self.place(value),
            PlacedReading(
                (
                    PlacedWord("  Earlier,", 80_003, 86_403, 0.93),
                    PlacedWord(" Jo", 96_003, 100_003, 1.0),
                    PlacedWord(" didn't", 100_003, 108_003, 0.82),
                    PlacedWord("\tapprove", 108_003, 112_003, None),
                    PlacedWord(" $4.50", 112_004, 120_003, None),
                    PlacedWord("!", 120_003, 129_603, None),
                    PlacedWord(" Later.", 131_203, 144_003, 0.0),
                ),
                0,
                0,
            ),
        )

    def test_only_proven_ordered_zero_length_prefix_and_suffix_are_discarded(self):
        value = reading(
            word(" Early", 0, 0),
            word(" words", 0.5, 0.5),
            word(" before", 0.5, 1),
            word(" Centre", 1, 3),
            word(" after", 3, 3.7),
            word(" late", 3.7, 3.7),
            word(" words", 4, 4),
        )
        self.assertEqual(
            self.place(value),
            PlacedReading(
                (
                    PlacedWord(" before", 88_003, 96_003, None),
                    PlacedWord(" Centre", 96_003, 128_003, None),
                    PlacedWord(" after", 128_003, 139_203, None),
                ),
                2,
                2,
            ),
        )
        value["text"] = "before Centre after"
        self.assert_unproven(value)

    def test_rejects_zero_length_with_ambiguous_order_ownership_or_lexical_content(
        self,
    ):
        cases = {
            "all zero": [word("Only", 0, 0)],
            "prefix anchor crosses keep": [
                word("Zero", 0, 0),
                word(" anchor", 0.5, 1.1),
            ],
            "suffix anchor crosses keep": [
                word("Anchor", 2.9, 3.5),
                word(" zero", 4, 4),
            ],
            "unproven prefix boundary": [word("Zero", 1, 1), word(" anchor", 1, 2)],
            "unproven suffix boundary": [word("Anchor", 1, 3), word(" zero", 3, 3)],
            "interior outside centre": [
                word("Before", 0, 0.2),
                word(" zero", 0.3, 0.3),
                word(" after", 0.4, 0.5),
            ],
            "interior in centre": [
                word("Before", 1, 1.2),
                word(" zero", 1.3, 1.3),
                word(" after", 1.4, 1.5),
            ],
            "out of order prefix": [word("Zero", 0.5, 0.5), word(" anchor", 0.4, 0.6)],
            "out of order suffix": [word("Anchor", 3, 3.5), word(" zero", 3.4, 3.4)],
            "backwards zero sequence": [
                word("Zero", 0.3, 0.3),
                word(" one", 0.2, 0.2),
                word(" anchor", 0.4, 0.5),
            ],
            "punctuation with zero duration": [
                word("...", 0, 0),
                word(" anchor", 0.4, 0.5),
            ],
            "zero length in padding": [word("Anchor", 3, 3.5), word(" zero", 4.1, 4.1)],
        }
        for case, words in cases.items():
            with self.subTest(case=case):
                self.assert_unproven(reading(*words))

    def test_rejects_text_differences_other_than_whitespace(self):
        words = (
            word(" Ann", 1, 1.2),
            word(" didn't", 1.2, 1.4),
            word(" pay $2.50!", 1.4, 2),
        )
        for text in (
            "Anne didn't pay $2.50!",
            "Ann did pay $2.50!",
            "Ann didn't pay $2.51!",
            "Ann didn't pay 2.50!",
            "Ann didn't pay $2.50",
            "Ann pay $2.50! didn't",
            "Ann didn't pay $2.50 !",
            "ann didn't pay $2.50!",
        ):
            with self.subTest(text=text):
                self.assert_unproven(reading(*words, text=text))
        self.assert_unproven(
            reading(word("I", 1, 1.5), word("can", 1.5, 2), text="I can")
        )

    def test_rejects_times_outside_real_audio_even_if_they_round_inside(self):
        self.assert_unproven(reading(word("Negative", -0.000001, 0.5)))
        self.assert_unproven(reading(word("Padded", 3.5, 4.000001)))
        self.assert_unproven(reading(word("Beyond", 4.1, 4.2)))

    def test_rejects_backwards_overlapping_or_subsample_intervals(self):
        self.assert_unproven(reading(word("Backwards", 1.000001, 1)))
        self.assert_unproven(
            reading(word("Before", 1, 1.5), word(" overlap", 1.499999, 2))
        )
        self.assert_unproven(reading(word("Subsample", 1, 1.000001)))
        self.assert_unproven(
            reading(word("Outer subsample", 0, 0.000001), word(" anchor", 0.2, 0.5))
        )

    def test_rejects_malformed_shapes_and_bounds(self):
        for value in (
            None,
            {"text": 5, "segments": []},
            {"text": "", "segments": {}},
            {"text": "", "segments": [None]},
            {"text": "", "segments": [{}]},
            {"text": "", "segments": [{"words": [None]}]},
            {"text": "", "segments": [{"words": [{"start": 1, "end": 2}]}]},
            reading(word("   ", 1, 2)),
            reading(word("\ud800", 1, 2)),
        ):
            with self.subTest(case=repr(value)):
                self.assert_unproven(value)
        for bounds in (
            (True, 4, 1, 3),
            (-1, 4, 1, 3),
            (0, 4, -1, 3),
            (0, 4, 1, 5),
            (0, 4, 3, 3),
            (0, 0, 0, 0),
            (0, 960_001, 0, 960_001),
            (0.0, 4, 1, 3),
            (2**63, 2**63 + 1, 2**63, 2**63 + 1),
        ):
            start, end, keep_start, keep_end = bounds
            with (
                self.subTest(bounds=bounds),
                self.assertRaisesRegex(JobError, "^unproven_word_placement$"),
            ):
                place_reading(
                    reading(),
                    start=start,
                    end=end,
                    keep_start=keep_start,
                    keep_end=keep_end,
                )

    def test_rejects_invalid_numeric_fields(self):
        for value in (True, float("nan"), float("inf"), -float("inf"), "1.25", 10**500):
            with self.subTest(value=value):
                self.assert_unproven(reading(word("Start", value, 2)))
                self.assert_unproven(reading(word("End", 1, value)))
                self.assert_unproven(reading(word("Probability", 1, 2, value)))
        self.assert_unproven(reading(word("Missing start", None, 2)))
        self.assert_unproven(reading(word("Missing end", 1, None)))
        self.assert_unproven(reading(word("Probability below zero", 1, 2, -0.1)))
        self.assert_unproven(reading(word("Probability above one", 1, 2, 1.01)))

    def test_accepts_native_numpy_reals(self):
        try:
            import numpy as np
        except ImportError:
            self.skipTest("requires NumPy from the audio worker runtime")
        value = reading(
            word(" NumPy", np.float32(1.25), np.float64(1.5), np.float16(0.75))
        )
        self.assertEqual(
            self.place(value),
            PlacedReading((PlacedWord(" NumPy", 100_003, 104_003, 0.75),), 0, 0),
        )
        self.assert_unproven(reading(word("boolean", np.bool_(True), 1.5)))

    def test_empty_text_with_empty_words_is_valid_at_the_duration_limit(self):
        value = reading(text=" \n")
        self.assertEqual(
            place_reading(value, start=7, end=960_007, keep_start=7, keep_end=960_007),
            PlacedReading((), 0, 0),
        )
        self.assert_unproven(reading(text="Words without timing"))

    def test_rejects_oversized_segments_word_counts_and_utf8_text(self):
        self.assert_unproven({"text": "", "segments": [{"words": []}] * 4097})
        self.assert_unproven(reading(*(word("a", 0, 0) for _ in range(4097))))
        self.assert_unproven(reading(word("é" * 2049, 1, 2)))
        self.assert_unproven(reading(text="é" * 65537))
        self.assert_unproven(
            reading(*(word(" " * 4095 + "a", 0, 0) for _ in range(33)), text="a")
        )
