"""Pinned, offline MLX/pyannote adapter on the primary Mac only.

Reuses Outlook's enrollment matching and WAV/tensor decoder. It does not write
Outlook or Retrace databases. Names are suggestions until explicitly confirmed;
the existing cosine thresholds are not a 98% precision calibration.
"""

from __future__ import annotations

import hashlib
import importlib.metadata
import inspect
import json
import math
import os
import sys
import time
from functools import cached_property
from numbers import Real
from pathlib import Path
from typing import Any

from .contract import JobError
from .runtime import configure_torch_runtime
from .speaker_continuity import clean_clips, display_letters, unit


def _hash(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as reader:
        while block := reader.read(1024 * 1024):
            value.update(block)
    return value.hexdigest()


def preflight(
    outlook: Path, cache: Path | None = None, *, local_governed: bool = False
) -> dict[str, Any]:
    role = outlook / "logs/autosync/_role.json"
    if role.stat().st_size > 4096 or json.loads(role.read_text()).get("role") not in (
        {"primary", "capture-only"} if local_governed else {"primary"}
    ):
        raise JobError("not_primary_host")
    pins = json.loads(Path(__file__).with_name("runtime-pins.json").read_text())
    for package, version in pins["packages"].items():
        if importlib.metadata.version(package) != version:
            raise JobError("runtime_version_changed")
    for name, expected in pins["outlook"].items():
        if _hash(outlook / "src/intelligence/audio" / name) != expected:
            raise JobError("outlook_source_changed")
    cache = cache or Path.home() / ".cache/huggingface/hub"
    for name, pin in pins["models"].items():
        root = cache / ("models--" + name.replace("/", "--"))
        for filename, expected in pin["files"].items():
            if _hash(root / "snapshots" / pin["revision"] / filename) != expected:
                raise JobError("model_bytes_changed")
    return pins


def model_snapshot(pins: dict[str, Any], cache: Path, name: str) -> Path:
    return (
        cache
        / ("models--" + name.replace("/", "--"))
        / "snapshots"
        / pins["models"][name]["revision"]
    )


def pinned_pipeline_config(pins: dict[str, Any], cache: Path) -> dict[str, Any]:
    """Remove mutable Hub identifiers from the verified pipeline configuration."""
    import yaml

    configuration = (
        model_snapshot(pins, cache, "pyannote/speaker-diarization-3.1") / "config.yaml"
    )
    config = yaml.safe_load(configuration.read_bytes())
    if config["pipeline"]["name"] != "pyannote.audio.pipelines.SpeakerDiarization":
        raise JobError("pipeline_changed")
    for key, name in (
        ("segmentation", "pyannote/segmentation-3.0"),
        ("embedding", "pyannote/wespeaker-voxceleb-resnet34-LM"),
    ):
        if config["pipeline"]["params"][key] != name:
            raise JobError("pipeline_changed")
        checkpoint = model_snapshot(pins, cache, name) / "pytorch_model.bin"
        if not checkpoint.is_file():
            raise JobError("model_unavailable")
        config["pipeline"]["params"][key] = str(checkpoint)
    return config


def library_fingerprint(library: dict) -> str | None:
    """A deterministic aggregate digest. Embeddings and identities stay on the worker."""
    import numpy as np

    if not library:
        return None
    aggregate = hashlib.sha256(b"Retrace voice reference set v1\0")
    for person in sorted(library):
        vector = np.asarray(library[person], dtype="<f4")
        if vector.shape != (256,) or not np.isfinite(vector).all():
            return None
        identity = person.encode("utf-8")
        aggregate.update(len(identity).to_bytes(4, "big"))
        aggregate.update(identity)
        aggregate.update(vector.tobytes())
    return aggregate.hexdigest()


def speaker_suggestion(match: Any) -> dict[str, Any]:
    score = float(match.confidence)
    if not math.isfinite(score) or not -1.000001 <= score <= 1.000001:
        raise JobError("invalid_similarity")
    # Float32 cosine can exceed one by a few ulps. This tolerance does not
    # change a matching threshold or make the score a calibrated probability.
    score = max(-1.0, min(1.0, score))
    named = (
        match.is_match
        and isinstance(match.canonical_name, str)
        and bool(match.canonical_name.strip())
        and isinstance(match.person_id, str)
        and bool(match.person_id.strip())
    )
    return {
        "candidateName": match.canonical_name if named else None,
        "personID": match.person_id if named else None,
        "score": score,
    }


def timed_words(result: Any, duration: float) -> tuple[list[dict[str, Any]], int]:
    """Preserve the full transcript separately when ASR omits exact word timing."""
    if not isinstance(result, dict) or not isinstance(result.get("segments"), list):
        raise JobError("invalid_model_result")
    words: list[dict[str, Any]] = []
    unplaced = 0
    for segment in result["segments"]:
        if not isinstance(segment, dict) or not isinstance(segment.get("words"), list):
            raise JobError("missing_word_timing")
        for word in segment["words"]:
            if not isinstance(word, dict) or not isinstance(word.get("word"), str):
                raise JobError("invalid_model_word")
            lo, hi = word.get("start"), word.get("end")
            if (
                not isinstance(lo, Real)
                or isinstance(lo, bool)
                or not isinstance(hi, Real)
                or isinstance(hi, bool)
                or not 0 <= lo <= hi <= duration + 0.1
            ):
                raise JobError("invalid_model_timing")
            lo, hi = float(lo), min(float(hi), duration)
            if not word["word"].strip() or hi <= lo:
                unplaced += 1
                continue
            timed = {"text": word["word"], "start": lo, "end": hi}
            probability = word.get("probability")
            if isinstance(probability, Real) and not isinstance(probability, bool) and 0 <= probability <= 1:
                timed["asrProbability"] = float(probability)
            words.append(timed)
            if len(words) > 4096:
                raise JobError("alignment_limit")
    return words, unplaced


class OutlookBackend:
    def __init__(
        self, outlook: Path, *, local_governed: bool = False, threads: int = 2
    ):
        self.cache = (Path.home() / ".cache/huggingface/hub").resolve()
        self.pins = preflight(outlook, self.cache, local_governed=local_governed)
        os.environ["HF_HUB_OFFLINE"] = "1"
        os.environ["TRANSFORMERS_OFFLINE"] = "1"
        os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
        os.environ["PYANNOTE_METRICS_ENABLED"] = "0"
        sys.path.insert(0, str(outlook))
        configure_torch_runtime(threads)

    @cached_property
    def diarizer(self):
        from src.intelligence.audio import retrace_diarizer

        return retrace_diarizer

    @cached_property
    def voices(self):
        from src.intelligence.audio import voice_match

        return voice_match

    @cached_property
    def library(self):
        return self.voices.load_voice_library()

    @cached_property
    def library_digest(self):
        return library_fingerprint(self.library)

    @cached_property
    def pipeline(self):
        """Only quality and the readiness fixture need speaker models or enrolled voices."""
        import torch
        from pyannote.audio import Pipeline
        # Outlook's singleton resolves mutable Hub IDs. Build from the same
        # verified config with all component paths bound to pinned snapshots.
        pipeline = Pipeline.from_pretrained(
            pinned_pipeline_config(self.pins, self.cache),
            token=False,
            cache_dir=str(self.cache),
        )
        if pipeline is None:
            raise JobError("pipeline_unavailable")
        pipeline.to(
            torch.device("mps" if torch.backends.mps.is_available() else "cpu")
        )
        return pipeline

    def repair(
        self, wav: Path, duration: float, original: dict[str, Any]
    ) -> tuple[dict[str, Any], float | None]:
        """One ASR-only retry on conservatively normalised PCM; reuse existing speaker turns."""
        import mlx_whisper
        import numpy as np
        import wave

        # The worker's own decoder creates signed, 16-bit mono PCM. Repair does
        # not need a diarizer, a torch waveform, or access to a voice library.
        with wave.open(str(wav), "rb") as reader:
            count = reader.getnframes()
            if (reader.getparams()[:3] != (1, 2, 16000) or count != round(duration * 16000)
                    or not 0 < count <= 960000):
                raise JobError("invalid_repair_pcm")
            pcm = reader.readframes(count)
        if len(pcm) != count * 2:
            raise JobError("invalid_repair_pcm")
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
        rms = float(np.sqrt(np.mean(samples**2)))
        # With no isolated playback reference in the job, amplification is only
        # defensible on single-voice system audio. A room microphone can carry echo.
        gain = (
            min(8.0, max(1.0, 0.06 / max(rms, 1e-6)))
            if getattr(self, "permit_repair_gain", False)
            else 1.0
        )
        samples = np.clip(samples * gain, -1.0, 1.0)
        started = time.monotonic()
        value = mlx_whisper.transcribe(
            samples,
            path_or_hf_repo=str(
                model_snapshot(
                    self.pins, self.cache, "mlx-community/whisper-large-v3-mlx"
                )
            ),
            language=None,
            task="transcribe",
            verbose=None,
            word_timestamps=True,
            condition_on_previous_text=False,
            temperature=0.0,
            hallucination_silence_threshold=2.0,
        )
        text = value.get("text")
        if not isinstance(text, str) or len(text.encode()) > 128 * 1024:
            raise JobError("invalid_model_text")
        words, unplaced = timed_words(value, duration)
        candidate = dict(
            original,
            text=text,
            words=words,
            unplacedWords=unplaced,
            processingSeconds=original["processingSeconds"]
            + time.monotonic()
            - started,
        )
        return candidate, self.average_logprob(value)

    @staticmethod
    def average_logprob(value):
        scores = [
            item.get("avg_logprob")
            for item in value.get("segments", [])
            if isinstance(item, dict)
        ]
        scores = [
            score
            for score in scores
            if isinstance(score, (float, int)) and math.isfinite(score)
        ]
        return sum(scores) / len(scores) if scores else None

    def transcribe(
        self, wav: Path, duration: float, *, deterministic: bool = False
    ) -> dict[str, Any]:
        import mlx_whisper
        import numpy as np

        started = time.monotonic()
        name = "mlx-community/whisper-large-v3-mlx"
        model = model_snapshot(self.pins, self.cache, name)
        result = mlx_whisper.transcribe(
            str(wav),
            path_or_hf_repo=str(model),
            language="en" if deterministic else None,
            **({"temperature": 0.0} if deterministic else {}),
            task="transcribe",
            verbose=None,
            word_timestamps=True,
            condition_on_previous_text=False,
            hallucination_silence_threshold=2.0,
        )
        self.last_average_logprob = self.average_logprob(result)
        text = result.get("text")
        if not isinstance(text, str) or len(text.encode("utf-8")) > 128 * 1024:
            raise JobError("invalid_model_text")
        words, unplaced = timed_words(result, duration)
        waveform, sample_rate = self.diarizer._load_wav_tensor(wav)
        options = (
            {"return_embeddings": True}
            if "return_embeddings" in inspect.signature(self.pipeline.apply).parameters
            else {}
        )
        output = self.pipeline(
            {"waveform": waveform, "sample_rate": sample_rate}, **options
        )
        if isinstance(output, tuple) and len(output) == 2:
            annotation, embeddings = output
        else:
            annotation, embeddings = (
                getattr(output, "speaker_diarization", None),
                getattr(output, "speaker_embeddings", None),
            )
        if annotation is None or embeddings is None:
            raise JobError("diarization_output_unavailable")
        labels = sorted(annotation.labels())
        if len(labels) > 32:
            raise JobError("speaker_limit")
        matrix = np.asarray(embeddings, dtype="float32")
        if labels and matrix.shape != (len(labels), 256):
            raise JobError("invalid_speaker_embeddings")
        # A short or overlapped turn can give pyannote an empty aggregate (NaN).
        # Only separate, finite embeddings from clean original PCM can identify a voice.
        if sample_rate != 16000 or waveform.shape[0] != 1:
            raise JobError("invalid_speaker_pcm")
        letters = {label: display_letters(index) for index, label in enumerate(labels)}
        # Pyannote's analysis windows can extend beyond the decoded recording.
        # Matching and published turns must use the same real audio interval.
        audio_end = min(duration, waveform.shape[-1] / sample_rate)
        activity = []
        for index, (segment, _, label) in enumerate(annotation.itertracks(yield_label=True)):
            start, end = segment.start, segment.end
            if (index >= 4096 or label not in letters
                    or not isinstance(start, Real) or isinstance(start, bool)
                    or not isinstance(end, Real) or isinstance(end, bool)
                    or not math.isfinite(start) or not math.isfinite(end) or start >= end):
                raise JobError("invalid_diarization_turn")
            if end <= 0 or start >= audio_end:
                continue
            start, end = max(0.0, float(start)), min(audio_end, float(end))
            if math.ceil(start * sample_rate) < math.floor(end * sample_rate):
                activity.append((start, end, letters[label]))
        rms = float(waveform.square().mean().sqrt())
        self.last_faint = 0 < rms < 0.006
        clips = clean_clips(activity, waveform.shape[-1])
        self.clean_embeddings = {}
        matches = {}
        for cluster, (lo, hi) in clips.items():
            if hi - lo < self.pipeline._embedding.min_num_samples:
                continue
            vector = np.asarray(
                self.pipeline._embedding(waveform[None, :, lo:hi]), dtype="float32"
            )
            if vector.shape != (1, 256):
                raise JobError("invalid_speaker_embeddings")
            if not np.isfinite(vector).all() or np.linalg.norm(vector) < 1e-6:
                continue
            normalized = unit(vector[0].tolist())
            self.clean_embeddings[cluster] = (lo, hi, normalized)
            matches[cluster] = speaker_suggestion(
                self.voices.match_embedding(
                    np.asarray(normalized, dtype="float32"), library=self.library
                )
            )
        turns = []
        for start, end, cluster in activity:
            turns.append(
                {
                    "start": start,
                    "end": end,
                    "cluster": cluster,
                    **matches.get(
                        cluster,
                        {"personID": None, "candidateName": None, "score": None},
                    ),
                }
            )
        return {
            "text": text.strip(),
            "language": result.get("language"),
            "words": words,
            "turns": turns,
            "unplacedWords": unplaced,
            "voiceReferenceCount": len(self.library),
            **({"voiceLibraryFingerprint": self.library_digest} if self.library and getattr(self, "library_digest", None) else {}),
            "processingSeconds": time.monotonic() - started,
        }
