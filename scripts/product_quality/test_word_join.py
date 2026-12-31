import hashlib
import unittest
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from dataclasses import replace

from audio_worker.contract import Job, JobError, RATE
from product_quality.word_join import Read, assemble

STORE = "66f922ef-847a-44b1-96e6-6301b1723814"
GENERATION = "3aa90ed8-904c-420c-9d66-4729c2390e4b"
CLOCK = "af4b7d49-cb31-44f3-a533-d44517f32b32"


def digest(value):
    return hashlib.sha256(str(value).encode()).hexdigest()


def packet(index, labels):
    start = index * 20 * RATE
    half = 25 * RATE // 2
    origin = 2000 + start // 16
    manifest = dict(
        version=2,
        storeID=STORE,
        source="microphone",
        recordingGeneration=GENERATION,
        continuityID=CLOCK,
        startSample=start,
        startMilliseconds=origin,
        media=[
            dict(
                sha256=digest((index, i)),
                byteCount=120,
                mediaID=digest((index, i, "media")),
                startMilliseconds=origin + i * half // 16,
                offsetSamples=i * (5 * RATE // 2),
                countSamples=half,
            )
            for i in range(2)
        ],
    )
    job = Job.parse(manifest, digest(index))
    words = [
        {
            "word": " " + w,
            "start": a - 20 * index,
            "end": b - 20 * index,
            "probability": 0.97,
        }
        for w, a, b in labels
    ]
    raw = {
        "text": "".join(word["word"] for word in words),
        "segments": [{"words": words}],
    }
    return Read(
        job=job,
        pcm=bytes(job.sample_count * 2),
        value=raw,
        keep_start=0 if not index else 45 * RATE // 2,
        keep_end=(45 * RATE // 2 if not index else 45 * RATE),
    )


def labels(joined):
    return [entry.word.text.strip() for entry in joined.words]


class JoinTests(unittest.TestCase):
    def pair(self, right="is", end=22.57, start=22.45):
        earlier = [
            ("Before", 12.4, 12.6),
            ("that", 22.1, 22.28),
            ("is", 22.29, 22.57),
            ("fine", 22.64, 22.84),
        ]
        later = [
            ("that", 22.1, 22.30),
            (right, start, end),
            ("fine", 22.64, 22.84),
            ("after", 28, 28.6),
        ]
        return packet(0, earlier), packet(1, later)

    def test_same_word_straddling_midpoint_once_and_byte_exact_source_slices(self):
        a, b = self.pair()
        # The two independent word centres would include "is" twice.
        projected = assemble([a, b])
        self.assertEqual(labels(projected), ["Before", "that", "is", "fine", "after"])
        first = projected.words[0]
        self.assertEqual(first.job_id, a.job.identifier)
        self.assertEqual(
            [(s.media_id, s.offset, s.count) for s in first.parts],
            [
                (a.job.media[0].media_id, 198400, 1600),
                (a.job.media[1].media_id, 40000, 1600),
            ],
        )
        last = projected.words[-1]
        self.assertEqual(
            (last.job_id, last.parts[0].offset, last.parts[0].count),
            (b.job.identifier, 128000, 9600),
        )
        for entry in projected.words:
            self.assertEqual(
                sum(s.count for s in entry.parts), entry.word.end - entry.word.start
            )

    def test_mirror_drift_does_not_drop_a_word(self):
        a, b = self.pair()
        a.value["segments"][0]["words"][2]["end"] = 22.6
        a.value["segments"][0]["words"][2]["start"] = 22.42
        b.value["segments"][0]["words"][1].update(start=2.35, end=2.58)
        self.assertEqual(
            labels(assemble([a, b])), ["Before", "that", "is", "fine", "after"]
        )

    def test_repetition_is_preserved_and_ambiguous_repetition_refused(self):
        repeat = [("yes", 22.11, 22.26), ("yes", 22.33, 22.49), ("yes", 22.54, 22.72)]
        a, b = packet(0, repeat), packet(1, repeat)
        self.assertEqual(labels(assemble([a, b])), ["yes"] * 3)
        self.assert_refuses([a, packet(1, repeat[1:])])

    def test_no_word_timing_is_assigned_to_an_unknown_term(self):
        a, b = self.pair()
        b.value["text"] += " omitted"
        self.assert_refuses([a, b])
        self.assert_refuses(self.pair(right="isn't"))
        self.assert_refuses(self.pair(right="was"))
        self.assert_refuses(self.pair(start=22.57, end=22.63))

    def test_context_never_authorises_crossing_a_source_boundary(self):
        a, b = self.pair()
        for field, new in (
            ("source", "system"),
            ("recording_generation", STORE),
            ("store_id", CLOCK),
            ("continuity_id", GENERATION),
            ("continuity_id", None),
            ("start_ms", b.job.start_ms - 1),
            ("start_sample", b.job.start_sample + 1),
            ("identifier", a.job.identifier),
        ):
            with self.subTest(field=field):
                self.assert_refuses([a, replace(b, job=replace(b.job, **{field: new}))])
        self.assert_refuses([a, replace(b, pcm=b.pcm[:-2])])
        self.assert_refuses([a, replace(b, keep_start=b.keep_start + 1)])
        self.assert_refuses([b, a])
        self.assert_refuses([a])
        self.assert_refuses([])

    def test_zeroes_outside_the_cross_checked_margin_never_become_words(self):
        a, b = self.pair()
        tail = a.value["segments"][0]["words"]
        tail.append({"word": " phantom", "start": 25, "end": 25, "probability": 1.0})
        a.value["text"] += " phantom"
        projected = assemble([a, b])
        self.assertNotIn("phantom", labels(projected))
        self.assertEqual(projected.unplaced_in_context, 1)
        tail[-1].update(start=22.86, end=22.86)
        tail[-2].update(start=22.41, end=22.50)
        self.assert_refuses([a, b])

    def test_quiet_cut_requires_the_gap_to_exist_in_both_hypotheses(self):
        pair = [("carry", 21.75, 22.1), ("on", 22.9, 23.1)]
        a, b = packet(0, pair), packet(1, pair)
        proof = assemble([a, b]).seams[0]
        self.assertEqual(proof.kind, "pause")
        self.assertLessEqual(abs(proof.sample - 22.5 * RATE), RATE // 50)
        self.assertEqual(assemble(self.pair()).seams[0].kind, "words")

    def test_discarded_word_near_anchors_blocks_both_join_directions(self):
        same = [("carry", 22.10, 22.25), ("on", 22.60, 22.75)]
        self.assert_refuses(
            [packet(0, same + [("please", 22.8, 22.95)]), packet(1, same)]
        )
        self.assert_refuses(
            [packet(0, same), packet(1, [("please", 21.9, 22.02)] + same)]
        )
        self.assert_refuses([packet(0, same + [("no", 24.80, 25.0)]), packet(1, same)])

    def test_loud_timing_gap_only_supports_word_alignment(self):
        pair = [("carry", 21.75, 22.1), ("on", 22.9, 23.1)]
        a, b = packet(0, pair), packet(1, pair)
        loud = b"\xff\x7f" * a.job.sample_count
        self.assertEqual(assemble([replace(a, pcm=loud), b]).seams[0].kind, "words")

    def test_wrong_offset_in_silence_is_not_playback_evidence(self):
        from product_quality.public_windows import _validate_word_mapping, InputError

        inputs = self.pair()
        report = assemble(inputs)
        entry = report.words[-1]
        part = entry.parts[0]
        forged = replace(entry, parts=(replace(part, offset=part.offset + 5),))
        with self.assertRaises(InputError):
            _validate_word_mapping(
                replace(report, words=report.words[:-1] + (forged,)), inputs
            )

    def test_score_never_fuses_distinct_words_from_separate_hypotheses(self):
        from product_quality.public_windows import compare_joins

        pair = [("alpha", 21.75, 22.1), ("meets", 22.9, 23.1)]
        a, b = packet(0, pair), packet(1, pair)
        b.value["segments"][0]["words"][0]["word"] = "alpha "
        b.value["segments"][0]["words"][1]["word"] = "meets"
        stream = iter([a.value, b.value])
        candidates, _ = compare_joins([a, b], lambda _: next(stream), lambda: None)
        self.assertEqual(candidates["timed_join"], ["alpha", "meets"])

    def test_bad_seam_retains_midpoint_and_reports_unavailable(self):
        from product_quality.public_windows import compare_joins

        a, b = self.pair(right="isn't")
        stream = iter([a.value, b.value])
        values, metrics = compare_joins([a, b], lambda _: next(stream), lambda: None)
        self.assertIsNotNone(values["pair_midpoint"])
        self.assertIsNone(values["timed_join"])
        self.assertEqual(metrics["timed_join"]["accuracy_status"], "unproven_word_join")

    def test_a_disputed_edge_is_reported_and_cannot_be_called_agreement(self):
        same = [("carry", 22.10, 22.25), ("on", 22.60, 22.75)]
        a = packet(0, same + [("no", 24.80, 25.0)])
        b = packet(1, [("do", 20.0, 20.15)] + same)
        last = a.value["segments"][0]["words"][-1]
        first = b.value["segments"][0]["words"][0]
        last["probability"] = first["probability"] = 0.89
        proposal = assemble([a, b])
        self.assertEqual(proposal.disputed_edge_labels, 2)
        self.assertFalse(proposal.boundaries_fully_accounted_for)
        last["probability"] = 0.90
        self.assert_refuses([a, b])
        last["probability"] = 0.89
        first["probability"] = None
        self.assert_refuses([a, b])
        self.assertTrue(assemble(self.pair()).boundaries_fully_accounted_for)

    def test_unscorable_join_prints_retained_measurements_and_exits_nonzero(self):
        import io
        import json
        from contextlib import redirect_stdout
        from unittest.mock import patch
        from product_quality import public_windows

        report = {
            "cohorts": {
                "adjacent": {
                    "timed_join": {"accuracy_status": "unproven_word_join"},
                    "pair_midpoint": {"errors": 3},
                },
                "with_gaps": {"timed_join": {"errors": 1}},
            }
        }
        stream = io.StringIO()
        with (
            patch.object(public_windows, "run", return_value=report),
            redirect_stdout(stream),
        ):
            rc = public_windows.main(
                [
                    "score-aac",
                    "--pack-dir",
                    ".",
                    "--aac-root",
                    ".",
                    "--receipt-sha256",
                    digest("fixture"),
                ]
            )
        self.assertEqual(rc, 3)
        self.assertEqual(json.loads(stream.getvalue()), report)

    def test_two_weakly_overlapping_repetitions_do_not_prove_one_event(self):
        same = [("carry", 22.10, 22.25), ("on", 22.60, 22.75)]
        a = packet(0, same + [("yes", 23.05, 23.5)])
        b = packet(1, same + [("yes", 23.48, 24.0)])
        self.assert_refuses([a, b])

    def test_short_label_inside_a_long_one_has_no_agreed_playback_time(self):
        same = [("carry", 22.10, 22.25), ("on", 22.60, 22.75)]
        a = packet(0, same + [("please", 23.1, 23.9)])
        b = packet(1, same + [("please", 23.3, 23.6)])
        proposal = assemble([a, b])
        self.assertEqual(proposal.uncertain_time_matches, 1)
        self.assertFalse(proposal.boundaries_fully_accounted_for)
        self.assertEqual(labels(proposal), ["carry", "on", "please"])

    def assert_refuses(self, readings):
        with self.assertRaises(JobError):
            assemble(readings)


if __name__ == "__main__":
    unittest.main()
