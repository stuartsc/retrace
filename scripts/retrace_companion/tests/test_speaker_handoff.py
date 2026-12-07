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
        from retrace_companion.contract import encode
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
            processor.audio.repair = lambda wav, duration, original: (dict(original,
                text="blue bird", words=[{"text":"blue", "start":0, "end":.3},
                                        {"text":"bird", "start":.3, "end":.6}]), -.2)
            retry = dict(job, processingStage="repair", repairBaselineSHA256=hashlib.sha256(b"blue").hexdigest())
            corrected = processor.process(hashlib.sha256(encode(retry)).hexdigest(), retry)["speakerEnrichment"]
            self.assertEqual((corrected["repairDisposition"], corrected["enhancedText"]), ("accepted", "blue bird"))
            divergent = dict(retry, repairBaselineSHA256=hashlib.sha256(b"other").hexdigest())
            replay = processor.process(hashlib.sha256(encode(divergent)).hexdigest(), divergent)["speakerEnrichment"]
            self.assertEqual(replay["repairDisposition"], "retained")
