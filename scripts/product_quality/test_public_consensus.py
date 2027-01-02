"""Public word comparison never supplies an automatic publication decision."""

from dataclasses import replace
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from product_quality import public_consensus as c
from product_quality.word_placement import PlacedWord


def placed(text, origin=0):
    return tuple(PlacedWord(word, origin + i * 1600, origin + (i + 1) * 1600, 0.99)
                 for i, word in enumerate(text.split()))


class WordComparisonTests(unittest.TestCase):
    draft = "An ordinary date on Friday."
    sample = placed("An ordinary gate on Friday.")

    def compare(self, *, draft=None, a=None, b=None, start=0, end=16_000):
        return c.compare_fields(draft or self.draft, a or self.sample, b or self.sample, start, end)

    def test_just_one_supported_word_preserves_the_draft_around_it(self):
        self.assertEqual(self.compare(draft="An   ordinary date on Friday."),
                         ("An   ordinary gate on Friday.", 1))
        self.assertEqual(self.compare(draft="An ordinary date, on Friday."),
                         ("An ordinary gate, on Friday.", 1))

    def test_one_bad_read_cannot_remove_a_previously_correct_word(self):
        draft = "we found that it is ready today"
        self.assertEqual(self.compare(draft=draft, a=placed(draft),
                                      b=placed("we found that is ready today")), (draft, 0))
        short = placed("we found that is ready today")
        self.assertEqual(self.compare(draft=draft, a=short, b=short), (draft, 0))

    def test_disagreements_missing_scores_and_word_placement(self):
        for other in (placed(self.draft), placed("An ordinary rate on Friday."),
                      placed("An ordinary gate on Saturday."), placed("An ordinary gate on Friday.", 801)):
            self.assertEqual(self.compare(b=other), (self.draft, 0))
        for index, score in ((0, 0.84), (1, None), (2, 0.949), (3, 0), (4, None)):
            weak = list(self.sample)
            weak[index] = replace(weak[index], probability=score)
            self.assertEqual(self.compare(a=tuple(weak)), (self.draft, 0))
        self.assertEqual(self.compare(start=1), (self.draft, 0))
        self.assertEqual(self.compare(end=7999), (self.draft, 0))

    def test_do_not_borrow_anchors_from_a_separate_occurrence(self):
        double = self.draft + " " + self.draft
        self.assertEqual(self.compare(draft=double), (double, 0))
        readings = self.sample + placed("An ordinary rate on Friday.", 8000)
        self.assertEqual(self.compare(b=readings), (self.draft, 0))
        self.assertEqual(self.compare(a=readings, b=readings, end=8000), ("An ordinary gate on Friday.", 1))

    def test_veto_shared_anchors_and_disjoint_short_word_times(self):
        draft = "first word date time site on Friday"
        fixture = placed("first word gate time page on Friday")
        self.assertEqual(self.compare(draft=draft, a=fixture, b=fixture), (draft, 0))
        early, late = list(self.sample), list(self.sample)
        early[2] = replace(early[2], start=3200, end=3500)
        late[2] = replace(late[2], start=3600, end=3900)
        self.assertEqual(self.compare(a=early, b=late), (self.draft, 0))

    def test_correlated_error_is_a_loss_even_if_readings_agree(self):
        # Two windows of the same model can agree and still be wrong.
        before = c.tokens(self.draft)
        proposed, changes = self.compare()
        self.assertEqual(changes, 1)
        scores = c.windows.paired_positions(c.windows.accuracy(before, before),
                                           c.windows.accuracy(before, c.tokens(proposed)))
        self.assertEqual(scores["definite_losses"], 1)

    def test_word_and_its_anchors_must_fit_their_own_window(self):
        row = {"text": self.draft,
               "excerpt": {"windows": [(0, 3100), (3200, 8000)], "lengths": [11, 15], "grant": 0}}
        coverage = c._draft_coverage(row, self.draft)
        self.assertEqual(c.compare_fields(self.draft, self.sample, self.sample, 0, 8000, coverage=coverage),
                         (self.draft, 0))
        row["excerpt"]["windows"][0] = (0, 3200)
        coverage = c._draft_coverage(row, self.draft)
        self.assertEqual(c.compare_fields(self.draft, self.sample, self.sample, 0, 8000, coverage=coverage),
                         ("An ordinary gate on Friday.", 1))
        with self.assertRaises(c.InputError):
            c._draft_coverage(row, "previously unobserved text")

    def test_tied_alignment_cannot_pass_with_more_errors_or_a_new_uncertain_match(self):
        reference = c.tokens("first word a b on Friday")
        saved = "first word a a on Friday"
        read = placed("first word b a on Friday")
        trial, changed = self.compare(draft=saved, a=read, b=read)
        self.assertEqual(changed, 1)
        result = c.measure(reference, [saved], [trial])
        self.assertEqual(result["before"]["errors"], 1)
        self.assertEqual(result["after"]["errors"], 2)
        self.assertEqual(result["definite_losses"], 0)
        self.assertGreater(result["lost_certain_matches"], 0)
        self.assertTrue(result["regressed"])

    def test_identical_window_is_never_a_second_vote(self):
        raw = {"text": "An ordinary gate on Friday.", "segments": [{"words": [
            {"word": " " + word.text, "start": word.start / 16000, "end": word.end / 16000,
             "probability": word.probability} for word in self.sample]}]}
        self.assertEqual(c.reconcile([(1, self.draft)], [(0, 16_000)], [(0, 16_000)], [raw], [raw]),
                         ([self.draft], 0))

    def test_shifted_window_can_only_credit_the_shared_samples(self):
        words = [self.draft, "other words"]
        raw = {"text": "An ordinary gate on Friday.", "segments": [{"words": [
            {"word": " " + word.text, "start": word.start / 16000, "end": word.end / 16000,
             "probability": word.probability} for word in self.sample]}]}
        windows = [(0, 16_000), (12_000, 28_000)]
        observations = [raw, raw]
        lines = list(enumerate(words, 1))
        self.assertEqual(c.reconcile(lines, windows, windows, observations, [raw]),
                         (["An ordinary gate on Friday.", "other words"], 1))
        self.assertEqual(c.reconcile(lines, [(1, 16_000), windows[1]], windows, observations, [raw]), (words, 0))
