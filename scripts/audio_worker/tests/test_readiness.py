import hashlib
import json
import os
import re
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from audio_worker import outlook_backend, readiness


class ReadinessTests(unittest.TestCase):
    def test_remote_repair_checks_full_pins_without_opening_the_speaker_runtime(self):
        project = Path("/authored/primary")
        pins = {"models": {}}
        lock = object()
        with (
            patch.dict(os.environ),
            patch.object(sys, "path", sys.path.copy()),
            patch.object(readiness, "verify_environment", return_value=lock) as checks,
            patch.object(outlook_backend, "preflight", return_value=pins) as preflight,
            patch.object(outlook_backend, "configure_torch_runtime") as torch,
        ):
            backend, actual = readiness.load_backend(project, repair_only=True, threads=1)
            checks.assert_called_once_with()
            preflight.assert_called_once_with(project, backend.cache, local_governed=False)
            self.assertIs(actual, lock)
            self.assertIs(backend.pins, pins)
            self.assertTrue(callable(backend.repair))
            self.assertFalse(hasattr(type(backend), "transcribe"))
            self.assertFalse(hasattr(type(backend), "library"))
            self.assertNotIn(str(project), sys.path)
            self.assertEqual(os.environ["OMP_NUM_THREADS"], "1")
            torch.assert_not_called()
            for options in ({}, {"local": True, "repair_only": True}):
                backend, _ = readiness.load_backend(project, threads=2, **options)
                self.assertIsInstance(backend, outlook_backend.OutlookBackend)
                torch.assert_called_once_with(2)
                torch.reset_mock()

    def test_repair_only_rejects_environment_model_and_thread_mismatches(self):
        project = Path("/authored/primary")
        with (
            patch.dict(os.environ),
            patch.object(readiness, "verify_environment") as checks,
            patch.object(outlook_backend, "preflight") as preflight,
            patch.object(outlook_backend, "configure_torch_runtime") as torch,
        ):
            checks.side_effect = readiness.WorkerFault("dependency_mismatch")
            with self.assertRaisesRegex(readiness.WorkerFault, "dependency_mismatch"):
                readiness.load_backend(project, repair_only=True)
            preflight.assert_not_called()
            checks.side_effect = None
            preflight.side_effect = outlook_backend.JobError("model_bytes_changed")
            with self.assertRaisesRegex(readiness.WorkerFault, "model_mismatch"):
                readiness.load_backend(project, repair_only=True)
            preflight.side_effect = None
            with self.assertRaisesRegex(readiness.WorkerFault, "model_mismatch"):
                readiness.load_backend(project, repair_only=True, threads=0)
            torch.assert_not_called()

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
