import os
import socket
import unittest

from audio_worker.speaker_continuity import SpeakerContinuity
from retrace_companion.speaker_handoff import exchange, link


class SpeakerHandoffTests(unittest.TestCase):
    def test_only_opaque_labels_leave_the_owner_and_child_without_response_is_joined(
        self,
    ):
        cache = SpeakerContinuity()
        with (
            link(cache, "e" * 64, 0, 160000) as fd,
            socket.socket(fileno=os.dup(fd)) as channel,
        ):
            labels = exchange(channel, {"A": (0, 24000, [1.0] + [0.0] * 255)})
        self.assertEqual(
            set(labels["A"]), {"continuitySpeakerID", "continuitySpeakerLabel"}
        )
        self.assertEqual(labels["A"]["continuitySpeakerLabel"], "Speaker A")
        with link(cache, "e" * 64, 160000, 320000):
            pass

    def test_real_aac_quality_publish_exposes_opaque_continuity_and_never_raw_vectors(
        self,
    ):
        import hashlib
        import json
        import tempfile
        import shutil
        import subprocess
        from pathlib import Path
        from types import SimpleNamespace
        import test_companion
        from retrace_companion.contract import CompanionError, encode
        from retrace_companion.queue import CompanionQueue
        from retrace_companion.worker import Processor
        from audio_worker.readiness import HERE

        binary = shutil.which("ffmpeg")
        if not binary:
            self.skipTest("ffmpeg is required for the native AAC fixture")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            queue = CompanionQueue(root)
            self.addCleanup(queue.close)
            clip = root / "authored.m4a"
            subprocess.run(
                [
                    binary,
                    "-loglevel",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "anullsrc=r=16000:cl=mono",
                    "-t",
                    "2",
                    "-c:a",
                    "aac",
                    str(clip),
                ],
                check=True,
            )
            data = clip.read_bytes()
            queue.publish_object(hashlib.sha256(data).hexdigest(), data)
            fixture = test_companion.CompanionTests()
            fixture.store = "6a6b46ea-551c-42a5-b760-a8c20a47aa9a"
            job = fixture.speaker_job(data)
            job["speaker"]["sourceIdentity"]["sampleCount"] = 32000
            job["speaker"]["media"][0]["countSamples"] = 32000
            processor = Processor(root, root)
            def v5_cache(stage):
                recipe = hashlib.sha256(encode({
                    "stage": stage,
                    "recipe": "mlx-large-v3-pyannote-exclusive-voices-v5-exact-quality",
                    "pins": (HERE / "runtime-pins.json").read_text(),
                })).hexdigest()
                return root / "audio-results" / recipe
            self.assertEqual(processor.cache("quality"), v5_cache("quality"))
            with self.subTest(cache="repair"):
                self.assertNotEqual(processor.cache("repair"), v5_cache("repair"))
            processor.audio = SimpleNamespace(
                pins=json.loads((HERE / "runtime-pins.json").read_bytes()),
                last_average_logprob=-1.4,
                clean_embeddings={"A": (0, 24000, [1.0] + [0.0] * 255)},
                transcribe=lambda *args: {
                    "text": "blue",
                    "words": [{"text": "blue", "start": 0, "end": 0.3}],
                    "turns": [{"cluster": "A", "start": 0, "end": 1.6}],
                    "processingSeconds": 0.0,
                    "unplacedWords": 0,
                    "voiceReferenceCount": 0,
                    "language": "en",
                },
                repair=lambda *args: self.fail("Quality must not start a repair"),
            )
            answer = processor.process(hashlib.sha256(encode(job)).hexdigest(), job)
            turns = answer["speakerEnrichment"]["turns"]
            self.assertEqual(turns[0]["continuitySpeakerLabel"], "Speaker A")
            self.assertRegex(turns[0]["continuitySpeakerID"], "^[a-f0-9]{64}$")
            self.assertEqual(turns[0]["speakerStatus"], "unknown")
            self.assertNotIn(b"centroid", encode(answer))

            self.assertIn("lowConfidence", answer["speakerEnrichment"]["reviewReasons"])
            proof = answer["speakerEnrichment"]["qualityEvidenceSHA256"]
            self.assertRegex(proof, "^[a-f0-9]{64}$")
            retry = dict(job, processingStage="repair", repairBaselineSHA256=hashlib.sha256(b"blue").hexdigest(),
                         repairQualityEvidenceSHA256=proof)
            # A new process has neither the old centroids nor the quality model's transient scores.
            backend = processor.audio
            processor = Processor(root, root)
            processor.audio = backend
            backend.transcribe = lambda *_: self.fail("Repair repeated transcription or diarisation")
            backend.clean_embeddings = {}
            backend.last_average_logprob = 0.0
            processor.speaker_link = lambda *_: self.fail("Repair attempted a new voice identity")
            def interrupted(*_):
                raise OSError("authored interruption")
            processor.audio.repair = interrupted
            with self.assertRaises(OSError):
                processor.process(hashlib.sha256(encode(retry)).hexdigest(), retry)
            self.assertFalse(list(processor.cache("repair").glob("*.json")))
            self.assertFalse(list(root.rglob("*.candidate.json")))
            def retry_acoustic(wav, duration, original):
                self.assertEqual(original["words"], [{"text":"blue","start":0,"end":.3}])
                return (dict(original, text="blue bird", words=[
                    {"text": "blue", "start": 0, "end": .3, "asrProbability": .95},
                    {"text": "bird", "start": .3, "end": .6, "asrProbability": .96},
                ]), -.2)
            processor.audio.repair = retry_acoustic
            corrected = processor.process(hashlib.sha256(encode(retry)).hexdigest(), retry)["speakerEnrichment"]
            self.assertEqual((corrected["repairDisposition"], corrected["enhancedText"]), ("accepted", "blue bird"))
            self.assertNotIn("lowConfidence", corrected["reviewReasons"])
            self.assertIn("lowConfidence", answer["speakerEnrichment"]["reviewReasons"])
            self.assertEqual(corrected["qualityEvidenceSHA256"], proof)
            self.assertIn("disagreement", corrected["reviewReasons"])
            self.assertEqual(corrected["turns"][0]["continuitySpeakerID"], turns[0]["continuitySpeakerID"])
            self.assertEqual([w["text"] for w in corrected["turns"][0]["words"]], ["blue","bird"])
            backend.repair = lambda *_: self.fail("An accepted replay started a second acoustic retry")
            self.assertEqual(processor.process(hashlib.sha256(encode(retry)).hexdigest(), retry)["speakerEnrichment"], corrected)
            # The media cache does not contain a particular Live reading.
            # Reusing it with the right words or a longer original must not
            # inherit an unrelated mismatch or start another inference.
            for selected in (
                dict(job["speaker"], firstPassText="Blue bird."),
                dict(job["speaker"], firstPassSourceIdentity=dict(
                    job["speaker"]["sourceIdentity"], sampleCount=48000)),
            ):
                alternative = dict(retry, speaker=selected)
                key = hashlib.sha256(encode(alternative)).hexdigest()
                replay = processor.process(key, alternative)["speakerEnrichment"]
                self.assertEqual(replay["qualityEvidenceSHA256"], proof)
                self.assertNotIn("disagreement", replay["reviewReasons"])
                self.assertEqual(replay["enhancedText"], "blue bird")
            quality_file, = processor.cache("quality").glob("*.json")
            quality = json.loads(quality_file.read_bytes())
            self.assertEqual(quality["text"], "blue")
            self.assertEqual(set(quality["qualityEvidence"]), {"turns","continuity","averageLogprob"})
            self.assertNotIn(b"embedding", encode(quality["qualityEvidence"]).lower())
            self.assertNotIn(encode([1.0] + [0.0] * 255), quality_file.read_bytes())
            for field in ("repairBaselineSHA256", "repairQualityEvidenceSHA256"):
                divergent = dict(retry, **{field:hashlib.sha256(b"other").hexdigest()})
                with self.assertRaisesRegex(CompanionError, "repair_baseline_mismatch"):
                    processor.process(hashlib.sha256(encode(divergent)).hexdigest(), divergent)
            unproved = dict(retry)
            del unproved["repairQualityEvidenceSHA256"]
            with self.assertRaisesRegex(CompanionError, "repair_baseline_unavailable"):
                processor.process(hashlib.sha256(encode(unproved)).hexdigest(), unproved)
            quality_file.unlink()
            with self.assertRaisesRegex(CompanionError, "repair_baseline_unavailable"):
                processor.process(hashlib.sha256(encode(retry)).hexdigest(), retry)
