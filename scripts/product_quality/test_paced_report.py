import base64
from dataclasses import replace
from contextlib import redirect_stderr, redirect_stdout
import hashlib
from io import StringIO
from itertools import product
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from paced_report import (
    DraftWindow, ExcerptLink, InputError, ObservedGrowth, ONSET_WINDOW_FRAMES, PRESENTATION_TEST, RATE, REPLAY_TEST,
    PacedReference, ReferenceClip, SavedRow, Span, display_gate, estimate_onset, evaluate, load_reference, main,
    first_text_timing, minimum_edit_matches, onset_timing,
    passage_texts, preview_openings, preview_timing,
    reconstruct_live, replay_records, review_reading, review_report, revised_growing_sentence, score_layers,
    unique_shared_word_run, verified_reading,
    validate_recordings, verify_linkage, verify_test_receipts, verify_xctest, wire,
)


def span(start, end, text):
    return {"start": start, "end": end, "text": text}


def snapshot(seen, *spans):
    return {"seenFrames": seen, "spans": list(spans)}


def encoded(obj):
    return base64.b64encode(json.dumps(obj).encode()).decode()


def pcm_windows(*amplitudes):
    return b"".join(struct.pack("<hh", amplitude, -amplitude) * (ONSET_WINDOW_FRAMES // 2)
                    for amplitude in amplitudes)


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


class PacedTimingTests(unittest.TestCase):
    def timing(self, clips, changes):
        observations = []
        reconstruct_live(changes, clips[-1].end, observations=observations)
        return preview_timing(preview_openings(clips, observations))

    def test_adjacent_clips_reject_a_shared_word_in_a_cross_boundary_span(self):
        clips = [
            ReferenceClip(10, 100, ("amber", "foxes", "sleep")),
            ReferenceClip(100, 200, ("amber", "owls", "gather")),
        ]
        report = self.timing(clips, [
            snapshot(1),
            snapshot(40, span(20, 35, "amber foxes sleep")),
            snapshot(110, span(45, 100, "amber owls gather")),
            snapshot(150, span(45, 140, "amber owls gather")),
            snapshot(170, span(140, 160, "amber owls gather")),
        ])
        first_word = report["opening_word_match"]
        phrase = report["unique_opening_phrase"]
        self.assertEqual(first_word["matched_clips"], 2)
        self.assertEqual(first_word["matched_seconds_p95_nearest_rank"], 70 / RATE)
        self.assertEqual(phrase["matched_clips"], 2)
        self.assertEqual(phrase["matched_seconds_p95_nearest_rank"], 70 / RATE)

    def test_one_sample_overlap_is_ambiguous_even_with_a_unique_phrase(self):
        clips = [
            ReferenceClip(10, 100, ("amber", "foxes", "sleep")),
            ReferenceClip(100, 200, ("amber", "owls", "gather")),
        ]
        report = self.timing(clips, [
            snapshot(1),
            snapshot(50, span(10, 40, "amber foxes sleep")),
            snapshot(120, span(55, 101, "foxes sleep amber owls gather")),
        ])
        first_word = report["opening_word_match"]
        phrase = report["unique_opening_phrase"]
        for result in (first_word, phrase):
            self.assertEqual(result["matched_clips"], 1)
            self.assertEqual(result["boundary_ambiguous_only_clips"], 1)
            self.assertEqual(result["missed_eligible_clips"], 0)
            self.assertEqual(result["matched_seconds_p50_nearest_rank"], 40 / RATE)

    def test_clipping_an_ambiguous_update_does_not_make_its_wording_attributable(self):
        clips = [
            ReferenceClip(10, 100, ("brass", "foxes", "sleep")),
            ReferenceClip(100, 200, ("violet", "birds", "travel")),
            ReferenceClip(200, 300, ("amber", "owls", "gather")),
        ]
        for crossing, clipped in (
            (span(80, 120, "violet birds travel"), span(100, 120, "violet birds travel")),
            (span(180, 220, "violet birds travel"), span(180, 200, "violet birds travel")),
        ):
            with self.subTest(crossing=crossing):
                report = self.timing(clips, [snapshot(1), snapshot(230, crossing), snapshot(240, clipped)])
                for key in ("opening_word_match", "unique_opening_phrase"):
                    result = report[key]
                    self.assertEqual(result["matched_clips"], 0)
                    self.assertEqual(result["boundary_ambiguous_only_clips"], 1)
                    self.assertEqual(result["missed_eligible_clips"], 2)

    def test_retained_and_growing_updates_do_not_move_earlier_text_to_a_new_clip(self):
        clips = [
            ReferenceClip(10, 100, ("brass", "foxes", "sleep")),
            ReferenceClip(100, 200, ("violet", "birds", "travel")),
        ]
        inherited = span(20, 80, "violet birds travel")
        changes = [
            snapshot(1),
            snapshot(90, inherited),
            snapshot(120, inherited, span(102, 110, "other")),
            snapshot(135, span(40, 121, "other violet birds travel")),
            snapshot(170, span(125, 159, "violet birds travel")),
        ]
        stale = self.timing(clips, changes[:-1])
        report = self.timing(clips, changes)
        for key in ("opening_word_match", "unique_opening_phrase"):
            self.assertEqual(stale[key]["matched_clips"], 0)
            self.assertEqual(stale[key]["boundary_ambiguous_only_clips"], 0)
            self.assertEqual(stale[key]["missed_eligible_clips"], 2)
            result = report[key]
            self.assertEqual(result["matched_clips"], 1)
            self.assertEqual(result["matched_seconds_p50_nearest_rank"], 70 / RATE)

    def test_ambiguous_matches_and_ineligible_openings_remain_separate(self):
        clips = [
            ReferenceClip(10, 50, ("amber", "owls", "gather", "amber")),
            ReferenceClip(50, 100, ("birch", "birds", "sing")),
            ReferenceClip(100, 150, ("birch", "birds", "sing")),
            ReferenceClip(150, 200, ("fern", "grows")),
        ]
        report = self.timing(clips, [
            snapshot(1),
            snapshot(151, span(120, 150, "birch birch")),
        ])
        first_word = report["opening_word_match"]
        phrase = report["unique_opening_phrase"]
        self.assertEqual(first_word["eligible_clips"], 3)
        self.assertEqual(first_word["ineligible_clips"], 1)
        self.assertEqual(first_word["missed_eligible_clips"], 3)
        self.assertEqual(phrase["eligible_clips"], 1)
        self.assertEqual(phrase["ineligible_clips"], 3)
        self.assertEqual(phrase["missed_eligible_clips"], 1)
        for result in (first_word, phrase):
            self.assertIsNone(result["matched_seconds_p50_nearest_rank"])
            self.assertIsNone(result["matched_seconds_p95_nearest_rank"])

    def test_phrase_repeated_across_a_different_join_is_ineligible(self):
        clips = [
            ReferenceClip(10, 50, ("old", "amber", "owls")),
            ReferenceClip(50, 100, ("gather", "at", "night")),
            ReferenceClip(100, 150, ("amber", "owls", "gather")),
        ]
        report = self.timing(clips, [
            snapshot(1),
            snapshot(121, span(101, 120, "amber owls gather")),
        ])
        self.assertEqual(report["opening_word_match"]["matched_clips"], 1)
        phrase = report["unique_opening_phrase"]
        self.assertEqual(phrase["eligible_clips"], 2)
        self.assertEqual(phrase["ineligible_clips"], 1)
        self.assertEqual(phrase["matched_clips"], 0)

    def test_two_second_fraction_includes_misses_and_uses_a_strict_cutoff(self):
        interval = 4 * RATE
        clips = [
            ReferenceClip(10, interval, ("amber", "owls", "gather")),
            ReferenceClip(interval, 2 * interval, ("birch", "birds", "sing")),
            ReferenceClip(2 * interval, 3 * interval, ("fern", "grows", "quickly")),
        ]
        report = self.timing(clips, [
            snapshot(1),
            snapshot(10 + RATE, span(100, RATE, "amber owls gather")),
            snapshot(interval + 2 * RATE, span(interval + 100, interval + RATE, "birch birds sing")),
        ])
        for key in ("opening_word_match", "unique_opening_phrase"):
            result = report[key]
            self.assertEqual(result["matched_seconds_p50_nearest_rank"], 1)
            self.assertEqual(result["matched_seconds_p95_nearest_rank"], 2)
            self.assertEqual(result["matched_fraction_of_eligible_clips"], 2 / 3)
            self.assertEqual(result["under_2_seconds_clips"], 1)
            self.assertEqual(result["under_2_seconds_fraction_of_eligible_clips"], 1 / 3)
            self.assertEqual(result["under_2_seconds_fraction_of_all_clips"], 1 / 3)


class PacedFirstTextTests(unittest.TestCase):
    def setUp(self):
        self.start = RATE
        words = ("green", "lanterns", "glimmer")
        pcm = pcm_windows(0, 0, 0, 1000, 1000, 1000)
        self.clip = ReferenceClip(self.start, self.start + RATE, words, estimate_onset(pcm))

    def report(self, *changes, clip=None):
        clip = self.clip if clip is None else clip
        observations = []
        reconstruct_live([snapshot(1), *changes], clip.end, observations=observations)
        return first_text_timing(preview_openings([clip], observations), observations)

    def test_earlier_lexical_text_has_its_own_band_and_later_rewrite_counts(self):
        start = self.start
        report = self.report(
            snapshot(start + 2400, span(start, start + 2000, "Violet ribbons flutter")),
            snapshot(start + 3800, span(start, start + 3400, "Green lanterns glimmer")),
        )
        self.assertEqual(report["clip_status_counts"], {"provisional_text": 1})
        self.assertEqual(report["provisional_seconds_p50_nearest_rank_band"], [0.07, 0.09])
        row = report["clips"][0]
        self.assertEqual(row["modelled_poll_latency_band_seconds"], (0.07, 0.09))
        for key in ("opening_word_match", "unique_opening_phrase"):
            self.assertEqual(row[key], "earlier_then_rewritten_match")
            self.assertEqual(report[key]["clip_relation_counts"], {"earlier_then_rewritten_match": 1})
        serialized = json.dumps(report).casefold()
        for word in ("violet", "ribbons", "flutter", *self.clip.words):
            self.assertNotIn(word, serialized)

    def test_disjoint_later_match_same_poll_and_unmatched_text_stay_distinct(self):
        start = self.start
        early = span(start, start + 1900, "Violet ribbons flutter")
        correct = span(start + 2000, start + 3000, "Green lanterns glimmer")
        for changes, expected in (
            ((snapshot(start + 2200, early),), "earlier_without_opening_match"),
            ((snapshot(start + 2200, early), snapshot(start + 3400, early, correct)), "earlier_then_matched"),
            ((snapshot(start + 2200, early),
              snapshot(start + 3400, span(start + 1, start + 3000, "Green lanterns glimmer"))),
             "opening_timing_unresolved"),
            ((snapshot(start + 3400, correct),), "same_poll"),
        ):
            with self.subTest(expected=expected):
                row = self.report(*changes)["clips"][0]
                self.assertEqual(row["opening_word_match"], expected)
                self.assertEqual(row["unique_opening_phrase"], expected)

    def test_growing_or_prepend_only_text_is_not_counted_as_correcting_earlier_words(self):
        start = self.start
        early = snapshot(start + 2200, span(start, start + 1900, "Violet ribbons flutter"))
        for text in ("Violet ribbons flutter green lanterns glimmer", "Green lanterns glimmer violet ribbons flutter"):
            with self.subTest(text=text):
                row = self.report(early, snapshot(start + 3400, span(start, start + 3000, text)))["clips"][0]
                self.assertEqual(row["opening_word_match"], "earlier_then_matched")
                self.assertEqual(row["unique_opening_phrase"], "earlier_then_matched")

    def test_missing_or_retreating_input_cannot_be_called_a_matching_rewrite(self):
        start = self.start
        marker = span(start - 1000, start - 500, "Marker")
        early = snapshot(start + 2200, marker, span(start, start + 1900, "Violet ribbons flutter"))
        final = snapshot(start + 3400, marker, span(start, start + 3000, "Green lanterns glimmer"))
        for middle in (
            snapshot(start + 2500, marker),
            snapshot(start + 2500, marker, span(start, start + 1700, "Violet ribbon")),
        ):
            with self.subTest(middle=middle):
                row = self.report(early, middle, final)["clips"][0]
                self.assertEqual(row["status"], "provisional_text")
                self.assertEqual(row["opening_word_match"], "opening_timing_unresolved")
                self.assertEqual(row["unique_opening_phrase"], "opening_timing_unresolved")

    def test_exclusions_withhold_timing_even_when_a_contained_match_follows(self):
        start = self.start
        text = "Violet ribbons flutter"
        later = snapshot(start + 4000, span(start, start + 3800, "Green lanterns glimmer"))
        for changes, clip, expected in (
            ((snapshot(start - 20, span(start - 400, start - 40, text)),), self.clip, "missed"),
            ((later,), replace(self.clip, onset=None), "onset_unresolved"),
            ((snapshot(start + 900, span(start, start + 800, text)), later), self.clip, "pre_existing"),
            ((snapshot(start + 2000, span(start, start + 960, text)), later), self.clip, "pre_onset_input"),
            ((snapshot(start + 2500, span(start, start + 1280, text)), later), self.clip, "onset_overlap"),
            ((snapshot(start + 1280, span(start, start + 1250, text)), later), self.clip, "onset_overlap"),
            ((snapshot(start + 2500, span(start, start + 2400, f"[{text}]")), later), self.clip, "wrapped_text"),
            ((snapshot(start + 2500, span(start - 1, start + 2400, text)), later),
             self.clip, "boundary_ambiguous"),
            ((snapshot(start + 2500, span(start, start + 2400, text),
                       span(start + 2400, start + 2500, "Some words")), later),
             self.clip, "simultaneous_ambiguous"),
        ):
            with self.subTest(expected=expected):
                report = self.report(*changes, clip=clip)
                self.assertEqual(report["clip_status_counts"], {expected: 1})
                self.assertIsNone(report["provisional_seconds_p95_nearest_rank_band"])
                self.assertIsNone(report["clips"][0]["modelled_poll_latency_band_seconds"])

    def test_pre_onset_carry_cannot_earn_timing_through_clipping_its_input(self):
        start = self.start
        carry = span(start - 400, start + 800, "Violet ribbons flutter")
        carried = snapshot(start + 900, carry)
        for candidate, expected in (
            (span(start + 700, start + 2000, "Violet ribbons flutter"), "overlapping_pre_onset_input"),
            (span(start + 800, start + 2000, "Green lanterns glimmer"), "provisional_text"),
        ):
            with self.subTest(expected=expected):
                report = self.report(carried, snapshot(start + 2500, candidate))
                self.assertEqual(report["clip_status_counts"], {expected: 1})


class PacedOnsetTests(unittest.TestCase):
    def setUp(self):
        self.start = RATE
        self.words = ("amber", "owls", "gather")
        self.text = " ".join(self.words)
        pcm = pcm_windows(0, 0, 0, 1000, 1000, 1000, *([0] * 14))
        self.clip = ReferenceClip(self.start, self.start + len(pcm) // 2, self.words, estimate_onset(pcm))

    def report(self, *changes, clip=None):
        clip = self.clip if clip is None else clip
        observations = []
        reconstruct_live([snapshot(1), *changes], clip.end, observations=observations)
        openings = preview_openings([clip], observations)
        return preview_timing(openings), onset_timing(openings)

    def test_estimate_rejects_malformed_sample_bytes_and_empty_or_short_energy(self):
        with self.assertRaisesRegex(InputError, "pcm_record"):
            estimate_onset(b"\xff")
        for pcm in (b"", pcm_windows(0, 1000, 1000), struct.pack("<h", 2000) * 10 * ONSET_WINDOW_FRAMES):
            with self.subTest(pcm_bytes=len(pcm)):
                result = estimate_onset(pcm)
                self.assertEqual(result.status, "unavailable_no_sustained_energy")
                self.assertEqual(result.threshold_starts, (None, None, None))
                self.assertIsNone(result.bounds)

    def test_sustained_weak_signal_counts_at_its_threshold_but_spikes_do_not(self):
        result = estimate_onset(pcm_windows(0, 2000, 0, 170, 170, 170, 0))
        self.assertEqual(result.threshold_starts, (3 * ONSET_WINDOW_FRAMES, None, None))
        self.assertEqual(result.status, "ambiguous_threshold_disagreement")
        self.assertIsNone(result.bounds)

    def test_reports_threshold_sensitivity_and_refuses_to_pick_the_later_candidate(self):
        estimate = estimate_onset(pcm_windows(0, 170, 170, 170, 0, 0, 0, 0, 1000, 1000, 1000))
        self.assertEqual(estimate.threshold_starts, tuple(index * ONSET_WINDOW_FRAMES for index in (1, 8, 8)))
        self.assertEqual(estimate.status, "ambiguous_threshold_disagreement")
        self.assertIsNone(estimate.bounds)
        self.assertEqual(estimate_onset(pcm_windows(1000, 1000, 1000, 0)).status, "ambiguous_clip_starts_active")

    def test_contained_match_reports_band_and_preserves_clip_boundary_timing(self):
        pcm = pcm_windows(0, 2000, 0, 0, 170, 170, 170, 450, 450, 450, 1050, 1050, 1050, *([0] * 7))
        clip = replace(self.clip, onset=estimate_onset(pcm))
        shown = span(self.start, self.start + 13 * ONSET_WINDOW_FRAMES, self.text)
        timing, onset = self.report(snapshot(self.start + RATE // 2, shown), clip=clip)
        row = onset["clips"][0]
        self.assertEqual(row["onset_status"], "estimated")
        self.assertEqual(row["onset_seconds_by_threshold"], [0.08, 0.14, 0.20])
        self.assertEqual(row["estimated_onset_band_seconds"], [0.08, 0.22])
        for criterion in ("opening_word_match", "unique_opening_phrase"):
            self.assertEqual(timing[criterion]["matched_seconds_p95_nearest_rank"], 0.50)
            self.assertEqual(row[criterion], {"status": "provisional_match",
                                              "modelled_poll_latency_band_seconds": (0.28, 0.42)})
            self.assertEqual(onset[criterion]["clip_status_counts"], {"provisional_match": 1})
            self.assertEqual(onset[criterion]["provisional_seconds_p50_nearest_rank_band"], [0.28, 0.42])
        self.assertNotIn(self.text, json.dumps(onset))

    def test_pre_existing_first_word_cannot_get_a_later_latency_by_growing(self):
        timing, onset = self.report(
            snapshot(self.start + 2 * ONSET_WINDOW_FRAMES,
                     span(self.start, self.start + 2 * ONSET_WINDOW_FRAMES, self.text)),
            snapshot(self.start + 9 * ONSET_WINDOW_FRAMES,
                     span(self.start, self.start + 8 * ONSET_WINDOW_FRAMES, self.text + " quietly")),
        )
        for criterion in ("opening_word_match", "unique_opening_phrase"):
            self.assertEqual(timing[criterion]["matched_clips"], 1)
            self.assertEqual(onset["clips"][0][criterion]["status"], "pre_existing")
            self.assertIsNone(onset[criterion]["provisional_seconds_p50_nearest_rank_band"])

    def test_reducing_a_repeated_opening_does_not_create_a_post_onset_match(self):
        later_end = self.start + 9 * ONSET_WINDOW_FRAMES
        for early_frames, status in (
            (2 * ONSET_WINDOW_FRAMES, "pre_existing"),
            (3 * ONSET_WINDOW_FRAMES + 1, "onset_overlap"),
        ):
            with self.subTest(status=status):
                early_end = self.start + early_frames
                timing, onset = self.report(
                    snapshot(early_end, span(self.start, early_end, f"{self.text} {self.text}")),
                    snapshot(later_end, span(self.start, later_end, self.text)),
                )
                for criterion in ("opening_word_match", "unique_opening_phrase"):
                    self.assertEqual(timing[criterion]["matched_seconds_p50_nearest_rank"], 0.18)
                    self.assertEqual(onset["clips"][0][criterion]["status"], status)
                    self.assertIsNone(onset[criterion]["provisional_seconds_p50_nearest_rank_band"])

    def test_delayed_poll_of_duplicate_never_counts_purely_pre_onset_input(self):
        initial_end = self.start + 2 * ONSET_WINDOW_FRAMES
        later_end = self.start + 10 * ONSET_WINDOW_FRAMES
        timing, onset = self.report(
            snapshot(self.start + 5 * ONSET_WINDOW_FRAMES, span(self.start, initial_end, f"{self.text} {self.text}")),
            snapshot(later_end, span(self.start, later_end, self.text)),
        )
        for criterion in ("opening_word_match", "unique_opening_phrase"):
            self.assertEqual(timing[criterion]["matched_seconds_p50_nearest_rank"], 0.2)
            self.assertEqual(onset["clips"][0][criterion]["status"], "pre_onset_input")
            self.assertIsNone(onset[criterion]["provisional_seconds_p50_nearest_rank_band"])

    def test_withholds_pre_onset_or_uncertain_input_and_uncertain_presentation(self):
        for end_frames, text, status in (
            (2 * ONSET_WINDOW_FRAMES, self.text, "pre_onset_input"),
            (3 * ONSET_WINDOW_FRAMES + 1, self.text, "onset_overlap"),
            (8 * ONSET_WINDOW_FRAMES, f"[{self.text}]", "presentation_uncertain"),
        ):
            with self.subTest(status=status):
                timing, onset = self.report(snapshot(self.start + 9 * ONSET_WINDOW_FRAMES,
                    span(self.start, self.start + end_frames, text)))
                self.assertEqual(timing["opening_word_match"]["matched_clips"], 1)
                self.assertEqual(onset["clips"][0]["opening_word_match"]["status"], status)
                self.assertIsNone(onset["opening_word_match"]["provisional_seconds_p95_nearest_rank_band"])

    def test_preserves_missing_and_ambiguous_attribution(self):
        silence = replace(self.clip, onset=estimate_onset(pcm_windows(*([0] * 20))))
        end = self.start + 8 * ONSET_WINDOW_FRAMES
        for changes, status, clip in (
            ((snapshot(end, span(self.start, end, "unrelated words")),), "missed", self.clip),
            ((snapshot(end, span(self.start - 1, end, self.text)),
              snapshot(end + 1, span(self.start, end, self.text))), "boundary_ambiguous", self.clip),
            ((snapshot(end, span(self.start, end, self.text)),), "onset_unresolved", silence),
            ((snapshot(end, span(self.start, end, self.text)),), "onset_unresolved", replace(self.clip, onset=None)),
        ):
            with self.subTest(status=status):
                _, onset = self.report(*changes, clip=clip)
                for criterion in ("opening_word_match", "unique_opening_phrase"):
                    self.assertEqual(onset[criterion]["clip_status_counts"], {status: 1})
                    self.assertIsNone(onset[criterion]["provisional_seconds_p50_nearest_rank_band"])


class PacedReceiptTests(unittest.TestCase):
    def test_disputed_tail_requires_live_growth_and_both_playable_rows(self):
        short = "We found the bright turquoise bicycle beside the tree."
        final = "We found the bright turquoise bicycles beside the tree today."
        snapshots = [snapshot(1), snapshot(40, span(25, 40, short)), snapshot(50, span(25, 50, final))]
        transitions = ObservedGrowth()
        reconstruct_live(snapshots, 90, growth=transitions)
        original = "Earlier. " + short
        head = DraftWindow(0, 7, ("Earlier.",), 15, "Earlier.")
        tail = DraftWindow(25, 7, tuple(short.split()), 40, short)
        longer = DraftWindow(25, 7, tuple(final.split()), 50, final)
        saved = {1: SavedRow(original, (head, tail), (0, 60)), 2: SavedRow(final, (longer,), (20, 90))}
        row = {"rowID": 1, "text": "Earlier.", "live": False, "originalRecordingWording": original,
               "earlierDraftFragment": short, "earlierDraftReadings": ["bicycle"], "alternatives": []}
        later = {"rowID": 2, "text": final, "live": False, "alternatives": []}
        shown = [row, later]
        reading = passage_texts(shown, saved, {}, live_allowed=False, growth=transitions)
        self.assertEqual(reading.texts, ["Earlier.", final])
        self.assertEqual(reading.disclosed_fragments, 1)
        for passages, sources, proof, category in (
            (shown, saved, None, "draft_growth_not_observed"),
            ([row], saved, transitions, "draft_growth_not_visible"),
            ([{**row, "earlierDraftReadings": []}, later], saved, transitions, "draft_growth_hidden_difference"),
            ([{**row, "earlierDraftReadings": ["bicycles"]}, later], saved, transitions, "draft_growth_hidden_difference"),
            ([later], saved, transitions, "draft_growth_missing_opening"),
            ([later, row], saved, transitions, "draft_growth_not_visible"),
            ([{**row, "earlierDraftFragment": short[:-1]}, later], saved, transitions, "draft_growth_disclosure"),
            (shown, {**saved, 3: saved[2]}, transitions, "draft_growth_ambiguous"),
            (shown, {**saved, 1: replace(saved[1], file_range=(0, 45))}, transitions, "draft_growth_range"),
            (shown, {**saved, 2: replace(saved[2], windows=(replace(longer, grant=8),))},
             transitions, "draft_growth_range"),
            (shown, {**saved, 2: replace(saved[2], windows=(replace(longer, end=49),))},
             transitions, "draft_growth_not_observed"),
        ):
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                passage_texts(passages, sources, {}, live_allowed=False, growth=proof)
        with self.assertRaisesRegex(InputError, "draft_growth_source"):
            passage_texts(shown, saved, {}, live_allowed=False, growth=transitions, legacy_unlinked=True)
        with self.assertRaisesRegex(InputError, "draft_growth_not_visible"):
            impostor = {**later, "live": True, "trace": "unrelated"}
            passage_texts([row, impostor], saved, {"unrelated": final}, live_allowed=True, growth=transitions)
        unrelated = "There was a bag of lemons waiting by the door."
        changed = replace(longer, raw=unrelated, words=tuple(unrelated.split()))
        unrelated_growth = ObservedGrowth()
        reconstruct_live([*snapshots[:2], snapshot(50, span(25, 50, unrelated))], 90, growth=unrelated_growth)
        with self.assertRaisesRegex(InputError, "draft_growth_changed_words"):
            passage_texts([row, {**later, "text": unrelated}],
                          {**saved, 2: SavedRow(unrelated, (changed,), (20, 90))}, {},
                          live_allowed=False, growth=unrelated_growth)
        indirect = ObservedGrowth()
        reconstruct_live([*snapshots[:2], snapshot(45, span(25, 45, "Intermediate.")), snapshots[-1]],
                         90, growth=indirect)
        with self.assertRaisesRegex(InputError, "draft_growth_not_observed"):
            passage_texts(shown, saved, {}, live_allowed=False, growth=indirect)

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
            ([line for line in self.lines if not line.startswith("PACED_DELAY_NS ")], "replay_receipt_count"),
            (self.lines + ["PACED_DELAY_NS 0"], "replay_receipt_count"),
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


class PacedPrefixReceiptTests(unittest.TestCase):
    def setUp(self):
        self.earlier = "They found the bronze telescope behind an old shield."
        self.longer = "Behind the bronze telescope on Friday."
        self.original = "Opening. " + self.earlier
        self.old = Span(130_000, 155_000, self.earlier)
        self.new = Span(130_000, 180_000, self.longer)
        self.limit = 240_000
        self.rows = [
            self.recording(1, 0, 160_000, ("Opening.", self.earlier),
                           [[100, 2_000], [self.old.start, self.old.end]], {"lastInput": 0}),
            self.recording(2, 80_000, self.limit, (self.longer,),
                           [[self.new.start, self.new.end]], {"lastInput": 1, "extendsInput": 0}),
        ]
        self.saved = [Span(100, self.old.end, self.original), self.new]
        self.shown = [
            {"rowID": 1, "text": "Opening.", "live": False, "originalRecordingWording": self.original,
             "earlierDraftFragment": self.earlier, "earlierDraftReadings": [self.earlier], "alternatives": []},
            {"rowID": 2, "text": self.longer, "live": False, "alternatives": []},
        ]

    def recording(self, row_id, start, end, parts, windows, link):
        return {
            "id": row_id, "text": " ".join(parts), "startTime": 10, "endTime": 20, "createdAt": 20,
            "path": f"audio/fixture-{row_id}.m4a", "status": "pending",
            "qualityFlags": "windowed_recording_excerpt_v1",
            "original": {
                "recordingGeneration": "generation", "continuityID": "continuity", "startSample": start,
                "sampleCount": end - start, "sampleRate": RATE, "approximateOrigin": 10,
            },
            "excerpt": {
                "samples": [windows[0][0], windows[-1][1]], "windows": windows,
                "lengths": [len(part.encode()) for part in parts], "grant": 7, "link": link,
            },
        }

    def growth(self, *spans):
        transitions = ObservedGrowth()
        changes = [snapshot(1)]
        for index, observed in enumerate(spans):
            current = [span(2, 3, f"Independent word {index}")]
            if observed is not None:
                current.append(span(observed.start, observed.end, observed.text))
            changes.append(snapshot(200_000 + index, *current))
        reconstruct_live(changes, self.limit, growth=transitions)
        return transitions

    def test_prefix_proof_accepts_full_earlier_fragment_with_fewer_words_in_longer_input(self):
        _, saved, _ = validate_recordings(self.rows, self.saved, self.limit)
        self.assertEqual(saved[1].link, ExcerptLink(0))
        self.assertEqual(saved[2].link, ExcerptLink(1, 0))
        reading = passage_texts(self.shown, saved, {}, live_allowed=False, growth=self.growth(self.old, self.new))
        self.assertEqual(reading.texts, ["Opening.", self.longer])
        self.assertEqual(reading.disclosed_fragments, 1)
        self.assertEqual(reading.pcm_prefix_fragments, 1)

    def test_prefix_disclosure_rejects_wrong_missing_or_reversed_proof(self):
        _, saved, _ = validate_recordings(self.rows, self.saved, self.limit)
        growth = self.growth(self.old, self.new)
        unrelated = DraftWindow(2_001, 7, ("Unrelated.",), 4_000, "Unrelated.")
        for sources, observed, category in (
            ({**saved, 1: replace(saved[1], link=None)}, growth, "draft_growth_excerpt_link"),
            ({**saved, 2: replace(saved[2], link=ExcerptLink(1))}, growth, "draft_growth_excerpt_link"),
            ({**saved, 2: replace(saved[2], link=ExcerptLink(1, 2))}, growth, "draft_growth_excerpt_link"),
            ({1: replace(saved[1], link=saved[2].link), 2: replace(saved[2], link=saved[1].link)},
             growth, "draft_growth_excerpt_link"),
            ({**saved, 3: SavedRow("Unrelated.", (unrelated,), link=ExcerptLink(0))},
             growth, "draft_growth_excerpt_link"),
            ({**saved, 3: SavedRow("Unrelated.", (unrelated,), link=ExcerptLink(2, 0))},
             growth, "draft_growth_excerpt_link"),
            ({**saved, 1: replace(saved[1], file_range=(0, 159_999))}, growth, "draft_growth_range"),
            ({**saved, 2: replace(saved[2], path=saved[1].path)}, growth, "draft_growth_range"),
            ({**saved, 2: replace(saved[2], windows=(replace(saved[2].windows[0], grant=8),))},
             growth, "draft_growth_range"),
            (saved, self.growth(self.new, self.old), "draft_growth_not_observed"),
            ({**saved, 3: saved[2]}, growth, "draft_growth_ambiguous"),
        ):
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                passage_texts(self.shown, sources, {}, live_allowed=False, growth=observed)
        with self.assertRaisesRegex(InputError, "draft_growth_not_visible"):
            passage_texts(self.shown[:1], saved, {}, live_allowed=False, growth=growth)

    def test_prefix_growth_uses_only_unbroken_chronological_chains(self):
        _, saved, _ = validate_recordings(self.rows, self.saved, self.limit)
        middle = Span(self.old.start, 165_000, "An intermediate reading.")
        growth = self.growth(self.old, self.old, middle, middle, self.new)
        self.assertNotIn((self.old, self.new), growth.direct)
        reading = passage_texts(self.shown, saved, {}, live_allowed=False, growth=growth)
        self.assertEqual(reading.pcm_prefix_fragments, 1)
        for sequence in (
            (self.old, middle, None, middle, self.new),
            (self.old, middle, replace(middle, text="A revised intermediate."), middle, self.new),
            (self.old, middle, replace(middle, end=160_000), middle, self.new),
            (self.old, middle, replace(self.new, text="An unrelated final reading.")),
        ):
            with self.subTest(sequence=sequence), self.assertRaisesRegex(InputError, "draft_growth_not_observed"):
                passage_texts(self.shown, saved, {}, live_allowed=False, growth=self.growth(*sequence))

    def test_prefix_requires_both_saved_rows_to_be_eligible_original_recordings(self):
        growth = self.growth(self.old, self.new)
        for changes in (
            {"path": None}, {"path": "/audio/fixture.m4a"}, {"path": "audio/../fixture.m4a"},
            {"path": "audio//fixture.m4a"}, {"path": "audio/fixture.wav"}, {"path": "audio/a\\fixture.m4a"},
            {"path": "audio/a\0fixture.m4a"},
            {"path": "audio/2026/12/30/batch_9223372036854775808_microphone_"
                     "00000000-0000-0000-0000-000000000001_recovery.wav"},
            {"qualityFlags": None}, {"qualityFlags": "native_first_pass_pending_v1"},
            {"qualityFlags": "windowed_recording_excerpt_v1,word_review_v2"},
            {"qualityFlags": "windowed_excerpt_without_full_text_v1,local_spelling_v1"},
            {"startTime": 21}, {"endTime": False},
        ):
            for index in range(2):
                rows = list(self.rows)
                rows[index] = {**rows[index], **changes}
                _, saved, _ = validate_recordings(rows, self.saved, self.limit)
                with self.subTest(changes=changes, index=index), self.assertRaisesRegex(
                    InputError, "draft_growth_excerpt_eligibility"
                ):
                    passage_texts(self.shown, saved, {}, live_allowed=False, growth=growth)
        other = {**self.rows[1],
                 "path": "audio/2026/12/30/batch_1_microphone_00000000-0000-0000-0000-000000000001_recovery.wav",
                 "qualityFlags": "windowed_excerpt_without_full_text_v1,word_review_v2"}
        _, saved, _ = validate_recordings([self.rows[0], other], self.saved, self.limit)
        self.assertEqual(passage_texts(self.shown, saved, {}, live_allowed=False, growth=growth).pcm_prefix_fragments, 1)

    def test_prefix_disclosure_requires_a_unique_exact_shared_word_run(self):
        _, saved, _ = validate_recordings(self.rows, self.saved, self.limit)
        for earlier, longer in (
            (self.earlier, "They found a bronze tool on Friday."),
            (self.earlier, "Behind the bronze telescope, on Friday."),
            (self.earlier, "Behind the Bronze telescope on Friday."),
            ("They found the old red box behind the wall.", "Past the old red box and onwards."),
            ("They found the bronze telescope and the bronze telescope again.", self.longer),
            (self.earlier, self.earlier + " Then we went home."),
            (self.earlier, "They found the bronze telescope behind an old shield, nearby."),
            (self.earlier + " " + "a" * 256, self.longer),
            (self.earlier, self.longer + " " + "a" * 512),
        ):
            original = "Opening. " + earlier
            sources = {
                1: replace(saved[1], text=original, windows=(saved[1].windows[0],
                           replace(saved[1].windows[-1], words=tuple(earlier.split()), raw=earlier))),
                2: replace(saved[2], text=longer, windows=(
                           replace(saved[2].windows[0], words=tuple(longer.split()), raw=longer),)),
            }
            shown = [
                {**self.shown[0], "originalRecordingWording": original,
                 "earlierDraftFragment": earlier, "earlierDraftReadings": [earlier]},
                {**self.shown[1], "text": longer},
            ]
            growth = self.growth(replace(self.old, text=earlier), replace(self.new, text=longer))
            with self.subTest(earlier=earlier, longer=longer), self.assertRaisesRegex(
                InputError, "draft_growth_changed_words"
            ):
                passage_texts(shown, sources, {}, live_allowed=False, growth=growth)

    def test_short_prefix_discloses_complete_earlier_clause_with_both_rows(self):
        cases = (
            ("Switch calls the rainbow.", "which caused the rainbow. She had to learn a new discipline.", True),
            ("Weather altered the signal.", "whether alters the signal. She waited outside.", True),
            ("Weather altered the signal.", "whether alters the signal? She waited outside.", False),
            ("Weather altered the signal.", "whether alters the signal along the way.", False),
            ("Weather altered the signal.", "whether alters the signal. She also heard the signal.", False),
            ("Weather altered the signal.", "whether alters the signal. Yes.", False),
            ("Weather altered the bell.", "whether alters the bell. She waited outside.", False),
            ("Weather altered the signal.", "People heard the signal. She waited outside.", False),
            ("Weather would the signal.", "whether wound the signal. She waited outside.", False),
            ("Weather right the signal.", "whether rights the signal. She waited outside.", False),
            ("Weather leftward the signal.", "whether leftwards the signal. She waited outside.", False),
            ("Weather stops the signal.", "whether steps the signal. She waited outside.", False),
            ("Weather\x1caltered the signal.", "whether alters the signal. She waited outside.", False),
            ("Weather north the signal.", "whether norths the signal. She waited outside.", False),
            ("Weather northeast the signal.", "whether northwest the signal. She waited outside.", False),
            ("Weather pound the signal.", "whether pounds the signal. She waited outside.", False),
            ("Weather Sarah the signal.", "whether Sara the signal. She waited outside.", False),
            ("Weather +pole the signal.", "whether poles the signal. She waited outside.", False),
            ("Weather never the signal.", "whether newer the signal. She waited outside.", False),
            ("Weather four the signal.", "whether flour the signal. She waited outside.", False),
            ("Weather altered the signal.", "whether alters the signal.", False),
            ("Weather altered the signal.", "whether alters the signal. She heard the signal?", False),
            ("Marian altered the signal.", "Marion alters the signal. She waited outside.", False),
            ("Weather 4pole the signal.", "whether poles the signal. She waited outside.", False),
        )
        for old, new, allowed in cases:
            with self.subTest(old=old, new=new):
                original = "Opening. " + old
                old_span = replace(self.old, text=old)
                new_span = replace(self.new, text=new)
                rows = [
                    self.recording(1, 0, 160_000, ("Opening.", old),
                                   [[100, 2_000], [old_span.start, old_span.end]], {"lastInput": 0}),
                    self.recording(2, 80_000, self.limit, (new,),
                                   [[new_span.start, new_span.end]], {"lastInput": 1, "extendsInput": 0}),
                ]
                _, saved, _ = validate_recordings(rows, [replace(self.saved[0], text=original), new_span], self.limit)
                shown = [
                    {**self.shown[0], "originalRecordingWording": original,
                     "earlierDraftFragment": old, "earlierDraftReadings": [old]},
                    {**self.shown[1], "text": new},
                ]
                growth = self.growth(old_span, new_span)
                if not allowed:
                    with self.assertRaisesRegex(InputError, "draft_growth_changed_words"):
                        passage_texts(shown, saved, {}, live_allowed=False, growth=growth)
                    continue
                reading = passage_texts(shown, saved, {}, live_allowed=False, growth=growth)
                self.assertEqual(reading.texts, ["Opening.", new])
                self.assertEqual(reading.pcm_prefix_fragments, 1)
                for sources in ({**saved, 2: replace(saved[2], link=None)},
                                {**saved, 3: SavedRow("Unrelated.", (), link=ExcerptLink(2, 0))}):
                    with self.assertRaisesRegex(InputError, "draft_growth_excerpt_link"):
                        passage_texts(shown, sources, {}, live_allowed=False, growth=growth)
                with self.assertRaisesRegex(InputError, "draft_growth_not_visible"):
                    passage_texts(shown[:1], saved, {}, live_allowed=False, growth=growth)

    def growing_sentence_receipt(self, earlier, later, *, old_duration=24_000, new_duration=48_000):
        original = "Opening. " + earlier
        old = replace(self.old, end=self.old.start + old_duration, text=earlier)
        new = replace(self.new, end=self.new.start + new_duration, text=later)
        rows = [
            self.recording(1, 0, 160_000, ("Opening.", earlier),
                           [[100, 2_000], [old.start, old.end]], {"lastInput": 0}),
            self.recording(2, 80_000, self.limit, (later,),
                           [[new.start, new.end]], {"lastInput": 1, "extendsInput": 0}),
        ]
        _, saved, _ = validate_recordings(rows, [Span(100, old.end, original), new], self.limit)
        shown = [
            {**self.shown[0], "originalRecordingWording": original,
             "earlierDraftFragment": earlier, "earlierDraftReadings": [earlier]},
            {**self.shown[1], "text": later},
        ]
        return shown, saved, self.growth(old, new)

    def test_growing_sentence_discloses_the_full_edit_with_both_recordings(self):
        for earlier, later in (
            ("Look, this pale tree is brighter.", "Look, this paler tree as brightest among the branches. Leaves stir."),
            ("Well the map is a plan.", "Well they map as a plant takes root nearby. The plant spreads."),
            ("Well the map is a plan.", "Well they map as a plan takes root nearby."),
        ):
            with self.subTest(earlier=earlier):
                shown, saved, growth = self.growing_sentence_receipt(earlier, later)
                reading = passage_texts(shown, saved, {}, live_allowed=False, growth=growth)
                self.assertEqual(reading.texts, ["Opening.", later])
                self.assertEqual(reading.disclosed_fragments, 1)
                self.assertEqual(reading.pcm_prefix_fragments, 1)
                partial = {**shown[0], "earlierDraftReadings": [earlier.split()[-1]]}
                for passages, sources, observed, category in (
                    (shown, saved, None, "draft_growth_not_observed"),
                    (shown, {**saved, 2: replace(saved[2], link=None)}, growth, "draft_growth_excerpt_link"),
                    (shown[:1], saved, growth, "draft_growth_not_visible"),
                    ([partial, shown[1]], saved, growth, "draft_growth_range"),
                ):
                    with self.assertRaisesRegex(InputError, category):
                        passage_texts(passages, sources, {}, live_allowed=False, growth=observed)

    def test_growing_sentence_rejects_ambiguous_or_unbounded_edits(self):
        earlier = "Well, the map is a plan."
        later = "Well, they map as a plant takes root nearby."
        for old, new, timing in (
            (earlier, later, {"old_duration": 24_001, "new_duration": 48_002}),
            (earlier, later, {"new_duration": 47_999}),
            (earlier.replace(" a ", " "), later.replace(" a ", " "), {}),
            (earlier, "Well, they map as a plant nearby.", {}),
            (earlier, later + " " + " ".join(["quietly"] * 24), {}),
            (earlier, later.replace("Well,", "Well"), {}),
            (earlier, later.replace("Well,", "well,"), {}),
            (earlier.replace("Well", "Yes"), later.replace("Well", "Yes"), {}),
            (earlier.replace("plan.", "plan?"), later, {}),
            (earlier, later.replace(" map ", " Map "), {}),
            (earlier, later.replace(" map ", "  map "), {}),
            (earlier, later.replace(" map ", "\x1cmap "), {}),
            (earlier, later.replace(" plant ", " p1ant "), {}),
            (earlier, later.replace(" plant ", " +plant "), {}),
            (earlier, later.replace(" plant ", " plane!? "), {}),
            (earlier, later.replace(" plant ", " plankton "), {}),
            (earlier, later.replace(" plant ", " stream "), {}),
            (earlier.replace("the", "locks"), later.replace("they", "looks"), {}),
            (earlier.replace("the", "brake"), later.replace("they", "brave"), {}),
            (earlier, later.replace("they", "too"), {}),
            (earlier.replace("plan", "paid"), later.replace("plant", "pair"), {}),
            (earlier.replace("plan", "paids"), later.replace("plant", "pairs"), {}),
            ("Well, the map is a plan near reeds.", "Well, they map as a plan nears reed beds.", {}),
            (earlier, later.replace(" a plant ", " at plant "), {}),
            (earlier, later.replace("they map as a plant", "the map as ago plant"), {}),
            (earlier, later.replace(" map ", " mat "), {}),
            (earlier, later.replace("they map", "the mat"), {}),
            (earlier, later + " They trace a map.", {}),
            (earlier, later + " Well, it spreads.", {}),
            (earlier.replace(" a ", " map "), later.replace(" a ", " map "), {}),
        ):
            with self.subTest(old=old, new=new, timing=timing):
                shown, saved, growth = self.growing_sentence_receipt(old, new, **timing)
                with self.assertRaisesRegex(InputError, "draft_growth_changed_words"):
                    passage_texts(shown, saved, {}, live_allowed=False, growth=growth)

    def test_growing_sentence_cannot_credit_isolated_late_changes(self):
        for earlier, later, legacy_matches in (
            ("Look, the red fox saw llama.", "Look, the red fox saw lllama near camp.", False),
            ("Look, bright robins quietly train gently amidst hazel garden flowers.",
             "Look, bright robins quietly traain gently amidst hazel garden flowers bloom nearby.", False),
            ("Look, bold stars glow is a plan.", "Look, bold stars glow as a plant takes root nearby.", True),
        ):
            with self.subTest(earlier=earlier):
                shown, saved, growth = self.growing_sentence_receipt(earlier, later, old_duration=12_000,
                                                                    new_duration=24_000)
                old_window = saved[1].windows[-1]
                new_window = saved[2].windows[0]
                self.assertFalse(revised_growing_sentence(old_window, new_window))
                self.assertEqual(unique_shared_word_run(old_window.words, new_window.words,
                                                        old_raw=earlier, new_raw=later), legacy_matches)
                if legacy_matches:
                    reading = passage_texts(shown, saved, {}, live_allowed=False, growth=growth)
                    self.assertEqual(reading.texts, ["Opening.", later])
                else:
                    with self.assertRaisesRegex(InputError, "draft_growth_changed_words"):
                        passage_texts(shown, saved, {}, live_allowed=False, growth=growth)

    def test_prefix_aliases_are_bounded_well_formed_and_require_digest_linkage(self):
        for link, category in (
            (None, "receipt_fields"),
            ({"lastInput": "12067f3c-e6a2-45b7-a348-1b8d95cf08b0"}, "receipt_integer"),
            ({"lastInput": True}, "receipt_integer"),
            ({"lastInput": -1}, "receipt_integer"),
            ({"lastInput": 32}, "receipt_integer"),
            ({"lastInput": 1, "extendsInput": None}, "receipt_integer"),
            ({"lastInput": 1, "extendsInput": 1}, "excerpt_link_aliases"),
            ({"lastInput": 2, "extendsInput": 0}, "excerpt_link_aliases"),
        ):
            row = {**self.rows[1], "excerpt": {**self.rows[1]["excerpt"], "link": link}}
            with self.subTest(link=link), self.assertRaisesRegex(InputError, category):
                validate_recordings([self.rows[0], row], self.saved, self.limit)
        with self.assertRaisesRegex(InputError, "excerpt_link_unbound"):
            validate_recordings(self.rows, self.saved, self.limit, legacy_unlinked=True)
        without_links = [{**row, "excerpt": {k: v for k, v in row["excerpt"].items() if k != "link"}}
                         for row in self.rows]
        _, saved, _ = validate_recordings(without_links, self.saved, self.limit, legacy_unlinked=True)
        self.assertIsNone(saved[2].link)
        with self.assertRaisesRegex(InputError, "draft_growth_source"):
            passage_texts(self.shown, saved, {}, live_allowed=False, legacy_unlinked=True,
                          growth=self.growth(self.old, self.new))
        wrong_clock = {**self.rows[1], "original": {**self.rows[1]["original"], "continuityID": "different"}}
        with self.assertRaisesRegex(InputError, "recording_clock"):
            validate_recordings([self.rows[0], wrong_clock], self.saved, self.limit)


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
            # The paced test now links Conversation directly. Older receipts
            # used AppTests. Both start and finish must name the same target.
            modern = test_envelope(("RetraceTests", *REPLAY_TEST[1:]))
            replay.write_text("\n".join(modern) + "\n")
            verify_test_receipts("verified", replay, presentation)
            for bad in ("OtherTests", "AppTests"):
                replay.write_text("\n".join(line.replace("RetraceTests.", bad + ".")
                                            if "passed (" in line else line for line in modern) + "\n")
                with self.assertRaisesRegex(InputError, "xctest_result"):
                    verify_test_receipts("verified", replay, presentation)


class PacedAutomaticReviewTests(unittest.TestCase):
    def setUp(self):
        self.reference = ["one", "two", "three", "two"]
        self.reference_set = "vctk-24"
        self.pcm_sha256 = "a" * 64
        self.draft = "one two three two"
        self.saved = span(2, 20, self.draft)
        self.paced = [f"PACED_PUBLIC {encoded(value)}" for value in (
            snapshot(1), snapshot(30, self.saved),
        )]
        self.digest = hashlib.sha256(("\n".join(self.paced) + "\n").encode()).hexdigest()
        self.paced.append(f"PACED_SEQUENCE 2 {self.digest}")
        self.paced.extend((
            'PACED_METRICS {"submittedResults":1,"inferenceCompleted":1,"inferenceStarted":1}',
            "PACED_DELAY_NS 123", "PACED_ROWS 1 PENDING 1", "PACED_SAVED " + encoded(self.saved),
            "PACED_PROOF indexed=1 verified=1 recovery=1 covered=50",
        ))
        origin = {"recordingGeneration": "generation", "continuityID": "continuity",
                  "startSample": 0, "sampleCount": 50, "sampleRate": 16_000, "approximateOrigin": 0}
        self.input = {
            "spacing": "adjacent", "sequenceSHA256": self.digest, "maxFeedDelayNanos": 123,
            "storeID": "public-fixture", "start": 0,
            "end": 2 + 50 / 16_000,
            "rows": [{"id": 98, "text": self.draft, "startTime": 0, "endTime": 50 / 16_000, "createdAt": 1,
                      "path": "public-example", "status": "pending", "original": origin,
                      "excerpt": {"samples": [2, 20], "windows": [[2, 20]], "lengths": [len(self.draft)],
                                  "grant": 0}}],
            "preview": [{"span": self.saved, "source": origin, "final": True}],
        }
        history = [{"rowID": 98, "text": self.draft, "live": False, "alternatives": []}]
        self.view = {
            "spacing": "adjacent", "history": history, "liveAndHistory": history,
            "recordings": [{"rowID": 98, "fileSamples": [0, 50], "recognisedWindows": [[2, 20]]}],
            "unverifiedOverlapCandidates": [],
        }
        self.first = ("PUBLIC_REVIEW stage=first status=complete pending_before=1 pending_after=0 "
                      "recovery_recordings=1 small_readings=1 small_errors=0")
        self.processed = "PUBLIC_REVIEW stage=processed first_pass=1 quality_checked=0 context_checked=0 retained_excerpts=1"
        self.reviewed = "PUBLIC_REVIEW stage=reviewed first_pass=0 quality_checked=1 context_checked=1 retained_excerpts=0"
        self.turn = ("PUBLIC_REVIEW stage=automatic turn=1 turbo_unprompted=1 turbo_contextual=1 turbo_errors=0 "
                     "ready=true quality_remaining=exhausted context_remaining=exhausted")
        self.ending = "PUBLIC_REVIEW stage=automatic status=exhausted"
        self.receipts = [self.reading("draft"), self.first, self.processed, self.reading("processed"),
                         self.turn, self.ending, self.reviewed,
                         self.reading("reviewed", entries=[{"id": 99, "text": "one three two", "pass": 3}])]

    def reading(self, stage, **overrides):
        fields = {"sequence": self.digest, "stage": stage, "recordings": 1, "indexed": 1,
                  "checkedAnchors": 1, "overlapsToVerify": 0,
                  "lines": overrides.pop("entries", [{"id": 98, "text": self.draft, "pass": 1}]),
                  **overrides}
        return "PUBLIC_REVIEW_READING " + encoded(fields)

    def verified(self, reading, **overrides):
        payload = wire(reading.removeprefix("PUBLIC_REVIEW_READING "))
        return "PUBLIC_REVIEW_VERIFIED " + encoded({**payload, "verifiedPairs": 0, "proofs": [], **overrides})

    def evidence(self, reading, *, rows=(), candidates=(), tails=()):
        payload = wire(reading.removeprefix("PUBLIC_REVIEW_READING "))
        return "PUBLIC_REVIEW_EVIDENCE " + encoded({
            "sequence": payload["sequence"], "stage": payload["stage"],
            "rows": rows, "candidates": candidates, "tails": tails,
        })

    def with_verified(self):
        return [receipt for line in self.receipts for receipt in (
            [line, self.evidence(line), self.verified(line)] if line.startswith("PUBLIC_REVIEW_READING ") else [line]
        )]

    def with_first_pages(self, receipts):
        return [receipt for line in receipts for receipt in (
            [line.replace("PUBLIC_REVIEW_VERIFIED ", "PUBLIC_REVIEW_FIRST_PAGE ", 1), line]
            if line.startswith("PUBLIC_REVIEW_VERIFIED ") else [line]
        )]

    def evaluate(self, receipts, *, legacy=False, with_envelopes=True, before_handoff=False,
                 modern=True, cli=False, feed_delay=None, require_first_pages=False, match_observer=None):
        if feed_delay is None:
            feed_delay = str(self.input.get("maxFeedDelayNanos", 123))
        paced = [f"PACED_DELAY_NS {feed_delay}" if line.startswith("PACED_DELAY_NS ") else line
                 for line in self.paced]
        handoff = self.input.copy()
        view = self.view.copy()
        if legacy:
            paced.pop(2)
            handoff.pop("sequenceSHA256")
            handoff.pop("maxFeedDelayNanos", None)
        else:
            view["inputSHA256"] = hashlib.sha256(json.dumps(handoff).encode()).hexdigest()
        handoff_line = "PACED_PRESENTATION_INPUT " + encoded(handoff)
        tail = [*receipts, handoff_line] if before_handoff else [handoff_line, *receipts]
        with TemporaryDirectory() as folder:
            replay, presentation, replay_err, view_err = (Path(folder) / name for name in (
                "replay", "presentation", "replay.err", "presentation.err",
            ))
            replay.write_text("\n".join(paced + tail) + "\n")
            presentation.write_text("PACED_PRESENTATION " + encoded(view) + "\n")
            kwargs = {}
            if with_envelopes:
                test = ("RetraceTests", *REPLAY_TEST[1:]) if modern else REPLAY_TEST
                replay_err.write_text("\n".join(test_envelope(test)) + "\n")
                view_err.write_text("\n".join(test_envelope(PRESENTATION_TEST)) + "\n")
                kwargs = {"replay_stderr": replay_err, "presentation_stderr": view_err}
            clips = {"adjacent": [ReferenceClip(2, 50, tuple(self.reference))]}
            corpus = PacedReference(self.reference_set, self.pcm_sha256, self.reference, {"adjacent": 50}, clips)
            with patch("paced_report.load_reference", return_value=corpus):
                if cli:
                    options = ["paced_report.py", "--inventory", folder, "--pcm", folder,
                               "--replay-log", str(replay), "--presentation", str(presentation)]
                    for name, value in kwargs.items():
                        options.extend(("--" + name.replace("_", "-"), str(value)))
                    if require_first_pages:
                        options.append("--require-first-pages")
                    stdout, stderr = StringIO(), StringIO()
                    with patch.object(sys, "argv", options), redirect_stdout(stdout), redirect_stderr(stderr):
                        status = main()
                    return status, stdout.getvalue(), stderr.getvalue()
                return evaluate(None, None, replay, presentation, require_first_pages=require_first_pages,
                                match_observer=match_observer, **kwargs)

    def test_additional_replay_requires_pcm_digest_in_linked_handoff(self):
        self.reference_set = "vctk-23"
        with self.assertRaisesRegex(InputError, "^replay_pcm_digest$"):
            self.evaluate(self.receipts)
        self.input["pcmSHA256"] = "b" * 64
        with self.assertRaisesRegex(InputError, "^replay_pcm_digest$"):
            self.evaluate(self.receipts)
        self.input["pcmSHA256"] = self.pcm_sha256
        with self.assertRaisesRegex(InputError, "^replay_pcm_linkage_required$"):
            self.evaluate([], legacy=True, with_envelopes=False)
        report = self.evaluate(self.receipts)
        self.assertEqual(report["reference_set"], "vctk-23")
        self.assertEqual(report["receipt_linkage"], "verified")
        self.assertIn("quality_gate", report["automatic_quality_replay"])

    def test_primary_replay_rejects_conflicting_reported_pcm_digest(self):
        self.input["pcmSHA256"] = "b" * 64
        with self.assertRaisesRegex(InputError, "^replay_pcm_digest$"):
            self.evaluate(self.receipts)
        self.input["pcmSHA256"] = self.pcm_sha256
        self.assertEqual(self.evaluate(self.receipts)["reference_set"], "vctk-24")

    def test_linked_replay_scores_actual_displayed_stages_without_leaking_receipts(self):
        report = self.evaluate(self.receipts)
        review = report.pop("automatic_quality_replay")
        self.assertEqual(report, self.evaluate([]))
        self.assertEqual(report["reference_set"], "vctk-24")
        timing = report["controller_preview_timing"]
        self.assertEqual(timing["reference_clips"], 1)
        self.assertEqual(timing["opening_word_match"]["matched_seconds_p50_nearest_rank"], 28 / RATE)
        self.assertNotIn(self.draft, json.dumps(timing))
        legacy = self.evaluate([], legacy=True, with_envelopes=False)
        self.assertNotIn("controller_preview_timing", legacy)
        self.assertNotIn("acoustic_onset_preview_timing", legacy)
        self.assertNotIn("acoustic_onset_first_text_timing", legacy)
        self.assertNotIn("controller_preview_timing_eligibility", legacy)
        self.assertEqual(legacy["layers"], report["layers"])
        self.assertEqual(review["automatic_review"]["context_status"], "promoted")
        self.assertTrue(review["automatic_review"]["last_observed_turn"]["ready"])
        self.assertTrue(review["worker_gate"]["passed"])
        self.assertFalse(review["display_gate"]["passed"])
        self.assertIn("reviewed_inspect_live_alignment", review["quality_gate"]["blocking_reasons"])
        self.assertIn("reviewed_more_errors_than_processed", review["quality_gate"]["blocking_reasons"])
        self.assertFalse(review["quality_gate"]["passed"])
        self.assertEqual(review["word_loss_basis"], "independent_reference_alignments")
        stages = review["stages"]
        self.assertEqual(stages["reviewed"]["primary_passage_counts"]["context_review"], 1)
        self.assertEqual(stages["reviewed"]["word_accuracy"]["correct_live_reference_positions_lost"], 1)
        self.assertEqual(stages["reviewed"]["word_accuracy"]["correct_draft_reference_positions_lost"], 1)
        self.assertEqual(stages["reviewed"]["word_accuracy"]["paired_reference_positions"]["live"]["definite_losses"],
                         1)
        self.assertEqual(stages["reviewed"]["word_accuracy"]["deletions"], 1)
        self.assertEqual(stages["reviewed"]["word_accuracy"]["word_error_rate"], .25)
        for private in (self.draft, "one three two", self.digest, '"sequence"', '"id"', '"text"'):
            self.assertNotIn(private, json.dumps(review))

    def test_verified_receipts_are_scored_without_changing_legacy_fields(self):
        older = self.evaluate(self.receipts)
        report = self.evaluate(self.with_verified())
        stages = report["automatic_quality_replay"]["stages"]
        for stage in stages.values():
            verified = stage.pop("overlap_verified_reading")
            self.assertEqual(verified["verified_pairs"], 0)
            self.assertEqual(verified["primary_passage_counts"], stage["primary_passage_counts"])
            self.assertEqual(verified["word_accuracy"]["errors"], stage["word_accuracy"]["errors"])
        self.assertEqual(report, older)

    def test_first_pages_preserve_ordinary_and_full_audit_reports(self):
        receipts = self.with_verified()
        old = self.evaluate(receipts)
        new = self.evaluate(self.with_first_pages(receipts))
        review = new["automatic_quality_replay"]
        self.assertFalse(review.pop("first_page_gate")["passed"])
        for stage, reading in review["stages"].items():
            page = reading.pop("first_page_reading")
            self.assertEqual(page["verified_pairs"], 0)
            self.assertEqual(page["word_accuracy"]["errors"], reading["word_accuracy"]["errors"])
            self.assertEqual(page["comparisons"][stage], {
                "error_delta": 0, "definite_reference_word_losses": 0, "definite_reference_word_gains": 0,
            })
        self.assertEqual(new, old)

    def test_acceptance_flag_rejects_a_run_with_every_first_page_removed(self):
        self.receipts[-1] = self.reading("reviewed")
        stripped = self.with_verified()
        pages = self.with_first_pages(stripped)
        self.assertEqual(self.evaluate(stripped, cli=True)[0], 0)
        self.assertEqual(self.evaluate(pages, cli=True, require_first_pages=True)[0], 0)

        status, stdout, stderr = self.evaluate(stripped, cli=True, require_first_pages=True)
        self.assertEqual((status, stderr), (3, ""))
        review = json.loads(stdout)["automatic_quality_replay"]
        self.assertTrue(review["quality_gate"]["passed"])
        self.assertFalse(review["first_page_gate"]["passed"])
        for stage in review["stages"].values():
            self.assertEqual(stage["first_page_reading"], {"receipt_error": "review_first_page_missing"})
            self.assertEqual(stage["overlap_verified_reading"]["verified_pairs"], 0)

        status, stdout, stderr = self.evaluate([], cli=True, require_first_pages=True)
        self.assertEqual((status, stdout, json.loads(stderr)), (2, "", {"error": "review_first_page_required"}))

        observed = []
        self.evaluate(pages, require_first_pages=True, match_observer=observed.append)
        self.assertEqual(len(observed), 1)
        for stage in ("draft", "processed", "reviewed"):
            layer = stage + "_first_page"
            self.assertEqual(observed[0].positions[layer], observed[0].positions[stage])
            self.assertEqual(observed[0].literal_counts[layer], observed[0].literal_counts[stage])

    def test_bad_first_pages_block_the_cli_without_overriding_passing_baseline(self):
        self.receipts[-1] = self.reading("reviewed")
        receipts = self.with_first_pages(self.with_verified())
        first = receipts[2]
        self.assertEqual(self.evaluate(receipts, cli=True)[0], 0)
        for replacement, error in (
            ("PUBLIC_REVIEW_FIRST_PAGE !", "review_first_page_invalid_receipt"),
            ("prefix " + first, "review_reading"),
            (first.replace(" ", "\t", 1), "review_reading"),
            (self.with_first_pages([self.verified(self.receipts[3])])[0], "review_stage"),
            (self.with_first_pages([self.verified(self.receipts[0], sequence="0" * 64)])[0], "review_sequence"),
            (self.with_first_pages([self.verified(self.receipts[0], indexed=2)])[0], "review_verified_counts"),
            (self.with_first_pages([self.verified(self.receipts[0], proofs=[0])])[0], "review_proof_count"),
        ):
            with self.subTest(error=error):
                status, stdout, stderr = self.evaluate([*receipts[:2], replacement, *receipts[3:]], cli=True)
                self.assertEqual((status, stderr), (3, ""))
                review = json.loads(stdout)["automatic_quality_replay"]
                self.assertTrue(review["quality_gate"]["passed"])
                self.assertFalse(review["first_page_gate"]["passed"])
                self.assertEqual(review["stages"]["draft"]["first_page_reading"], {"receipt_error": error})
                self.assertEqual(review["stages"]["draft"]["overlap_verified_reading"]["verified_pairs"], 0)

    def test_partial_duplicate_and_reordered_first_pages_block_independently(self):
        full = self.with_verified()
        receipts = self.with_first_pages(full)
        for variant, order_error in (
            ([*receipts[:2], *receipts[3:]], False),
            ([*receipts[:3], receipts[2], *receipts[3:]], True),
            ([*receipts[:2], receipts[3], receipts[2], *receipts[4:]], True),
        ):
            with self.subTest(order_error=order_error):
                review = self.evaluate(variant)["automatic_quality_replay"]
                gate = review["first_page_gate"]
                self.assertFalse(gate["passed"])
                self.assertEqual("first_page_receipt_order" in gate["blocking_reasons"], order_error)
                self.assertEqual(review["stages"]["draft"]["first_page_reading"],
                                 {"receipt_error": "review_first_page_missing"})
                self.assertEqual(review["quality_gate"], self.evaluate(full)["automatic_quality_replay"]["quality_gate"])

        no_full = [*self.receipts[:1], receipts[2], *self.receipts[1:]]
        review = self.evaluate(no_full)["automatic_quality_replay"]
        self.assertIn("first_page_full_audit_required", review["first_page_gate"]["blocking_reasons"])
        self.assertNotIn("overlap_verified_reading", review["stages"]["draft"])

    def test_verified_receipts_score_folded_and_trimmed_passages(self):
        _, first, processed, _, turn, ending, reviewed, _ = self.receipts
        first = first.replace("pending_before=1", "pending_before=3")
        early = {"id": 98, "text": self.draft, "pass": 1}
        late = {"id": 100, "text": "three two", "pass": 1}
        revised = {"id": 99, "text": "one four two three", "pass": 3}
        revised_late = {"id": 101, "text": "two three two", "pass": 1}
        restored = {"id": 102, "text": "opening words", "pass": 1}
        restored_raw = {**restored, "text": "opening words full clear restored ending"}
        draft = self.reading("draft", recordings=3)
        processed_reading = self.reading("processed", recordings=3, indexed=3, checkedAnchors=3,
                                         overlapsToVerify=1, entries=[restored, early, late])
        processed_evidence = self.evidence(
            processed_reading,
            rows=[{**restored_raw, "originalID": 102}, {**early, "originalID": 98}, {**late, "originalID": 100}],
            candidates=[{"earlierRowID": 98, "laterRowID": 100, "earlierStart": 2, "wordCount": 2}],
            tails=[{"rowID": 102, "nextRowID": 100}],
        )
        reviewed_reading = self.reading("reviewed", recordings=3, indexed=3, checkedAnchors=3,
                                        overlapsToVerify=1, entries=[revised, revised_late])
        reviewed_evidence = self.evidence(
            reviewed_reading, rows=[{**revised, "originalID": 98}, {**revised_late, "originalID": 100}],
            candidates=[{"earlierRowID": 99, "laterRowID": 101, "earlierStart": 2, "wordCount": 2}],
        )
        processed_verified = self.verified(processed_reading, verifiedPairs=1, proofs=[0], lines=[restored_raw, early])
        reviewed_verified = self.verified(reviewed_reading, verifiedPairs=1, proofs=[0],
                                          lines=[revised, {**revised_late, "text": "two"}])
        self.view["recordings"] = [
            {"rowID": 102, "fileSamples": [0, 240_000]}, {"rowID": 98, "fileSamples": [160_000, 400_000]},
            {"rowID": 100, "fileSamples": [320_000, 560_000]},
        ]
        receipts = [draft, self.evidence(draft), self.verified(draft), first, processed, processed_reading,
                    processed_evidence, processed_verified, turn, ending, reviewed, reviewed_reading,
                    reviewed_evidence, reviewed_verified]

        def report(lines, reference=None):
            return review_report(lines, linkage="verified", sequence=self.digest, recording_count=3,
                                 indexed=1, originals=1, view=self.view, reference=reference or self.reference,
                                 live=[self.draft], combined=[self.draft])

        result = report(receipts)
        stages = result["stages"]
        processed_stage = stages["processed"]
        self.assertEqual(processed_stage["word_accuracy"]["errors"], 4)
        final_first_pass = processed_stage["overlap_verified_reading"]
        self.assertEqual(final_first_pass["verified_pairs"], 1)
        self.assertEqual(final_first_pass["primary_passage_counts"]["first_pass"], 2)
        self.assertEqual(final_first_pass["word_accuracy"]["errors"], 6)
        final = stages["reviewed"]["overlap_verified_reading"]
        self.assertEqual(final["verified_pairs"], 1)
        self.assertEqual(final["word_accuracy"]["errors"], 1)
        self.assertEqual(final["word_accuracy"]["correct_processed_verified_reference_positions_lost"], 0)
        for private in (self.draft, self.digest, '"id"', '"text"'):
            self.assertNotIn(private, json.dumps(result))

        overlap_gain = report(receipts, "one four two three two five".split())
        stages = overlap_gain["stages"]
        self.assertEqual(stages["draft"]["word_accuracy"]["errors"], 2)
        self.assertEqual(stages["reviewed"]["word_accuracy"]["errors"], 2)
        self.assertEqual(stages["reviewed"]["overlap_verified_reading"]["word_accuracy"]["errors"], 1)
        self.assertEqual(overlap_gain["word_error_reductions"]["draft_to_reviewed"],
                         {"errors_reduced": 0, "outcome": "unchanged_imperfect"})
        self.assertFalse(overlap_gain["improvement_gate"]["passed"])

        first_pages = self.with_first_pages(receipts)
        result = report(first_pages, "one four two three two five".split())
        self.assertEqual(result["quality_gate"], overlap_gain["quality_gate"])
        for stage in result["stages"]:
            self.assertEqual(result["stages"][stage]["overlap_verified_reading"],
                             overlap_gain["stages"][stage]["overlap_verified_reading"])
        reviewed_page = result["stages"]["reviewed"]["first_page_reading"]
        self.assertEqual(reviewed_page["comparisons"]["reviewed"]["error_delta"], -1)
        self.assertEqual(reviewed_page["verified_pairs"], 1)

        tradeoff_reference = f"{restored_raw['text']} {early['text']} {late['text']}".split()
        tradeoff = report(first_pages, tradeoff_reference)
        comparison = tradeoff["stages"]["processed"]["first_page_reading"]["comparisons"]["processed"]
        self.assertEqual(comparison, {
            "error_delta": -2, "definite_reference_word_losses": 2, "definite_reference_word_gains": 4,
        })
        self.assertIn("processed_first_page_definite_reference_word_loss_from_processed",
                      tradeoff["first_page_gate"]["blocking_reasons"])

        # The full model can confirm more than the immediately displayed page.
        partial = self.with_first_pages([self.verified(reviewed_reading)])[0]
        subset = report([*first_pages[:-2], partial, reviewed_verified])
        self.assertEqual(subset["stages"]["reviewed"]["first_page_reading"]["verified_pairs"], 0)
        self.assertEqual(subset["stages"]["reviewed"]["overlap_verified_reading"]["verified_pairs"], 1)

        # An acoustically plausible cut is unconfirmed if only the first page claims it.
        unconfirmed = report([*first_pages[:-1], self.verified(reviewed_reading)])
        self.assertEqual(unconfirmed["stages"]["reviewed"]["first_page_reading"],
                         {"receipt_error": "review_first_page_unconfirmed"})
        self.assertFalse(unconfirmed["first_page_gate"]["passed"])

        hidden_fold = self.with_first_pages([self.verified(reviewed_reading, lines=[revised])])[0]
        hidden = report([*first_pages[:-2], hidden_fold, reviewed_verified])
        self.assertEqual(hidden["stages"]["reviewed"]["first_page_reading"],
                         {"receipt_error": "review_verified_fold"})

        # Even equal proof lists cannot describe two different projections.
        spoof = self.with_first_pages([self.verified(reviewed_reading, verifiedPairs=1, proofs=[0])])[0]
        spoofed = report([*first_pages[:-2], spoof, reviewed_verified])
        self.assertEqual(spoofed["stages"]["reviewed"]["first_page_reading"],
                         {"receipt_error": "review_first_page_projection"})

        for entries, category in (
            ([revised_late, revised], "review_verified_source"),
            ([revised, {**revised_late, "id": 103}], "review_verified_source"),
            ([{**revised, "pass": 2}], "review_verified_source"),
            ([{**revised, "text": self.draft}, revised_late], "review_verified_text"),
            ([revised, {**revised_late, "text": self.draft}], "review_verified_text"),
            ([revised], "review_verified_fold"),
            ([revised_late], "review_verified_fold"),
        ):
            with self.subTest(entries=entries), self.assertRaisesRegex(InputError, category):
                report([*receipts[:-1], self.verified(reviewed_reading, verifiedPairs=1, proofs=[0], lines=entries)])
        with self.assertRaisesRegex(InputError, "review_verified_fold"):
            report([*receipts[:7], self.verified(processed_reading, verifiedPairs=1, proofs=[0], lines=[early]), *receipts[8:]])

        bogus_evidence = wire(reviewed_evidence.removeprefix("PUBLIC_REVIEW_EVIDENCE "))
        for candidate, category in (
            ({"earlierRowID": 101}, "review_proof_identity"),
            ({"earlierStart": 0}, "review_proof_words"),
            ({"wordCount": 3}, "review_proof_words"),
        ):
            altered = {**bogus_evidence, "candidates": [{**bogus_evidence["candidates"][0], **candidate}]}
            with self.subTest(candidate=candidate), self.assertRaisesRegex(InputError, category):
                report([*receipts[:-2], "PUBLIC_REVIEW_EVIDENCE " + encoded(altered), receipts[-1]])
        for indices, category in (([], "review_proof_count"), ([1], "receipt_integer")):
            with self.subTest(indices=indices), self.assertRaisesRegex(InputError, category):
                report([*receipts[:-1], self.verified(reviewed_reading, verifiedPairs=1, proofs=indices)])

    def short_tail_reading(self, earlier, later, *, stage="processed", duration=8 * RATE, offset=0,
                           overrides=None, include_later_count=True, passes=(1, 1), draft_changes=None,
                           shown=None, folded=None, proofs=(0,), keep_later=False, confirmed_by=None):
        early_row = {"id": 98, "text": earlier, "pass": passes[0]}
        late_row = {"id": 100, "text": later, "pass": passes[1]}
        shown_early = early_row if shown is None else {**early_row, "text": shown}
        reading = self.reading(stage, recordings=2, indexed=2, checkedAnchors=2, overlapsToVerify=1,
                               entries=[shown_early, late_row])
        candidate = {"earlierRowID": 98, "laterRowID": 100, "earlierStart": 2, "wordCount": 5}
        if include_later_count:
            candidate["laterWordCount"] = len(later.split())
        candidate.update(overrides or {})
        evidence = self.evidence(reading, rows=[{**row, "originalID": row["id"]} for row in (early_row, late_row)],
                                 candidates=[candidate])
        rows, summary = review_reading(reading, stage, self.digest, 2)
        verified_rows = [shown_early if folded is None else {**early_row, "text": folded}]
        if keep_later:
            verified_rows.append(late_row)
        verified = self.verified(reading, verifiedPairs=len(proofs), proofs=list(proofs), lines=verified_rows)
        self.view["recordings"] = [
            {"rowID": 98, "fileSamples": [0, 15 * RATE]},
            {"rowID": 100, "fileSamples": [10 * RATE + offset, 10 * RATE + offset + duration]},
        ]
        window = DraftWindow(11 * RATE, 0, tuple(earlier.split()), 14 * RATE, earlier)
        saved = {
            98: SavedRow(earlier, (window,), (0, 15 * RATE), pcm_excerpt_eligible=True),
            100: SavedRow(later if stage == "draft" else ""),
        }
        if draft_changes:
            saved = draft_changes(saved)
        return verified_reading(evidence, verified, stage, self.digest, 2, rows, summary, self.view, {}, saved,
                                confirmed_by=confirmed_by)

    def test_short_tail_receipt_folds_the_entire_exact_or_expanded_later_reading(self):
        earlier = "Set the estimate. 2.5 million units are due."
        for stage in ("processed", "reviewed"):
            examples = (
                ("Set the estimate. Five million units are due.", "Estimate. five million units are due."),
                (earlier, "estimate. Two and a half million units are due."),
                ("No harm. Estimate. 2.5 million units are due.", "Estimate. Two and a half million units are due."),
            )
            for early_text, later in examples:
                with self.subTest(stage=stage, later=later):
                    folded, report = self.short_tail_reading(early_text, later, stage=stage, overrides={"wordCount": 6})
                    self.assertEqual(folded, [early_text])
                    self.assertEqual(report["verified_pairs"], 1)

    def test_verified_short_tail_can_display_the_exact_spoken_half_on_the_earlier_row(self):
        earlier = "Set the Estimate.\t2.5  million units are due."
        later = "estimate. Two  and\ta half Million Units Are Due."
        expanded = "Set the Estimate.\tTwo  and\ta half  million units are due."
        for stage in ("processed", "reviewed"):
            for shown, folded in ((earlier, expanded), (earlier[4:], expanded[4:])):
                with self.subTest(stage=stage, shown=shown):
                    texts, report = self.short_tail_reading(earlier, later, stage=stage, shown=shown,
                        folded=folded, overrides={"wordCount": 6})
                    self.assertEqual(texts, [folded])
                    self.assertEqual(report["verified_pairs"], 1)

    def test_spoken_half_expansion_preserves_four_literal_reference_positions(self):
        earlier = "Set the Estimate. 2.5 million units are due."
        later = "estimate. Two and a half million units are due."
        expanded = earlier.replace("2.5", "Two and a half")
        legacy, _ = self.short_tail_reading(earlier, later, overrides={"wordCount": 6})
        current, _ = self.short_tail_reading(earlier, later, folded=expanded, overrides={"wordCount": 6})
        reference = "set the estimate two and a half million units are due".split()
        scores = score_layers(reference, {"legacy": legacy, "current": current}, {"legacy": ("current",)},
                              loss_unit="reference_positions")
        self.assertEqual((scores["legacy"]["errors"], scores["current"]["errors"]), (4, 0))
        paired = scores["current"]["paired_reference_positions"]["legacy"]
        self.assertEqual((paired["definite_gains"], paired["definite_losses"]), (4, 0))

    def test_verified_short_tail_expansion_cannot_change_other_visible_text(self):
        earlier = "Set the Estimate. 2.5 million units are due."
        later = "estimate. Two  and a half million units are due."
        expanded = "Set the Estimate. Two  and a half million units are due."
        for proposed in (
            expanded.replace("Two", "Three"), expanded.replace("Two", "two"),
            expanded.replace("Two  and", "Two and"), expanded.replace("Two  and a half", "Two point five"),
            expanded.replace("Estimate.", "Estimate,"), expanded.replace("due.", "due!"),
            expanded.replace("million units", "million  units"), "Changed " + expanded,
        ):
            with self.subTest(proposed=proposed), self.assertRaisesRegex(InputError, "review_verified_text"):
                self.short_tail_reading(earlier, later, folded=proposed, overrides={"wordCount": 6})
        for shown in (earlier[1:], earlier.removesuffix(" due."), earlier[18:]):
            with self.subTest(shown=shown), self.assertRaisesRegex(InputError, "review_verified_text"):
                self.short_tail_reading(earlier, later, shown=shown,
                    folded=shown.replace("2.5", "Two  and a half"), overrides={"wordCount": 6})

    def test_spoken_half_expansion_requires_the_claimed_fold_and_first_page_confirmation(self):
        earlier = "Set the Estimate. 2.5 million units are due."
        later = "estimate. Two and a half million units are due."
        expanded = earlier.replace("2.5", "Two and a half")
        for options, error in (
            ({"proofs": (), "keep_later": True}, "review_verified_text"),
            ({"proofs": ()}, "review_verified_fold"),
            ({"keep_later": True}, "review_verified_text"),
            ({"confirmed_by": ([(98, earlier, 1)], {"proof_indices": [0]})}, "review_first_page_projection"),
            ({"confirmed_by": ([(98, earlier, 1)], {"proof_indices": []})}, "review_first_page_unconfirmed"),
        ):
            with self.subTest(options=options), self.assertRaisesRegex(InputError, error):
                self.short_tail_reading(earlier, later, folded=expanded, overrides={"wordCount": 6}, **options)
        with self.assertRaisesRegex(InputError, "review_proof_words"):
            self.short_tail_reading(earlier.replace("2.5", "+2.5"), later, folded=expanded,
                                    overrides={"wordCount": 6})

    def test_spoken_half_expansion_follows_the_checked_row_and_its_incoming_cut(self):
        prior = {"id": 97, "text": "Ahead there were 2.5 entries. Set the Estimate.", "pass": 1}
        earlier = {"id": 98, "text": "Set the Estimate. 2.5 million units are due.", "pass": 1}
        later = {"id": 100, "text": "estimate. Two and a half million units are due.", "pass": 1}
        incoming = {"earlierRowID": 97, "laterRowID": 98, "earlierStart": 5, "wordCount": 2}
        ending = {"earlierRowID": 98, "laterRowID": 100, "earlierStart": 2, "wordCount": 6, "laterWordCount": 9}
        stage = "processed"
        reading = self.reading(stage, recordings=3, indexed=3, checkedAnchors=3, overlapsToVerify=2,
                               entries=[prior, earlier, later])
        rows, summary = review_reading(reading, stage, self.digest, 3)
        self.view["recordings"] = [
            {"rowID": 97, "fileSamples": [0, 15 * RATE]},
            {"rowID": 98, "fileSamples": [10 * RATE, 25 * RATE]},
            {"rowID": 100, "fileSamples": [20 * RATE, 28 * RATE]},
        ]
        text = earlier["text"]
        window = DraftWindow(21 * RATE, 0, tuple(text.split()), 24 * RATE, text)
        saved = {98: SavedRow(text, (window,), (10 * RATE, 25 * RATE), pcm_excerpt_eligible=True),
                 100: SavedRow("")}

        def read(entries, incoming_candidate=incoming):
            evidence = self.evidence(reading, rows=[{**row, "originalID": row["id"]} for row in (prior, earlier, later)],
                                     candidates=[incoming_candidate, ending])
            verified = self.verified(reading, verifiedPairs=2, proofs=[0, 1], lines=entries)
            return verified_reading(evidence, verified, stage, self.digest, 3, rows, summary, self.view, {}, saved)[0]

        expanded = "Estimate. Two and a half million units are due."
        self.assertEqual(read([prior, {**earlier, "text": expanded}]), [prior["text"], expanded])
        with self.assertRaisesRegex(InputError, "review_verified_text"):
            read([prior, {**earlier, "text": expanded.removeprefix("Estimate. ")}], {**incoming, "wordCount": 3})
        with self.assertRaisesRegex(InputError, "review_verified_text"):
            read([{**prior, "text": prior["text"].replace("2.5", "Two and a half")}, earlier])

    def test_competing_proven_folds_cannot_supply_a_spoken_half_expansion(self):
        earlier = {"id": 98, "text": "Set the Estimate. 2.5 million units are due.", "pass": 1}
        competing = {**earlier, "id": 99}
        later = {"id": 100, "text": "estimate. Two and a half million units are due.", "pass": 1}
        candidate = {"earlierRowID": 98, "laterRowID": 100, "earlierStart": 2,
                     "wordCount": 6, "laterWordCount": 9}
        stage = "processed"
        entries = [earlier, competing, later]
        reading = self.reading(stage, recordings=3, indexed=3, checkedAnchors=3, overlapsToVerify=2, entries=entries)
        rows, summary = review_reading(reading, stage, self.digest, 3)
        evidence = self.evidence(reading, rows=[{**row, "originalID": row["id"]} for row in entries],
                                 candidates=[candidate, {**candidate, "earlierRowID": 99}])
        self.view["recordings"] = [
            {"rowID": 98, "fileSamples": [0, 15 * RATE]},
            {"rowID": 99, "fileSamples": [0, 15 * RATE]},
            {"rowID": 100, "fileSamples": [10 * RATE, 18 * RATE]},
        ]
        text = earlier["text"]
        window = DraftWindow(11 * RATE, 0, tuple(text.split()), 14 * RATE, text)
        earlier_saved = SavedRow(text, (window,), (0, 15 * RATE), pcm_excerpt_eligible=True)
        saved = {98: earlier_saved, 99: earlier_saved, 100: SavedRow("")}

        def read(entries):
            verified = self.verified(reading, verifiedPairs=2, proofs=[0, 1], lines=entries)
            return verified_reading(evidence, verified, stage, self.digest, 3, rows, summary, self.view, {}, saved)[0]

        self.assertEqual(read([earlier, competing]), [text, text])
        expanded = {**earlier, "text": text.replace("2.5", "Two and a half")}
        with self.assertRaisesRegex(InputError, "review_verified_text"):
            read([expanded, competing])

    def test_short_tail_receipt_preserves_full_length_and_draft_rules(self):
        earlier, later = "Keep the exact existing saved words.", "exact existing saved words."
        for options in ({"duration": 5 * RATE}, {"duration": 14 * RATE}, {"stage": "draft"},
                        {"offset": 1}, {"include_later_count": False}):
            with self.subTest(options=options), self.assertRaisesRegex(InputError, "review_proof_samples"):
                self.short_tail_reading(earlier, later, overrides={"wordCount": 4}, **options)
        folded, _ = self.short_tail_reading(earlier, later, duration=14 * RATE, include_later_count=False,
                                            overrides={"wordCount": 4})
        self.assertEqual(folded, [earlier])

    def test_short_tail_receipt_rejects_count_range_or_literal_text_tampering(self):
        earlier = "Set the estimate. 2.5 million units are due."
        later = "estimate. Two and a half million units are due."
        wrong_candidates = (
            {"earlierStart": 1}, {"wordCount": 5}, {"laterWordCount": 6}, {"laterWordCount": 10},
            {"laterFinalSpelling": "due"},
        )
        for override in wrong_candidates:
            with self.subTest(override=override), self.assertRaisesRegex(InputError, "review_proof_words"):
                self.short_tail_reading(earlier, later, overrides={"wordCount": 6, **override})
        for bad_later in (
            "Two and a half million units are due.", "estimate. One and a half million units are due.",
            "estimate. Two and a half million units are now due.", "estimate. Two and a half million units are due?",
            "estimate, Two and a half million units are due.", "estimate. Two and a half million units are due. Now.",
        ):
            with self.subTest(later=bad_later), self.assertRaisesRegex(InputError, "review_proof_words"):
                self.short_tail_reading(earlier, bad_later, overrides={"wordCount": 6})
        for bad_earlier, counterpart in (
            ("Set the estimate, 2.5 million units are due.", "estimate, Two and a half million units are due."),
            (earlier, "estimate. 2.5 million units are due."),
            ("Set the estimate. -2.5 million units are due.", later),
            ("Set the estimate. - 2.5 million units are due.", later),
            ("Set the estimate. 2.5 units due.", "estimate. Two and a half units due."),
            ("Set the final, updated plan for Monday shipment. 2.5 units are due.",
             "final, updated plan for Monday shipment. Two and a half units are due."),
            ("Set the estimate. $2.5 million units are due.", later),
            ("Set the estimate. 2.5kg million units are due.", later),
            ("Set the estimate. 2.5 million units are due?", "estimate. Two and a half million units are due?"),
            ("Set the estimate. 2.5 million 4.5 units due.",
             "estimate. Two and a half million four and a half units due."),
        ):
            with self.subTest(earlier=bad_earlier), self.assertRaisesRegex(InputError, "review_proof_words"):
                count = len(bad_earlier.replace(" - ", " ").split()) - 2
                self.short_tail_reading(bad_earlier, counterpart, overrides={"wordCount": count})

    def test_short_tail_receipt_requires_first_pass_source_and_saved_draft_evidence(self):
        earlier, later = "Keep the exact existing saved words.", "exact existing saved words."
        for passes in ((2, 1), (1, 3)):
            with self.subTest(passes=passes), self.assertRaisesRegex(InputError, "review_proof_source"):
                self.short_tail_reading(earlier, later, stage="reviewed", overrides={"wordCount": 4}, passes=passes)
        for changes in (
            None, {"text": "Keep the exact existing saved note."}, {"pcm_excerpt_eligible": False},
            {"windows": ()}, {"file_range": (0, 14 * RATE)},
        ):
            def alter_saved(saved):
                return None if changes is None else {**saved, 98: replace(saved[98], **changes)}

            with self.subTest(changes=changes), self.assertRaisesRegex(InputError, "review_proof_source"):
                self.short_tail_reading(earlier, later, overrides={"wordCount": 4}, draft_changes=alter_saved)

    def test_short_tail_receipt_requires_granted_decoder_windows_in_the_shared_audio(self):
        final = "2.5 million units are due."
        preceding = "Set the estimate."
        earlier, later = f"{preceding} {final}", "estimate. Two and a half million units are due."
        prior = DraftWindow(8 * RATE, 0, tuple(preceding.split()), 11 * RATE, preceding)
        last = DraftWindow(12 * RATE, 0, tuple(final.split()), 15 * RATE, final)

        def read(windows):
            return self.short_tail_reading(earlier, later, overrides={"wordCount": 6},
                                           draft_changes=lambda saved: {**saved, 98: replace(saved[98], windows=windows)})

        self.assertEqual(read((prior, last))[0], [earlier])
        for windows in ((replace(prior, end=10 * RATE), last), (prior, replace(last, start=10 * RATE - 1)),
                        (prior, replace(last, end=15 * RATE + 1)), (replace(prior, grant=1), last),
                        (replace(prior, raw=None), last)):
            with self.subTest(windows=windows), self.assertRaisesRegex(InputError, "review_proof_windows"):
                read(windows)

    def test_short_tail_receipt_rejects_repeated_phrases_negation_and_oversize_fields(self):
        later = "estimate. Two and a half million units are due."
        for earlier, counterpart, first, count in (
            ("Do not estimate. 2.5 million units are due.", later, 2, 6),
            ("Please don't estimate. 2.5 million units are due.", later, 2, 6),
            ("Set the estimate minus 2.5 million units are due.",
             "estimate minus two and a half million units are due.", 2, 7),
            ("Set the estimate. minus 2.5 million units are due.",
             "estimate. minus two and a half million units are due.", 2, 7),
            (f"{later} Set the estimate. 2.5 million units are due.", later, 11, 6),
            ("Exact existing saved words. Exact existing saved words.", "Exact existing saved words.", 4, 4),
            (f"Keep the {'x' * 128}. Existing saved words.", f"{'x' * 128}. Existing saved words.", 2, 4),
        ):
            with self.subTest(earlier=earlier), self.assertRaisesRegex(InputError, "review_proof_words"):
                self.short_tail_reading(earlier, counterpart, overrides={"earlierStart": first, "wordCount": count})

    def test_verified_receipts_reject_partial_or_malformed_sets(self):
        full = self.with_verified()
        malformed = [
            (full[:-1], "review_verified_count"),
            ([*full, full[-1]], "review_verified_order"),
            ([full[1], full[0], *full[2:]], "review_verified_order"),
        ]
        for overrides, error in (
            ({"stage": "processed"}, "review_stage"),
            ({"sequence": "0" * 64}, "review_sequence"),
            ({"recordings": 2}, "review_recordings"),
            ({"indexed": 2}, "review_verified_counts"),
            ({"checkedAnchors": 0}, "review_verified_counts"),
            ({"overlapsToVerify": 1}, "review_verified_counts"),
            ({"verifiedPairs": 1}, "receipt_integer"),
            ({"verifiedPairs": True}, "receipt_integer"),
            ({"proofs": [0]}, "review_proof_count"),
            ({"lines": [{"id": 99, "text": self.draft, "pass": 1}]}, "review_verified_source"),
            ({"lines": [{"id": 98, "text": "three two", "pass": 1}]}, "review_verified_text"),
        ):
            malformed.append(([*full[:2], self.verified(full[0], **overrides), *full[3:]], error))
        for receipts, error in malformed:
            with self.subTest(error=error), self.assertRaisesRegex(InputError, error):
                self.evaluate(receipts)

    def test_feed_delay_controls_timing_without_changing_accuracy(self):
        baseline = self.evaluate(self.receipts)
        for delay_ns, eligible in (
            (0, True),
            (199_999_999, True),
            (200_000_000, True),
            (200_000_001, False),
            (4_455_638_625, False),
            (2**64 - 1, False),
        ):
            with self.subTest(delay_ns=delay_ns):
                self.input["maxFeedDelayNanos"] = delay_ns
                report = self.evaluate(self.receipts)
                self.assertEqual(report["controller_preview_timing_eligibility"], {
                    "max_feed_delay_ns": delay_ns,
                    "max_allowed_feed_delay_ns": 200_000_000,
                    "eligible": eligible,
                    "reason": None if eligible else "feed_delay_exceeds_ceiling",
                })
                self.assertEqual("controller_preview_timing" in report, eligible)
                self.assertEqual("acoustic_onset_preview_timing" in report, eligible)
                self.assertEqual("acoustic_onset_first_text_timing" in report, eligible)
                self.assertEqual(report["layers"], baseline["layers"])
                self.assertEqual(report["automatic_quality_replay"], baseline["automatic_quality_replay"])

    def test_rejects_scalar_feed_delay_from_another_run(self):
        self.input["maxFeedDelayNanos"] = 4_455_638_625
        with self.assertRaisesRegex(InputError, "feed_delay_mismatch"):
            self.evaluate([], feed_delay="123")

    def test_rejects_malformed_bound_feed_delay(self):
        for value in (None, True, -1, 123.0, "123", 2**64):
            with self.subTest(value=value), self.assertRaisesRegex(InputError, "replay_delay"):
                self.input["maxFeedDelayNanos"] = value
                self.evaluate([], feed_delay="123")

    def test_old_linked_receipts_score_accuracy_without_timing(self):
        baseline = self.evaluate(self.receipts)
        self.input.pop("maxFeedDelayNanos")
        report = self.evaluate(self.receipts)
        self.assertEqual(report["receipt_linkage"], "verified")
        self.assertEqual(report["layers"], baseline["layers"])
        self.assertEqual(report["automatic_quality_replay"], baseline["automatic_quality_replay"])
        self.assertNotIn("controller_preview_timing", report)
        self.assertNotIn("acoustic_onset_preview_timing", report)
        self.assertNotIn("acoustic_onset_first_text_timing", report)
        self.assertEqual(report["controller_preview_timing_eligibility"], {
            "max_feed_delay_ns": None,
            "max_allowed_feed_delay_ns": 200_000_000,
            "eligible": False,
            "reason": "missing_bound_feed_delay",
        })

    def test_rejects_malformed_feed_delay_even_for_legacy_receipts(self):
        for legacy in (False, True):
            for delay in ("", "-1", "+1", "1.0", "123 ", "١", str(2**64), "0" * 21):
                with self.subTest(legacy=legacy, delay=delay), self.assertRaisesRegex(InputError, "replay_delay"):
                    self.evaluate([], legacy=legacy, feed_delay=delay)

    def test_extra_words_block_release_even_if_every_correct_word_remains(self):
        duplicate = self.reading("reviewed", entries=[{"id": 99, "text": self.draft + " three two", "pass": 3}])
        status, stdout, stderr = self.evaluate([*self.receipts[:-1], duplicate], cli=True)
        self.assertEqual((status, stderr), (3, ""))
        review = json.loads(stdout)["automatic_quality_replay"]
        self.assertTrue(review["worker_gate"]["passed"])
        self.assertEqual(review["stages"]["reviewed"]["word_accuracy"]["correct_live_reference_positions_lost"], 0)
        self.assertIn("reviewed_more_errors_than_live", review["quality_gate"]["blocking_reasons"])
        self.assertEqual(review["word_error_reductions"]["draft_to_reviewed"],
                         {"errors_reduced": -2, "outcome": "regression"})
        self.assertFalse(review["improvement_gate"]["passed"])
        self.assertEqual(review["quality_gate"]["blocking_reasons"].count("reviewed_more_errors_than_draft"), 1)

    def test_unchanged_imperfect_reading_blocks_release_after_successful_workers(self):
        self.reference = [*self.reference, "four"]
        receipts = [*self.receipts[:-1], self.reading("reviewed")]
        status, stdout, stderr = self.evaluate(receipts, cli=True)
        self.assertEqual((status, stderr), (3, ""))
        review = json.loads(stdout)["automatic_quality_replay"]
        self.assertTrue(review["worker_gate"]["passed"])
        self.assertTrue(review["display_gate"]["passed"])
        blocker = {"passed": False, "blocking_reasons": ["reviewed_no_error_reduction_from_draft"]}
        self.assertEqual(review["improvement_gate"], blocker)
        self.assertEqual(review["quality_gate"], blocker)
        self.assertEqual(review["word_error_reductions"], {
            comparison: {"errors_reduced": 0, "outcome": "unchanged_imperfect"}
            for comparison in ("live_to_draft", "draft_to_processed", "processed_to_reviewed", "draft_to_reviewed")
        })

    def test_live_to_draft_gain_does_not_replace_improvement_in_saved_words(self):
        review = review_report(
            [*self.receipts[:-1], self.reading("reviewed")], linkage="verified", sequence=self.digest,
            recording_count=1, indexed=1, originals=1, view=self.view, reference=[*self.reference, "four"],
            live=["one two three"], combined=[self.draft],
        )
        self.assertEqual(review["word_error_reductions"]["live_to_draft"], {"errors_reduced": 1, "outcome": "gain"})
        self.assertFalse(review["quality_gate"]["passed"])
        self.assertEqual(review["quality_gate"]["blocking_reasons"], ["reviewed_no_error_reduction_from_draft"])

    def test_improvement_gate_uses_final_displayed_gain_from_either_phase(self):
        self.reference = [*self.reference, "four", "five"]
        for first_gain, final_gain in ((0, 2), (1, 2), (2, 2)):
            with self.subTest(first_gain=first_gain, final_gain=final_gain):
                first_text = " ".join(self.reference[:4 + first_gain])
                final_text = " ".join(self.reference[:4 + final_gain])
                processed = self.reading("processed", entries=[{"id": 100, "text": first_text, "pass": 1}])
                reviewed = self.reading("reviewed", entries=[{"id": 101, "text": final_text, "pass": 3}])
                status, stdout, stderr = self.evaluate(
                    [*self.receipts[:3], processed, *self.receipts[4:-1], reviewed], cli=True)
                self.assertEqual((status, stderr), (0, ""))
                review = json.loads(stdout)["automatic_quality_replay"]
                self.assertTrue(review["quality_gate"]["passed"])
                self.assertEqual(review["improvement_gate"], {"passed": True, "blocking_reasons": []})
                self.assertEqual(review["word_error_reductions"], {
                    "live_to_draft": {"errors_reduced": 0, "outcome": "unchanged_imperfect"},
                    "draft_to_processed": {"errors_reduced": first_gain,
                                           "outcome": "gain" if first_gain else "unchanged_imperfect"},
                    "processed_to_reviewed": {"errors_reduced": final_gain - first_gain,
                                              "outcome": "gain" if final_gain > first_gain else "perfect_no_headroom"},
                    "draft_to_reviewed": {"errors_reduced": final_gain, "outcome": "gain"},
                })

    def test_final_gain_does_not_override_loss_of_correct_reference_positions(self):
        self.reference = [*self.reference, "four", "five", "six"]
        reviewed = self.reading("reviewed", entries=[{"id": 99, "text": "one three two four five six", "pass": 3}])
        status, stdout, stderr = self.evaluate([*self.receipts[:-1], reviewed], cli=True)
        self.assertEqual((status, stderr), (3, ""))
        review = json.loads(stdout)["automatic_quality_replay"]
        self.assertTrue(review["improvement_gate"]["passed"])
        self.assertFalse(review["quality_gate"]["passed"])
        self.assertIn("reviewed_inspect_draft_alignment", review["quality_gate"]["blocking_reasons"])

    def test_requires_linked_passing_receipts_and_both_endpoints(self):
        for receipts, options, category in (
            (self.receipts, {"legacy": True}, "review_linkage_required"),
            (self.receipts, {"with_envelopes": False}, "xctest_receipts_required"),
            (self.receipts, {"modern": False}, "xctest_result"),
            (self.receipts, {"before_handoff": True}, "review_receipt_order"),
            (self.receipts[1:], {}, "review_reading"),
            (self.receipts[:-1], {}, "review_reading"),
            (self.receipts + self.receipts[-1:], {}, "review_category"),
            (self.receipts[:1], {}, "review_receipt_count"),
        ):
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                self.evaluate(receipts, **options)

    def test_rejects_ambiguous_or_foreign_reading_evidence(self):
        for altered, category in (
            (self.reading("draft", sequence="0" * 64), "review_sequence"),
            (self.reading("processed"), "review_stage"),
            (self.reading("draft", recordings=2), "review_recordings"),
            (self.reading("draft", entries=[{"id": 99, "text": self.draft, "pass": 1}]), "review_draft_mismatch"),
            (self.reading("draft", entries=[{"id": 98, "text": "one three two", "pass": 1}]), "review_draft_mismatch"),
            (self.reading("draft", entries=[{"id": 98, "text": self.draft, "pass": 1}] * 2), "review_line_identity"),
            (self.reading("draft", entries=[{"id": 98, "text": self.draft, "pass": True}]), "receipt_integer"),
            (self.reading("draft", entries=[]), "review_line_count"),
            (self.reading("draft", extra=True), "receipt_fields"),
        ):
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                self.evaluate([altered, *self.receipts[1:]])

    def test_rejects_duplicate_or_contradictory_turns(self):
        eligible = self.turn.replace("quality_remaining=exhausted", "quality_remaining=eligible")
        for turns, category in (
            ([eligible, self.turn], "review_turn_order"),
            ([self.turn, self.turn.replace("turn=1", "turn=2")], "review_turn_order"),
            ([eligible, self.turn.replace("turn=1", "turn=2").replace("unprompted=1", "unprompted=0")],
             "review_turn_counts"),
            ([self.turn.replace("unprompted=1", "unprompted=0")], "review_turn_ready"),
            ([eligible], "review_end_status"),
        ):
            with self.subTest(category=category), self.assertRaisesRegex(InputError, category):
                self.evaluate([*self.receipts[:4], *turns, *self.receipts[5:]])
        with self.assertRaisesRegex(InputError, "review_end_status"):
            self.evaluate([*self.receipts[:4], eligible, self.ending.replace("exhausted", "deferred"),
                           *self.receipts[6:]])

    def test_promoted_passage_requires_a_new_identity_and_a_supporting_call(self):
        unsourced = self.reading("reviewed", entries=[{"id": 98, "text": self.draft, "pass": 3}])
        with self.assertRaisesRegex(InputError, "review_line_identity"):
            self.evaluate([*self.receipts[:-1], unsourced])
        no_contextual_call = self.turn.replace("contextual=1", "contextual=0")
        with self.assertRaisesRegex(InputError, "review_promotion_calls"):
            self.evaluate([*self.receipts[:4], no_contextual_call, *self.receipts[5:]])

    def test_timeout_does_not_credit_promotion_without_an_observed_call(self):
        ending = "PUBLIC_REVIEW stage=automatic status=timedOut"
        receipts = [*self.receipts[:4], ending, *self.receipts[6:]]
        status, stdout, stderr = self.evaluate(receipts, cli=True)
        self.assertEqual(status, 3)
        self.assertEqual(stderr, "")
        review = json.loads(stdout)["automatic_quality_replay"]
        self.assertFalse(review["quality_gate"]["passed"])
        classed = review["automatic_review"]
        self.assertEqual(classed["context_status"], "uncorroborated_promotion")
        self.assertEqual(classed["turns_observed"], 0)
        self.assertEqual(classed["passes"]["context_review"], {
            "observed_successful_inferences": 0,
            "checked_recordings_before_review": 0,
            "checked_recordings_after_review": 1,
            "visible_promoted_passages": 0,
            "uncorroborated_visible_passages": 1,
        })

    def test_context_seen_eligible_then_exhausted_needs_review_evidence(self):
        no_context_call = self.turn.replace("contextual=1", "contextual=0")
        eligible = no_context_call.replace("context_remaining=exhausted", "context_remaining=eligible")
        exhausted = no_context_call.replace("turn=1", "turn=2")
        reviewed = self.reviewed.replace("context_checked=1", "context_checked=0")
        receipts = [*self.receipts[:4], eligible, exhausted, self.ending, reviewed, self.reading("reviewed")]
        result = self.evaluate(receipts)["automatic_quality_replay"]
        self.assertTrue(result["automatic_review"]["context_eligible_on_any_observed_turn"])
        self.assertEqual(result["automatic_review"]["context_status"], "eligible_without_successful_inference")
        self.assertIn("context_review_no_successful_inference", result["quality_gate"]["blocking_reasons"])

    def test_cli_distinguishes_usable_review_failures_from_malformed_receipts(self):
        no_context_call = self.turn.replace("contextual=1", "contextual=0")
        retained = self.reviewed.replace("context_checked=1", "context_checked=0")
        kept = [*self.receipts[:4], no_context_call, self.ending, retained, self.reading("reviewed")]
        status, stdout, stderr = self.evaluate(kept, cli=True)
        self.assertEqual((status, stderr), (0, ""))
        review = json.loads(stdout)["automatic_quality_replay"]
        self.assertTrue(review["quality_gate"]["passed"])
        self.assertTrue(review["improvement_gate"]["passed"])
        self.assertEqual(review["word_error_reductions"]["draft_to_reviewed"],
                         {"errors_reduced": 0, "outcome": "perfect_no_headroom"})
        self.assertEqual(review["automatic_review"]["context_status"], "no_eligible_context_observed")
        self.assertEqual(review["automatic_review"]["passes"]["word_review"], {
            "observed_successful_inferences": 1,
            "checked_recordings_before_review": 0,
            "checked_recordings_after_review": 1,
            "visible_promoted_passages": 0,
            "uncorroborated_visible_passages": 0,
        })
        for index, replacement, reason in (
            (1, self.first.replace("status=complete", "status=incomplete").replace("pending_after=0", "pending_after=1"),
             "first_pass_incomplete"),
            (1, self.first.replace("small_errors=0", "small_errors=1"), "first_pass_inference_errors"),
            (4, no_context_call.replace("turbo_errors=0", "turbo_errors=1"), "automatic_inference_errors"),
            (4, no_context_call.replace("unprompted=1", "unprompted=0").replace("ready=true", "ready=false"),
             "word_review_no_successful_inference"),
            (4, self.turn, "context_review_no_new_checked_recording"),
            (6, retained.replace("quality_checked=1", "quality_checked=0"), "word_review_no_new_checked_recording"),
            (2, self.processed.replace("quality_checked=0", "quality_checked=1"), "word_review_no_new_checked_recording"),
        ):
            with self.subTest(reason=reason):
                case = kept.copy()
                case[index] = replacement
                status, stdout, stderr = self.evaluate(case, cli=True)
                self.assertEqual((status, stderr), (3, ""))
                gate = json.loads(stdout)["automatic_quality_replay"]["quality_gate"]
                self.assertFalse(gate["passed"])
                self.assertIn(reason, gate["blocking_reasons"])
        status, stdout, stderr = self.evaluate(self.receipts[:-1], cli=True)
        self.assertEqual((status, stdout), (2, ""))
        self.assertEqual(json.loads(stderr), {"error": "review_reading"})
        status, stdout, stderr = self.evaluate([], cli=True)
        self.assertEqual((status, stderr), (0, ""))
        self.assertNotIn("automatic_quality_replay", json.loads(stdout))

    def test_distinguishes_exhausted_no_context_deferred_scan_and_timeout(self):
        no_context = self.turn.replace("contextual=1", "contextual=0")
        no_promotion = self.reviewed.replace("context_checked=1", "context_checked=0")
        for turn, count, ending, expected in (
            (no_context, 1, "exhausted", "no_eligible_context_observed"),
            (self.turn, 1, "exhausted", "inferred_without_visible_promotion"),
            (no_context.replace("quality_remaining=exhausted", "quality_remaining=eligible"), 4,
             "deferred", "deferred"),
            (no_context.replace("context_remaining=exhausted", "context_remaining=scanIncomplete"), 4,
             "deferred", "scan_incomplete"),
            (self.turn, 0, "timedOut", "incomplete"),
        ):
            with self.subTest(expected=expected):
                turns = [turn.replace("turn=1", f"turn={index}") for index in range(1, count + 1)]
                received = [*self.receipts[:4], *turns, f"PUBLIC_REVIEW stage=automatic status={ending}",
                            no_promotion, self.reading("reviewed")]
                review = self.evaluate(received)["automatic_quality_replay"]["automatic_review"]
                self.assertEqual(review["context_status"], expected)
                self.assertEqual(review["turns_observed"], len(turns))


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

    def test_reports_a_definite_omission_even_when_word_error_improves(self):
        scores = score_layers("amber birch cedar dog elm".split(), {
            "live": ["amber birch fox dog frog"], "history": ["amber cedar dog elm"],
        }, {"live": ("history",)})
        self.assertLess(scores["history"]["errors"], scores["live"]["errors"])
        self.assertEqual(scores["history"]["correct_live_words_lost"], 1)
        self.assertEqual(scores["history"]["paired_reference_positions"]["live"], {
            "definite_gains": 2, "definite_losses": 1,
            "alignment_dependent_gains": 0, "alignment_dependent_losses": 0,
        })

    def test_exact_normalised_and_substituted_readings(self):
        scores = score_layers(["amber", "café", "cedar"], {
            "live": ["Amber, CAFÉ", "cedar!"],
            "history": ["AMBER cafe\u0301 CEDAR"],
            "reviewed": ["amber elm cedar"],
        }, {"live": ("history", "reviewed"), "reviewed": ("history",)})
        history = scores["history"]["paired_reference_positions"]
        self.assertEqual(history["live"], {
            "definite_gains": 0, "definite_losses": 0,
            "alignment_dependent_gains": 0, "alignment_dependent_losses": 0,
        })
        self.assertEqual(history["reviewed"]["definite_gains"], 1)
        self.assertEqual(scores["reviewed"]["substitutions"], 1)
        self.assertEqual(scores["reviewed"]["paired_reference_positions"]["live"], {
            "definite_gains": 0, "definite_losses": 1,
            "alignment_dependent_gains": 0, "alignment_dependent_losses": 0,
        })

    def test_repeated_word_position_is_debatable_and_still_holds_the_gate(self):
        earlier = ["go go now west"]
        later = ["go now north"]
        scores = score_layers(["go", "go", "now", "north"], {
            "live": earlier, "live_and_history": earlier, "draft": earlier, "processed": earlier, "reviewed": later,
        }, {"live": ("live_and_history", "draft", "processed", "reviewed"),
            "draft": ("processed", "reviewed"), "processed": ("reviewed",), "reviewed": ("live",)},
            loss_unit="reference_positions")
        self.assertEqual(scores["reviewed"]["errors"], scores["live"]["errors"])
        self.assertEqual(scores["reviewed"]["correct_live_reference_positions_lost"], 1)
        self.assertEqual(scores["reviewed"]["paired_reference_positions"]["live"], {
            "definite_gains": 1, "definite_losses": 0,
            "alignment_dependent_gains": 0, "alignment_dependent_losses": 1,
        })
        self.assertEqual(scores["live"]["paired_reference_positions"]["reviewed"], {
            "definite_gains": 0, "definite_losses": 1,
            "alignment_dependent_gains": 1, "alignment_dependent_losses": 0,
        })
        self.assertEqual(display_gate(scores), {"passed": False, "blocking_reasons": [
            "reviewed_inspect_live_alignment", "reviewed_inspect_draft_alignment",
            "reviewed_inspect_processed_alignment",
        ]})

    def test_minimum_edit_paths_include_paths_with_fewer_exact_matches(self):
        # Two substitutions tie with deleting "amber" and inserting "cedar".
        # The old alignment chooses the path that matches "birch".
        scores = score_layers(["amber", "birch"], {
            "live": ["birch cedar"], "history": ["cedar dog"],
        }, {"live": ("history",)})
        self.assertEqual(scores["live"]["matching_words"], 1)
        self.assertEqual(scores["history"]["correct_live_words_lost"], 1)
        self.assertEqual(scores["history"]["paired_reference_positions"]["live"], {
            "definite_gains": 0, "definite_losses": 0,
            "alignment_dependent_gains": 0, "alignment_dependent_losses": 1,
        })

    def test_minimum_edit_matches_agree_with_exhaustive_path_oracle(self):
        def paths(ref, actual, i=0, j=0, edits=0, matches=frozenset()):
            if i == len(ref) and j == len(actual):
                yield edits, matches
            if i < len(ref):
                yield from paths(ref, actual, i + 1, j, edits + 1, matches)
            if j < len(actual):
                yield from paths(ref, actual, i, j + 1, edits + 1, matches)
            if i < len(ref) and j < len(actual):
                if ref[i] == actual[j]:
                    yield from paths(ref, actual, i + 1, j + 1, edits, matches | {i})
                else:
                    yield from paths(ref, actual, i + 1, j + 1, edits + 1, matches)

        readings = [words for length in range(4) for words in product(("go", "now"), repeat=length)]
        for ref, actual in product(readings, repeat=2):
            with self.subTest(ref=ref, actual=actual):
                candidates = list(paths(ref, actual))
                best = min(edits for edits, _ in candidates)
                optimal = [matches for edits, matches in candidates if edits == best]
                self.assertEqual(minimum_edit_matches(ref, actual),
                                 (frozenset.intersection(*optimal), frozenset.union(*optimal)))

    def test_rejects_unpinned_pcm(self):
        with TemporaryDirectory() as folder:
            pcm = Path(folder) / "fixture.bin"
            pcm.write_bytes(b"not the public fixture")
            with self.assertRaisesRegex(InputError, "pcm_digest"):
                load_reference(Path(folder) / "inventory", pcm)

    def test_reference_bounds_preserve_exact_pcm_order_and_spacing(self):
        def digest(value):
            return hashlib.sha256(value).hexdigest()

        rows = []
        records = []
        with TemporaryDirectory() as folder:
            root = Path(folder)
            fixtures = ((b"amber owls gather", pcm_windows(0, 1000, 1000, 1000)),
                        (b"birch birds sing", pcm_windows(0, 0, 0)))
            for index, (words, samples) in enumerate(fixtures):
                frames = len(samples) // 2
                name = f"fixture-{index}.txt"
                (root / f"decoded-{name}").write_bytes(words)
                record = struct.pack("<I", frames) + samples
                records.append(record)
                rows.append([name, "", digest(words), "", frames, 3, digest(record)])
            inventory = root / "inventory.json"
            inventory.write_text(json.dumps(rows))
            pcm = root / "fixture.bin"
            pcm.write_bytes(b"".join(records))
            with patch.multiple("paced_report", REFERENCE_WORDS=6, PCM_SIZE=pcm.stat().st_size,
                                PCM_SHA256=digest(pcm.read_bytes())), patch.multiple(
                    "speech_accuracy.saved_sentences", CLIPS=2, INVENTORY_SHA256=digest(inventory.read_bytes())):
                corpus = load_reference(inventory, pcm)
            self.assertEqual(corpus.identity, "vctk-24")
            self.assertEqual(corpus.pcm_sha256, digest(pcm.read_bytes()))
            words, totals, clips = corpus.words, corpus.totals, corpus.clips
            self.assertEqual(words, "amber owls gather birch birds sing".split())
            self.assertEqual([(clip.start, clip.end) for clip in clips["adjacent"]], [(6400, 7680), (7680, 8640)])
            self.assertEqual([(clip.start, clip.end) for clip in clips["room"]], [(6400, 7680), (14080, 15040)])
            self.assertEqual(totals, {"adjacent": 56640, "room": 63040})
            for first, second in clips.values():
                self.assertEqual(first.onset.bounds, (320, 640))
                self.assertEqual(second.onset.status, "unavailable_no_sustained_energy")

    def test_additional_reference_validates_inline_words_pcm_and_both_corpus_pairings(self):
        def digest(value):
            return hashlib.sha256(value).hexdigest()

        with TemporaryDirectory() as folder:
            root = Path(folder)
            primary_pcm, primary_inventory, decoded = (root / name for name in (
                "primary.bin", "inventory.json", "decoded-original.txt",
            ))
            primary_samples = pcm_windows(0, 1000, 1000, 1000)
            primary_frames = len(primary_samples) // 2
            primary_pack = struct.pack("<I", primary_frames) + primary_samples
            primary_text = b"primary corpus"
            decoded.write_bytes(primary_text)
            primary_pcm.write_bytes(primary_pack)
            primary_inventory.write_text(json.dumps([
                ["original.txt", "", digest(primary_text), "", primary_frames, 2, digest(primary_pack)],
            ]))

            additional_pcm, additional_inventory = root / "additional.bin", root / "references.json"
            first = pcm_windows(0, 1000, 1000, 1000)
            second = pcm_windows(0, 0, 0)
            first_frames, second_frames = len(first) // 2, len(second) // 2
            additional_pack = struct.pack("<I", first_frames) + first + struct.pack("<I", second_frames) + second
            additional_rows = json.dumps([
                ["../absent/" + "public-id-1" * 12 + ".f32", "Public words.", first_frames],
                ["public-id-2.f32", "More public words.", second_frames],
            ]).encode()
            additional_pcm.write_bytes(additional_pack)
            additional_inventory.write_bytes(additional_rows)
            with patch.multiple(
                "paced_report", PCM_SIZE=len(primary_pack), PCM_SHA256=digest(primary_pack), REFERENCE_WORDS=2,
                ADDITIONAL_PCM_SIZE=len(additional_pack), ADDITIONAL_PCM_SHA256=digest(additional_pack),
                ADDITIONAL_REFERENCE_SIZE=len(additional_rows), ADDITIONAL_REFERENCE_SHA256=digest(additional_rows),
                ADDITIONAL_REFERENCE_CLIPS=2, ADDITIONAL_REFERENCE_WORDS=5,
            ), patch.multiple(
                "speech_accuracy.saved_sentences", CLIPS=1, INVENTORY_SHA256=digest(primary_inventory.read_bytes()),
            ):
                alternate = load_reference(additional_inventory, additional_pcm)
                self.assertEqual(alternate.identity, "vctk-23")
                self.assertEqual(alternate.pcm_sha256, digest(additional_pack))
                self.assertEqual(alternate.words, "public words more public words".split())
                self.assertEqual(alternate.totals, {"adjacent": 56640, "room": 63040})
                for first_clip, second_clip in alternate.clips.values():
                    self.assertEqual(first_clip.onset.bounds, (320, 640))
                    self.assertEqual(second_clip.onset.status, "unavailable_no_sustained_energy")
                self.assertEqual(load_reference(primary_inventory, primary_pcm).identity, "vctk-24")
                with self.assertRaisesRegex(InputError, "^inventory_digest$"):
                    load_reference(additional_inventory, primary_pcm)
                with self.assertRaisesRegex(InputError, "^reference_digest$"):
                    load_reference(primary_inventory, additional_pcm)
                for damaged in (additional_rows[:-1], additional_rows.replace(b"Public", b"Edited")):
                    additional_inventory.write_bytes(damaged)
                    with self.assertRaisesRegex(InputError, "^reference_digest$"):
                        load_reference(additional_inventory, additional_pcm)
                additional_inventory.write_bytes(additional_rows)
                for damaged in (additional_pack[:-1], additional_pack[:-1] + b"\x01"):
                    additional_pcm.write_bytes(damaged)
                    with self.assertRaisesRegex(InputError, "^pcm_digest$"):
                        load_reference(additional_inventory, additional_pcm)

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
