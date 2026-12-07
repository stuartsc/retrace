import hashlib
import json
import re
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from audio_worker import readiness


class ReadinessTests(unittest.TestCase):
    def test_content_addressed_runtime_pins_each_audio_and_context_dependency(self):
        root, lock = readiness.locked_runtime(Path("/authored/home"))
        self.assertEqual(
            root.name,
            hashlib.sha256(
                (readiness.HERE / "runtime-lock.json").read_bytes()
            ).hexdigest(),
        )
        # The pinned Outlook PCM decoder imports SoundFile, whose arm64 wheel
        # requires both CFFI and pycparser in a clean Retrace environment.
        self.assertTrue({"soundfile", "cffi", "pycparser"}.issubset(lock["packages"]))
        for directory, fingerprint in (
            (readiness.HERE, "modelPinsSHA256"),
            (readiness.HERE.parent / "retrace_companion", "contextPinsSHA256"),
        ):
            raw = (directory / "runtime-pins.json").read_bytes()
            self.assertEqual(lock[fingerprint], hashlib.sha256(raw).hexdigest())
            for name, version in json.loads(raw)["packages"].items():
                canonical = re.sub(r"[-_.]+", "-", name.lower())
                self.assertEqual(lock["packages"][canonical]["version"], version)
        self.assertTrue(
            all(
                item["wheels"]
                and all(re.fullmatch("[a-f0-9]{64}", value) for value in item["wheels"])
                for item in lock["packages"].values()
            )
        )

    def test_wrong_environment_and_content_addressed_wrong_numpy_fail_before_models(
        self,
    ):
        with patch.object(
            readiness, "OutlookBackend", side_effect=AssertionError("model touched")
        ):
            with (
                patch.object(readiness.sys, "prefix", sys.base_prefix),
                self.assertRaisesRegex(readiness.WorkerFault, "runtime_missing"),
            ):
                readiness.probe(Path("/absent"))
            with TemporaryDirectory() as path:
                directory = Path(path)
                (directory / "pyvenv.cfg").write_text(
                    "include-system-site-packages = false"
                )
                (directory / ".retrace-ready").write_text("test")
                lock = {
                    "python": readiness.platform.python_version(),
                    "platform": readiness.platform.machine() + "-" + sys.platform,
                    "packages": {"numpy": {"version": "2.4.6"}},
                }
                with (
                    patch.object(
                        readiness, "locked_runtime", return_value=(directory, lock)
                    ),
                    patch.object(readiness.sys, "prefix", str(directory)),
                    patch.object(
                        readiness.importlib.metadata,
                        "distribution",
                        return_value=SimpleNamespace(version="1.26.4"),
                    ),
                    self.assertRaisesRegex(
                        readiness.WorkerFault, "dependency_mismatch"
                    ),
                ):
                    readiness.probe(Path("/absent"))

    def test_fixture_requires_right_embedding_timed_words_and_diarisation(self):
        _, lock = readiness.locked_runtime()
        loaded_library = {"enrolled": "private reference"}
        calls = []

        def transcribe(clip, duration, *, deterministic):
            self.assertEqual((duration, deterministic), (3, True))
            self.assertEqual(clip, readiness.HERE / "readiness.wav")
            self.assertEqual(backend.library, {})
            calls.append(True)
            return {
                "text": "Blue proposal draft",
                "words": [{"text": "Blue"}],
                "turns": [{}],
            }

        backend = SimpleNamespace(
            clean_embeddings={"A": (0, 24000, [1.0] + [0.0] * 255)},
            voices=SimpleNamespace(
                _EMBEDDING_MODEL=lock["embeddingModelID"], _EMBEDDING_DIM=256
            ),
            pins={"models": {lock["embeddingModelID"]: {}}},
            library=loaded_library,
            transcribe=transcribe,
        )
        readiness.exercise(backend, lock)
        self.assertIs(backend.library, loaded_library)
        backend.voices._EMBEDDING_DIM = 192
        with self.assertRaisesRegex(readiness.WorkerFault, "embedding_mismatch"):
            readiness.exercise(backend, lock)
        self.assertEqual(len(calls), 1)
        backend.voices._EMBEDDING_DIM = 256
        for text, turns in (("Blue draft", [{}]), ("Blue proposal draft", [])):
            backend.transcribe = lambda *a, **k: {
                "text": text,
                "words": [{}],
                "turns": turns,
            }
            with self.assertRaisesRegex(readiness.WorkerFault, "fixture_failed"):
                readiness.exercise(backend, lock)
            self.assertIs(backend.library, loaded_library)
