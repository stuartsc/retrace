import unittest
from types import SimpleNamespace
from audio_worker.speaker_continuity import (
    MODEL,
    SpeakerContinuity,
    clean_clips,
    scope_for,
)
from audio_worker.speakers import align_words


class SpeakerContinuityTests(unittest.TestCase):
    def setUp(self):
        self.cache = SpeakerContinuity()
        self.a = [1.0, 0.0] + [0.0] * 254
        self.b = [0.0, 1.0] + [0.0] * 254
        self.pins = {"models": {MODEL: {"files": {"pytorch_model.bin": "aa"}}}}
        self.scope = self.identity()

    def identity(self, source="microphone", generation="g", continuity="c", model="aa"):
        return scope_for(
            SimpleNamespace(
                store_id="store",
                source=source,
                recording_generation=generation,
                continuity_id=continuity,
            ),
            {"models": {MODEL: {"files": {"pytorch_model.bin": model}}}},
        )

    def test_rejects_short_and_overlapped_spans_even_if_their_lengths_sum_to_enough(
        self,
    ):
        clips = clean_clips(
            [(0.0, 1.6, "A"), (0.6, 0.7, "B"), (1.61, 3.11, "C"), (3.2, 5.0, "A")],
            80_000,
        )
        self.assertNotIn("B", clips)
        self.assertEqual(clips["A"], (51200, 80000))
        self.assertEqual(clean_clips([(0.0, 1.5, "A")], 24000), {"A": (0, 24000)})
        self.assertEqual(clean_clips([(0.0, 1.0, "A"), (1.1, 2.1, "A")], 33600), {})

    def test_reverse_adjacent_neighbors_keep_voice_and_distinguish_sources_and_uncertain_matches(
        self,
    ):
        later = self.cache.resolve(
            self.scope,
            160000,
            400000,
            {"A": (170000, 200000, self.a), "B": (205000, 230000, self.b)},
        )
        earlier = self.cache.resolve(
            self.scope,
            0,
            240000,
            {"A": (30000, 60000, self.b), "B": (70000, 95000, self.a)},
        )
        self.assertEqual(later["A"], earlier["B"])
        self.assertEqual(later["B"], earlier["A"])
        for scope in [
            self.identity(source="system"),
            self.identity(generation="other"),
            self.identity(continuity="other"),
            self.identity(model="changed"),
        ]:
            unrelated = self.cache.resolve(
                scope, 400000, 640000, {"A": (415000, 450000, self.a)}
            )
            self.assertNotEqual(
                unrelated["A"]["continuitySpeakerID"], later["A"]["continuitySpeakerID"]
            )
        after_gap = self.cache.resolve(
            self.scope, 400001, 640001, {"B": (415000, 450000, self.a)}
        )
        self.assertNotEqual(
            after_gap["B"]["continuitySpeakerID"], later["A"]["continuitySpeakerID"]
        )
        ambiguous = self.cache.resolve(
            self.scope,
            640001,
            880001,
            {"A": (660000, 700000, self.a), "B": (701000, 740000, self.a)},
        )
        self.assertNotIn(
            after_gap["B"]["continuitySpeakerID"],
            {v["continuitySpeakerID"] for v in ambiguous.values()},
        )

    def test_weak_double_talk_never_gets_an_id_and_corrections_keep_exact_key(self):
        local = "e" * 64
        mapping = self.cache.resolve(self.scope, 0, 160000, {"A": (0, 30000, self.a)})
        turns = [
            {"start": 0, "end": 3, "cluster": "A"},
            {"start": 1, "end": 2, "cluster": "B"},
        ]
        words = [
            {"text": "yes", "start": 0.1, "end": 0.6},
            {"text": "yes", "start": 1.1, "end": 1.7},
        ]
        rows = align_words(words, turns, job_id=local, continuity=mapping)
        self.assertEqual(rows[0]["speakerID"], local + ":cluster:A")
        self.assertEqual(
            rows[0]["continuitySpeakerID"], mapping["A"]["continuitySpeakerID"]
        )
        self.assertNotIn("continuitySpeakerID", rows[1])
        self.assertEqual(rows[1]["speakerStatus"], "overlap")

    def test_rejected_trial_cannot_leak_acoustic_reference(self):
        candidate = self.cache.trial()
        candidate.resolve(self.scope, 0, 160000, {"A": (20000, 55000, self.a)})
        self.assertFalse(self.cache.scopes)
