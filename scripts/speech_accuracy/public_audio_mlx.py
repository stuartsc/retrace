"""Measure the deployed quality ASR recipe on the pinned public Australian audio."""

from collections import Counter
import hashlib
from importlib.metadata import version
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from speech_accuracy.public_audio_eval import DIGITS, HERE, ROOT, convert, fail_unless, file_sha, prepare, scores, with_quiet_probes
from speech_accuracy.score import align, tokens


def opening_words(clips, hypotheses):
    """Separate numeral rendering from a leading addition or an unaligned opening."""
    counts = Counter()
    for (_, _, reference, _), text in zip(clips, hypotheses, strict=True):
        ref, hyp = tokens(reference), tokens(text)
        ref_digits = [DIGITS.get(w, w) for w in ref]
        hyp_digits = [DIGITS.get(w, w) for w in hyp]
        if not hyp:
            counts["empty"] += 1
        elif ref[0] == hyp[0]:
            counts["strict_match"] += 1
        elif ref_digits[0] == hyp_digits[0]:
            counts["digit_format_only"] += 1
        else:
            _, matches = align(ref_digits, hyp_digits)
            if 0 in matches:
                counts["extra_leading_words"] += 1
                counts["number_of_extra_leading_tokens"] += matches[0]
            else:
                counts["opening_unmatched"] += 1
    return {key: counts[key] for key in ("strict_match", "digit_format_only", "extra_leading_words",
                                          "number_of_extra_leading_tokens", "opening_unmatched", "empty")}


def available(scratch):
    free = shutil.disk_usage(scratch).free
    fail_unless(free >= 20 * 1024**3, "The 20 GiB free-space reserve is unavailable")
    return free


def main():
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
    scratch_root = tempfile.gettempdir()
    minimum_free = available(scratch_root)
    worker = ROOT / "scripts/audio_worker"
    lock = json.loads((worker / "runtime-lock.json").read_text())
    fail_unless(file_sha(worker / "runtime-pins.json") == lock["modelPinsSHA256"], "Runtime pins changed")
    packages = {name: version(name) for name in ("mlx-whisper", "mlx", "mlx-metal", "numpy")}
    fail_unless(platform.python_version() == lock["python"] and all(value == lock["packages"][key]["version"] for key, value in packages.items()),
                "Use the project's version-locked worker environment")
    model_name = "mlx-community/whisper-large-v3-mlx"
    pin = json.loads((worker / "runtime-pins.json").read_text())["models"][model_name]
    model = Path.home() / ".cache/huggingface/hub" / ("models--" + model_name.replace("/", "--")) / "snapshots" / pin["revision"]
    for filename, digest in pin["files"].items():
        fail_unless((model / filename).is_file() and file_sha(model / filename) == digest,
                    "The pinned model is missing or changed")

    import mlx_whisper
    import numpy as np

    source = (HERE / "public_audio_sources.json").read_bytes()
    previous = ROOT / "docs/fixtures/release-validation/public-au-asr-20261207.json"
    baseline = json.loads(previous.read_bytes())["measurement"]
    ffmpeg = subprocess.check_output(["ffmpeg", "-version"], text=True).splitlines()[0]
    fail_unless(ffmpeg == baseline["ffmpeg"], "FFmpeg version differs from the comparison")
    fixture_hash = hashlib.sha256(source).hexdigest()
    fail_unless(fixture_hash == baseline["fixture_sha256"], "Public inputs differ from the comparison")
    with tempfile.TemporaryDirectory(prefix="retrace-public-mlx-au-") as folder:
        scratch = Path(folder)
        clips = prepare(json.loads(source), scratch)
        clips, inputs = with_quiet_probes(clips, convert(clips))
        cohorts = list(dict.fromkeys(clip[0] for clip in clips))
        counts = {group: sum(p.stat().st_size // 4 for p, clip in zip(inputs, clips) if clip[0] == group) for group in cohorts}
        fail_unless(counts == baseline["samples_at_16000_hz"], "Decoded sample lengths differ from the comparison")
        hypotheses, languages = [], []
        for index, path in enumerate(inputs):
            minimum_free = min(minimum_free, available(scratch))
            result = mlx_whisper.transcribe(
                np.fromfile(path, dtype="<f4"), path_or_hf_repo=str(model), language=None, task="transcribe",
                verbose=None, word_timestamps=True, condition_on_previous_text=False, hallucination_silence_threshold=2.0,
            )
            fail_unless(isinstance(result.get("text"), str), "Worker returned invalid text")
            hypotheses.append(result["text"])
            languages.append(result.get("language") or "unknown")
            if (index + 1) % 8 == 0:
                print(f"Scored {index + 1}/{len(inputs)} clips", file=sys.stderr, flush=True)
        groups = {}
        for group in cohorts:
            indices = [index for index, clip in enumerate(clips) if clip[0] == group]
            ref = [clips[index] for index in indices]
            hyp = [hypotheses[index] for index in indices]
            groups[group] = {**scores(ref, hyp), "opening_words": opening_words(ref, hyp),
                             "detected_language_counts": dict(sorted(Counter(languages[i] for i in indices).items()))}
        minimum_free = min(minimum_free, available(scratch))
    print(json.dumps({
        "model": model_name, "revision": pin["revision"], "verified_model_sha256": pin["files"],
        "runtime_lock_sha256": file_sha(worker / "runtime-lock.json"), "packages": packages, "python": platform.python_version(),
        "fixture_sha256": fixture_hash, "samples_at_16000_hz": counts, "minimum_observed_free_bytes": minimum_free,
        "ffmpeg": ffmpeg, "previous_measurement_sha256": file_sha(previous),
        "chip": subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
        "macos": platform.mac_ver()[0], "cohorts": groups,
    }, indent=2))


if __name__ == "__main__":
    main()
