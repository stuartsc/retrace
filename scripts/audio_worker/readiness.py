"""Prove that an isolated host can run the signed quality recipe before it owns work."""

from __future__ import annotations

import argparse
import hashlib
import importlib.metadata
import json
import os
import platform
import re
import sys
import wave
from pathlib import Path

from .contract import JobError
from .outlook_backend import OutlookBackend, RepairBackend

HERE = Path(__file__).resolve().parent
REASONS = {
    "dependency_mismatch",
    "runtime_missing",
    "embedding_mismatch",
    "model_mismatch",
    "fixture_failed",
    "worker_offline",
}
# Exit codes are the subprocess contract. No model output or private path escapes.
EXIT_CODES = dict(
    runtime_missing=20,
    dependency_mismatch=21,
    embedding_mismatch=22,
    model_mismatch=23,
    fixture_failed=24,
)


class WorkerFault(Exception):
    def __init__(self, reason):
        if reason not in EXIT_CODES:
            raise ValueError("invalid_fault")
        self.reason = reason
        super().__init__(reason)


def locked_runtime(home=None):
    raw = (HERE / "runtime-lock.json").read_bytes()
    root = (
        home or Path.home()
    ) / "Library/Application Support/Retrace Workers/runtimes"
    return root / hashlib.sha256(raw).hexdigest(), json.loads(raw)


def verify_environment():
    expected, lock = locked_runtime()
    if (
        sys.prefix == sys.base_prefix
        or Path(sys.prefix).resolve() != expected.resolve()
    ):
        raise WorkerFault("runtime_missing")
    if not (expected / ".retrace-ready").is_file():
        raise WorkerFault("runtime_missing")
    if (
        sys.implementation.name != "cpython"
        or platform.python_version() != lock["python"]
        or platform.machine() + "-" + sys.platform != lock["platform"]
    ):
        raise WorkerFault("dependency_mismatch")
    try:
        layout = (expected / "pyvenv.cfg").read_text().lower()
        if not re.search(
            r"^include-system-site-packages\s*=\s*false\s*$", layout, re.M
        ):
            raise WorkerFault("dependency_mismatch")
        for name, item in lock["packages"].items():
            dist = importlib.metadata.distribution(name)
            if dist.version != item["version"] or not Path(
                dist.locate_file("")
            ).resolve().is_relative_to(expected.resolve()):
                raise WorkerFault("dependency_mismatch")
    except (importlib.metadata.PackageNotFoundError, OSError) as error:
        raise WorkerFault("dependency_mismatch") from error
    if (
        hashlib.sha256((HERE / "runtime-pins.json").read_bytes()).hexdigest()
        != lock["modelPinsSHA256"]
    ):
        raise WorkerFault("model_mismatch")
    if (
        hashlib.sha256(
            (HERE.parent / "retrace_companion/runtime-pins.json").read_bytes()
        ).hexdigest()
        != lock["contextPinsSHA256"]
    ):
        raise WorkerFault("model_mismatch")
    return lock


def exercise(backend, lock):
    voice = backend.voices
    if (
        getattr(voice, "_EMBEDDING_MODEL", None) != lock["embeddingModelID"]
        or getattr(voice, "_EMBEDDING_DIM", None) != lock["embeddingDimensions"]
        or lock["embeddingModelID"] not in backend.pins["models"]
    ):
        raise WorkerFault("embedding_mismatch")
    fixture = lock["fixture"]
    clip = HERE / fixture["file"]
    try:
        payload = clip.read_bytes()
    except OSError as error:
        raise WorkerFault("fixture_failed") from error
    if hashlib.sha256(payload).hexdigest() != fixture["sha256"]:
        raise WorkerFault("fixture_failed")
    with wave.open(str(clip), "rb") as sound:
        if (
            sound.getframerate(),
            sound.getnchannels(),
            sound.getsampwidth(),
            sound.getnframes(),
        ) != (16000, 1, 2, fixture["frames"]):
            raise WorkerFault("fixture_failed")
    # The calibration phrase is authored. Its expected outcome is independent
    # of people currently enrolled in Outlook's read-only library.
    library = backend.library
    backend.library = {}
    try:
        result = backend.transcribe(clip, fixture["frames"] / 16000, deterministic=True)
    finally:
        backend.library = library
    words = re.findall(r"[a-z]+", result["text"].lower())
    position = -1
    for expected in fixture["requiredWords"]:
        try:
            position = words.index(expected, position + 1)
        except ValueError as error:
            raise WorkerFault("fixture_failed") from error
    # transcribe() checks for finite 256-dimensional vectors for each actual
    # turn. Requiring a turn prevents empty diarization from passing the probe.
    if not result["words"] or not result["turns"] or not backend.clean_embeddings:
        raise WorkerFault("fixture_failed")


def load_backend(outlook, *, local=False, threads=2, repair_only=False):
    lock = verify_environment()
    os.environ.update(
        HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", PYANNOTE_METRICS_ENABLED="0"
    )
    try:
        # The remote supervisor already exercised full speaker inference before
        # accepting work. Its one-shot retry child reuses the verified turns.
        backend = RepairBackend if repair_only and not local else OutlookBackend
        return backend(outlook, local_governed=local, threads=threads), lock
    except (ImportError, importlib.metadata.PackageNotFoundError) as error:
        raise WorkerFault("dependency_mismatch") from error
    except JobError as error:
        reason = str(error)
        if reason == "runtime_version_changed":
            raise WorkerFault("dependency_mismatch") from error
        if "embedding" in reason:
            raise WorkerFault("embedding_mismatch") from error
        raise WorkerFault("model_mismatch") from error
    except (OSError, ValueError, RuntimeError) as error:
        raise WorkerFault("model_mismatch") from error


def probe(outlook, *, local=False, threads=2):
    backend, lock = load_backend(outlook, local=local, threads=threads)
    try:
        exercise(backend, lock)
    except WorkerFault:
        raise
    except ImportError as error:
        raise WorkerFault("dependency_mismatch") from error
    except Exception as error:
        raise WorkerFault("fixture_failed") from error
    return backend


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--outlook", type=Path, required=True)
    parser.add_argument("--local", action="store_true")
    parser.add_argument("--threads", type=int, choices=range(1, 5), default=2)
    args = parser.parse_args()
    try:
        probe(args.outlook, local=args.local, threads=args.threads)
    except WorkerFault as error:
        return EXIT_CODES[error.reason]
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
