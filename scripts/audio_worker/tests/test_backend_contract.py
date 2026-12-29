"""Model-output boundary checks; native inference has a separate explicit receipt."""

import unittest
import json
import tempfile
import sys
import wave
from contextlib import contextmanager
from fractions import Fraction
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from audio_worker.contract import JobError
from audio_worker.outlook_backend import (
    OutlookBackend,
    timed_words,
    pinned_pipeline_config,
    speaker_suggestion,
)


class BackendContractTests(unittest.TestCase):
    @contextmanager
    def tail_recording(self, results, *, channels=1, width=2, rate=16000):
        try:
            import numpy as np
        except ImportError:
            self.skipTest("requires NumPy from the audio worker runtime")
        recordings = np.arange(4 * 16000, dtype="<i2")
        with tempfile.TemporaryDirectory() as temporary:
            wav = Path(temporary) / "fixture.wav"
            with wave.open(str(wav), "wb") as writer:
                writer.setparams((channels, width, rate, 0, "NONE", "not compressed"))
                writer.writeframes(recordings.tobytes())
            backend = object.__new__(OutlookBackend)
            backend.pins, backend.cache = {}, Path(".")
            mock_asr = Mock(side_effect=results)
            with (
                patch.dict(sys.modules, {"mlx_whisper": SimpleNamespace(transcribe=mock_asr)}),
                patch("audio_worker.outlook_backend.model_snapshot", return_value=Path("pinned-model")),
            ):
                yield backend, wav, mock_asr, recordings

    def test_tail_reads_two_unamplified_crops_on_the_original_clock(self):
        results = [
            {"text": " Approved.", "language": "en", "segments": [{"words": [
                {"word": " Approved.", "start": start, "end": end, "probability": 0.93}
            ]}]}
            for start, end in ((0.0, 1.37), (0.13, 1.50))
        ]
        with self.tail_recording(results) as (backend, wav, mock_asr, pcm):
            import numpy as np

            backend.permit_repair_gain = True
            readings = backend.read_tail(wav, 4.0, (2.0, 3.5))
            self.assertEqual(len(readings), 2)
            for reading in readings:
                self.assertEqual(reading["text"], "Approved.")
                self.assertEqual(reading["language"], "en")
                self.assertEqual(reading["unplacedWords"], 0)
                self.assertEqual(len(reading["words"]), 1)
                word = reading["words"][0]
                self.assertEqual(word["text"], " Approved.")
                self.assertAlmostEqual(word["start"], 1.88)
                self.assertAlmostEqual(word["end"], 3.25)
                self.assertEqual(word["asrProbability"], 0.93)

            expected_crops = ((30080, 57920, 6400), (28000, 60000, 16000))
            for call, (first, last, pad) in zip(mock_asr.call_args_list, expected_crops, strict=True):
                samples, = call.args
                np.testing.assert_array_equal(samples[:last - first], pcm[first:last].astype(np.float32) / 32768)
                np.testing.assert_array_equal(samples[last - first:], np.zeros(pad, dtype=np.float32))
                self.assertEqual(call.kwargs, {
                    "path_or_hf_repo": "pinned-model", "task": "transcribe", "language": "en",
                    "verbose": None, "word_timestamps": True, "condition_on_previous_text": False,
                    "temperature": 0.0, "hallucination_silence_threshold": 2.0,
                })

    def test_tail_discards_words_crossing_or_wholly_in_padding_without_clamping(self):
        results = [
            {"text": "Real crossing padded", "language": "en", "segments": [{"words": [
                {"word": "Real", "start": 0.3, "end": 0.5},
                {"word": " crossing", "start": real_end - 0.05, "end": real_end + 0.05},
                {"word": " padded", "start": real_end + 0.05, "end": real_end + 0.25},
            ]}]}
            for real_end in (1.62, 1.75)
        ]
        with self.tail_recording(results) as (backend, wav, mock_asr, _):
            readings = backend.read_tail(wav, 4.0, (2.5, 4.0))
            for reading in readings:
                self.assertEqual([word["text"] for word in reading["words"]], ["Real"])
                self.assertEqual(reading["unplacedWords"], 2)
            self.assertEqual([len(call.args[0]) for call in mock_asr.call_args_list], [32320, 44000])

    def test_tail_skips_invalid_spans_and_rejects_incompatible_pcm(self):
        with self.tail_recording([]) as (backend, wav, mock_asr, _):
            for duration, span in ((4.0, (2.8, 4.0)), (4.0, (2.0, 4.1)), (4.0, (float("nan"), 4.0)),
                                   (4.1, (2.0, 4.0)), (61.0, (2.0, 4.0)), (60.0, (2.0, 10.1))):
                with self.subTest(duration=duration, span=span):
                    self.assertEqual(backend.read_tail(wav, duration, span), [])
            mock_asr.assert_not_called()
        for pcm in ({"channels": 2}, {"width": 1}, {"rate": 8000}):
            with self.subTest(pcm=pcm), self.tail_recording([], **pcm) as (backend, wav, mock_asr, _):
                self.assertEqual(backend.read_tail(wav, 4.0, (2.0, 4.0)), [])
                mock_asr.assert_not_called()

    def test_misclassified_silent_tail_cannot_borrow_the_sound_in_its_lookback(self):
        with self.tail_recording([]) as (backend, wav, mock_asr, pcm):
            pcm[32000:] = 0
            with wave.open(str(wav), "wb") as writer:
                writer.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                writer.writeframes(pcm.tobytes())
            self.assertEqual(backend.read_tail(wav, 4.0, (2.0, 4.0)), [])
            mock_asr.assert_not_called()

    def test_tail_rejects_malformed_model_output_and_propagates_inference_failures(self):
        malformed = {"text": "Unusable", "language": "en", "segments": [{}]}
        failure = RuntimeError("authored inference failure")
        with self.tail_recording([malformed, failure]) as (backend, wav, _, _):
            self.assertEqual(backend.read_tail(wav, 4.0, (2.0, 4.0)), [])
            with self.assertRaisesRegex(RuntimeError, "authored inference failure"):
                backend.read_tail(wav, 4.0, (2.0, 4.0))

    @contextmanager
    def decoded_recording(self, turns, frames=171707):
        try:
            import numpy as np
            import torch
        except ImportError:
            self.skipTest("requires the locked audio worker runtime")
        labels = sorted({label for _, _, label in turns})
        tracks = [(SimpleNamespace(start=start, end=end), 0, label) for start, end, label in turns]
        annotation = SimpleNamespace(labels=lambda: labels, itertracks=lambda **_: tracks)
        pipeline = Mock(return_value=(annotation, np.zeros((len(labels), 256))))
        pipeline._embedding.min_num_samples = 24_000
        pipeline._embedding.return_value = np.ones((1, 256), dtype="float32")
        backend = object.__new__(OutlookBackend)
        backend.pins, backend.cache, backend.library, backend.pipeline = {}, Path("."), [], pipeline
        waveform = torch.zeros((1, frames))
        backend.diarizer = SimpleNamespace(_load_wav_tensor=lambda _: (waveform, 16_000))
        backend.voices = Mock()
        backend.voices.match_embedding.return_value = SimpleNamespace(
            is_match=True, canonical_name="Fixture voice", person_id="fixture", confidence=0.8)
        first_word = {"word": "Approve", "start": 0.1, "end": 0.6}
        recognition = {"text": "Approve", "segments": [{"words": [first_word]}], "language": "en"}
        with (
            patch.dict(sys.modules, {"mlx_whisper": SimpleNamespace(transcribe=Mock(return_value=recognition))}),
            patch("audio_worker.outlook_backend.model_snapshot", return_value=Path(".")),
        ):
            yield backend

    def test_clipped_responses_cannot_take_the_middle_speakers_suggestion_or_link(self):
        spans = [(0.031, 0.925, "a"), (3.811, 6.882, "a"), (8.907, 9.97, "a")]
        with self.decoded_recording(spans, 160000) as backend:
            result = backend.transcribe(Path("fixture.wav"), 10.0)
            turns = result["turns"]
            self.assertEqual([(t["start"], t["end"]) for t in turns], [s[:2] for s in spans])
            self.assertEqual([t["candidateName"] for t in turns], [None, "Fixture voice", None])
            self.assertEqual(len({t["cluster"] for t in turns}), 3)
            self.assertEqual(set(backend.clean_embeddings), {turns[1]["cluster"]})
            self.assertEqual(backend.pipeline._embedding.call_count, 1)

    def test_natural_pause_is_not_acoustic_evidence_for_a_short_reply(self):
        for gap in (0.05, 0.5, 0.8):
            with self.subTest(gap=gap), self.decoded_recording(
                    [(0.1, 2.8, "a"), (2.8 + gap, 3.8 + gap, "a")]) as backend:
                a, b = backend.transcribe(Path("fixture.wav"), 10.0)["turns"]
                self.assertNotEqual(a["cluster"], b["cluster"])
                self.assertIsNone(b["candidateName"])
                self.assertNotIn(b["cluster"], backend.clean_embeddings)

    def test_separated_long_responses_must_support_the_same_voice_independently(self):
        spans = [(0.031, 1.82, "a"), (3.592, 7.169, "a")]
        for same in (True, False):
            with self.subTest(same=same), self.decoded_recording(spans, 160000) as backend:
                import numpy as np

                x, y = np.eye(2, 256, dtype="float32")
                backend.pipeline._embedding.side_effect = [x[None], (x if same else y)[None]]
                turns = backend.transcribe(Path("fixture.wav"), 10.0)["turns"]
                self.assertEqual(len(turns), 2)
                self.assertEqual(turns[0]["cluster"] == turns[1]["cluster"], same)
                self.assertEqual(len(backend.clean_embeddings), 1 if same else 2)
                self.assertEqual(backend.pipeline._embedding.call_count, 2)

    def test_pathological_fragmentation_cannot_exceed_the_wire_limit_or_authorise_a_name(self):
        spans = [(0.1, 1.8, "a")] + [(2.8+i, 2.9+i, "a") for i in range(32)]
        with self.decoded_recording(spans, 560000) as backend:
            turns = backend.transcribe(Path("fixture.wav"), 35.0)["turns"]
            self.assertEqual(len(turns), 33)
            self.assertLessEqual(len({t["cluster"] for t in turns}), 32)
            self.assertTrue(all(t["candidateName"] is None for t in turns))
            self.assertFalse(backend.clean_embeddings)

    def test_wholly_padded_turns_leave_real_turn_timing_and_recognised_words_intact(self):
        real = (0.03096875, 10.72971875)
        turns = [(*real, "original"), (10.93221875, 10.96596875, "after")]
        with self.decoded_recording(turns) as backend:
            result = backend.transcribe(Path("fixture.wav"), 171707 / 16000)
            self.assertEqual(result["words"], [{"text": "Approve", "start": 0.1, "end": 0.6}])
            self.assertEqual([(t["start"], t["end"]) for t in result["turns"]], [real])
            self.assertEqual(result["turns"][0]["candidateName"], "Fixture voice")
            self.assertEqual(set(backend.clean_embeddings), {result["turns"][0]["cluster"]})
            backend.voices.match_embedding.assert_called_once()

    def test_crossing_turns_use_only_the_original_sample_range(self):
        turns = [(-4.0, 0.25, "first"), (2.5, 7.0, "second")]
        for frames, duration, expected_end in ((48_000, 4.0, 3.0), (64_000, 3.0, 3.0)):
            with self.subTest(frames=frames), self.decoded_recording(turns, frames) as backend:
                result = backend.transcribe(Path("fixture.wav"), duration)
                self.assertEqual([(t["start"], t["end"]) for t in result["turns"]],
                                 [(0.0, 0.25), (2.5, expected_end)])
                self.assertTrue(all(t["candidateName"] is None for t in result["turns"]))
                backend.pipeline._embedding.assert_not_called()
                backend.voices.match_embedding.assert_not_called()

    def test_recognised_words_survive_when_no_turn_overlaps_a_recorded_sample(self):
        turns = [(-1.0, 0.0, "first"), (10.7316875, 11.9, "second"), (0.0, 0.000001, "third")]
        with self.decoded_recording(turns) as backend:
            result = backend.transcribe(Path("fixture.wav"), 171707 / 16000)
            self.assertEqual(result["text"], "Approve")
            self.assertEqual(result["words"], [{"text": "Approve", "start": 0.1, "end": 0.6}])
            self.assertEqual(result["turns"], [])
            self.assertFalse(backend.clean_embeddings)
            backend.voices.match_embedding.assert_not_called()

    def test_invalid_turns_are_rejected_even_outside_the_recorded_audio(self):
        for start, end in ((0.0, float("inf")), (float("nan"), 0.5), (14.0, 13.0),
                           (-1.0, -1.0), (None, 1.0), (False, 0.5)):
            with self.subTest(start=start, end=end), self.decoded_recording([(start, end, "a")]) as backend:
                with self.assertRaisesRegex(JobError, "invalid_diarization_turn"):
                    backend.transcribe(Path("fixture.wav"), 171707 / 16000)

    def test_discarded_model_turns_count_towards_the_input_limit(self):
        with self.decoded_recording([(20.0, 21.0, "a")] * 4097) as backend:
            with self.assertRaisesRegex(JobError, "invalid_diarization_turn"):
                backend.transcribe(Path("fixture.wav"), 171707 / 16000)

    def test_empty_aggregate_keeps_words_and_uses_only_an_independent_clean_voice(self):
        try:
            import numpy as np
            import torch
        except ImportError:
            self.skipTest("requires the locked audio worker runtime")
        short = SimpleNamespace(start=0.0, end=0.5)
        clean = SimpleNamespace(start=1.0, end=3.0)
        annotation = SimpleNamespace(labels=lambda: ["first", "second"],
                                     itertracks=lambda **_: [(short, 0, "first"), (clean, 0, "second")])
        pipeline = Mock(return_value=(annotation, np.full((2, 256), np.nan)))
        pipeline._embedding.min_num_samples = 24_000
        backend = object.__new__(OutlookBackend)
        backend.pins, backend.cache, backend.library, backend.pipeline = {}, Path("."), [], pipeline
        backend.diarizer = SimpleNamespace(_load_wav_tensor=lambda _: (torch.zeros((1, 48_000)), 16_000))
        backend.voices = Mock()
        backend.voices.match_embedding.return_value = SimpleNamespace(
            is_match=True, canonical_name="Fixture voice", person_id="fixture", confidence=0.8)
        recognition = {"text": "Keep these words", "segments": [], "language": "en"}
        mlx = SimpleNamespace(transcribe=lambda *args, **kwargs: recognition)
        with patch.dict(sys.modules, {"mlx_whisper": mlx}), patch("audio_worker.outlook_backend.model_snapshot", return_value=Path(".")):
            pipeline._embedding.return_value = np.ones((1, 256), dtype="float32")
            result = backend.transcribe(Path("fixture.wav"), 3.0)
            self.assertEqual(result["text"], "Keep these words")
            self.assertEqual([t["candidateName"] for t in result["turns"]], [None, "Fixture voice"])
            self.assertEqual(set(backend.clean_embeddings), {"B"})
            self.assertTrue(np.isfinite(backend.voices.match_embedding.call_args.args[0]).all())
            backend.voices.match_embedding.reset_mock()
            pipeline._embedding.return_value = np.full((1, 256), np.nan)
            unknown = backend.transcribe(Path("fixture.wav"), 3.0)
            self.assertEqual(unknown["text"], "Keep these words")
            self.assertTrue(all(t["candidateName"] is None for t in unknown["turns"]))
            self.assertFalse(backend.clean_embeddings)
            backend.voices.match_embedding.assert_not_called()
            pipeline.return_value = (annotation, np.zeros((2, 192)))
            with self.assertRaisesRegex(JobError, "invalid_speaker_embeddings"):
                backend.transcribe(Path("fixture.wav"), 3.0)

    def test_pipeline_consumes_explicit_snapshot_files_despite_cache_overrides(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            names = [
                "pyannote/speaker-diarization-3.1",
                "pyannote/segmentation-3.0",
                "pyannote/wespeaker-voxceleb-resnet34-LM",
            ]
            pins = {"models": {name: {"revision": "a" * 40} for name in names}}
            snapshots = [
                root / ("models--" + name.replace("/", "--")) / "snapshots" / ("a" * 40)
                for name in names
            ]
            for snapshot in snapshots:
                snapshot.mkdir(parents=True)
            (snapshots[0] / "config.yaml").write_text(
                json.dumps(
                    {
                        "pipeline": {
                            "name": "pyannote.audio.pipelines.SpeakerDiarization",
                            "params": {"segmentation": names[1], "embedding": names[2]},
                        },
                        "params": {"clustering": {"threshold": 0.7045654963945799}},
                    }
                )
            )
            for snapshot in snapshots[1:]:
                (snapshot / "pytorch_model.bin").write_bytes(b"authored path fixture")
            with patch.dict(
                "os.environ",
                {"HF_HUB_CACHE": str(root / "wrong"), "HF_HOME": str(root / "other")},
            ):
                config = pinned_pipeline_config(pins, root)
            for key, snapshot in zip(("segmentation", "embedding"), snapshots[1:]):
                self.assertEqual(
                    config["pipeline"]["params"][key],
                    str(snapshot / "pytorch_model.bin"),
                )
            self.assertEqual(
                config["params"]["clustering"]["threshold"], 0.7045654963945799
            )
            (snapshots[1] / "pytorch_model.bin").unlink()
            with self.assertRaisesRegex(JobError, "model_unavailable"):
                pinned_pipeline_config(pins, root)

    def test_unnamed_matches_remain_unknown_and_float_roundoff_is_bounded(self):
        unnamed = SimpleNamespace(
            is_match=True,
            canonical_name=None,
            person_id="p1",
            confidence=1.0000001192092896,
        )
        self.assertEqual(
            speaker_suggestion(unnamed),
            {"candidateName": None, "personID": None, "score": 1.0},
        )
        named = SimpleNamespace(
            is_match=True, canonical_name="Stuart", person_id="p1", confidence=0.8
        )
        self.assertEqual(speaker_suggestion(named)["candidateName"], "Stuart")
        for score in (float("nan"), float("inf"), 1.001, -1.01):
            named.confidence = score
            with (
                self.subTest(score=score),
                self.assertRaisesRegex(JobError, "invalid_similarity"),
            ):
                speaker_suggestion(named)

    def test_native_real_scalar_timestamps_are_normalized_to_json_floats(self):
        words, _ = timed_words(
            {
                "segments": [
                    {
                        "words": [
                            {
                                "word": "Yes",
                                "start": Fraction(1, 10),
                                "end": Fraction(1, 2),
                            }
                        ]
                    }
                ]
            },
            1.0,
        )
        self.assertEqual(words, [{"text": "Yes", "start": 0.1, "end": 0.5}])
        self.assertIs(type(words[0]["start"]), float)

    def test_word_timing_preserves_order_and_reports_untimed_punctuation(self):
        result = {
            "text": "Forty two.",
            "segments": [
                {
                    "words": [
                        {"word": "Forty", "start": 0.1, "end": 0.5},
                        {"word": "two", "start": 0.6, "end": 0.9},
                        {"word": ".", "start": 0.9, "end": 0.9},
                    ]
                }
            ],
        }
        words, unplaced = timed_words(result, 1.0)
        self.assertEqual([word["text"] for word in words], ["Forty", "two"])
        self.assertEqual(unplaced, 1)
        self.assertEqual(result["text"], "Forty two.")

    def test_missing_nonfinite_and_out_of_window_timing_is_not_silence(self):
        for result in (
            {},
            {"segments": [{}]},
            {
                "segments": [
                    {"words": [{"word": "Yes", "start": float("nan"), "end": 1.0}]}
                ]
            },
            {"segments": [{"words": [{"word": "Yes", "start": 0, "end": 10}]}]},
        ):
            with self.subTest(result=result), self.assertRaises(JobError):
                timed_words(result, 1.0)
