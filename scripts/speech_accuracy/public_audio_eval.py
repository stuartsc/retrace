"""Reproduce the short-clip Australian English check on public, pinned media."""

from __future__ import annotations

import argparse
from array import array
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
from pathlib import Path
import platform
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
from urllib.request import Request, urlopen
import zlib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from speech_accuracy.score import NEGATIONS, align, tokens


ARCHIVE = "https://datashare.ed.ac.uk/server/api/core/bitstreams/535f4286-e54c-4038-838c-a02285e32cb2/content"
ARCHIVE_BYTES = 11747302977
REQUEST_CAP = 20 * 1024 * 1024
ENTITIES = {"stella", "bob", "aberdeen", "jimmy", "george", "wednesday", "sydney", "australia"}
DIGITS = dict(zip("zero one two three four five six seven eight nine".split(), "0123456789"))


def fail_unless(condition, message):
    if not condition:
        raise ValueError(message)


def public_bytes(url, length, *, start=None):
    headers = {"Accept-Encoding": "identity", "User-Agent": "Retrace public speech evaluation/1.0"}
    if start is not None:
        end = start + length - 1
        headers["Range"] = f"bytes={start}-{end}"
        url += f"?range={start}-{end}"
    with urlopen(Request(url, headers=headers), timeout=60) as response:
        if start is not None:
            expected = f"bytes {start}-{end}/{ARCHIVE_BYTES}"
            fail_unless(response.status == 206 and response.headers.get("Content-Range") == expected,
                        "Publisher did not honour the bounded archive range")
        data = response.read(length + 1)
    fail_unless(len(data) == length, "Unexpected response size")
    return data


def member(row):
    compressed = public_bytes(ARCHIVE, row["length"], start=row["start"])
    decoder = zlib.decompressobj(-15)
    data = decoder.decompress(compressed, row["decompressed"] + 1)
    fail_unless(decoder.eof and not decoder.unused_data and len(data) == row["decompressed"],
                "Incomplete or oversized ZIP member")
    fail_unless(hashlib.sha256(data).hexdigest() == row["sha256"], "Corpus member changed")
    return data


def prepare(manifest, scratch):
    files = manifest["vctk_members"]
    words = manifest["commons"]
    size = sum(row["length"] for row in files.values()) + sum(row["size"] for row in words)
    fail_unless(0 < size <= REQUEST_CAP, "Corpus exceeds the evaluation download budget")
    profiles = member(files["speaker-info.txt"]).decode().splitlines()
    australian = {parts[0] for line in profiles if len(parts := line.split()) >= 4 and parts[3] == "Australian"}
    def sentence(path):
        item = Path(path).stem.removesuffix("_mic1")
        speaker = item.split("_")[0]
        fail_unless(speaker in australian, "Publisher did not label this participant Australian")
        audio = scratch / (item + ".flac")
        audio.write_bytes(member(files[path]))
        reference = member(files[f"txt/{speaker}/{item}.txt"]).decode("utf8").strip()
        return "vctk_sentences", speaker, reference, audio

    with ThreadPoolExecutor(max_workers=3) as requests:
        clips = list(requests.map(sentence, sorted(p for p in files if p.endswith(".flac"))))
    for row in words:
        # The public Wikimedia media service asks clients to pace bulk requests.
        time.sleep(6)
        fail_unless(row["url"].startswith("https://upload.wikimedia.org/wikipedia/commons/"),
                    "Unexpected media publisher")
        data = public_bytes(row["url"], row["size"])
        fail_unless(hashlib.sha256(data).hexdigest() == row["sha256"], "Pronunciation recording changed")
        audio = scratch / ("commons_" + row["word"] + ".ogg")
        audio.write_bytes(data)
        clips.append(("commons_words", row["contributor_id"], row["word"], audio))
    return clips


def convert(clips):
    inputs = []
    for _, _, _, audio in clips:
        pcm = audio.with_suffix(".f32")
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-threads", "1", "-i", str(audio),
                        "-ac", "1", "-ar", "16000", "-f", "f32le", str(pcm)], check=True)
        fail_unless(0 < pcm.stat().st_size <= 30 * 16000 * 4 and pcm.stat().st_size % 4 == 0,
                    "Expected a complete mono excerpt of at most 30 seconds")
        inputs.append(pcm)
    return inputs


def with_quiet_probes(clips, inputs):
    """Attenuate four known utterances, leaving source audio and native noise unchanged."""
    selected = {"p326_001", "p326_010", "p374_001", "p374_010"}
    extended_clips, extended_inputs = list(clips), list(inputs)
    for clip, pcm in zip(clips, inputs):
        if pcm.stem not in selected:
            continue
        samples = array("f")
        samples.frombytes(pcm.read_bytes())
        rms = math.sqrt(sum(x * x for x in samples) / len(samples))
        for dbfs in (-45, -55):
            gain = 10 ** (dbfs / 20) / rms
            fail_unless(0 < gain < 1, "Quiet sample must be attenuated")
            quiet = array("f", (sample * gain for sample in samples))
            measured = 10 * math.log10(sum(x * x for x in quiet) / len(quiet))
            fail_unless(abs(measured - dbfs) < 0.01, "Unexpected quiet sample RMS")
            path = pcm.with_name(f"{pcm.stem}_{dbfs}.f32")
            path.write_bytes(quiet.tobytes())
            extended_inputs.append(path)
            extended_clips.append((f"attenuated_{abs(dbfs)}dbfs", *clip[1:]))
    fail_unless(len(extended_inputs) == len(inputs) + 8, "Missing quiet probe")
    return extended_clips, extended_inputs


def scores(clips, hypotheses):
    fail_unless(len(clips) == len(hypotheses), "Missing inference output")
    total = Counter()
    voices = set()
    for (_, speaker, reference, _), hypothesis in zip(clips, hypotheses):
        voices.add(speaker)
        ref, hyp = tokens(reference), tokens(hypothesis)
        fail_unless(bool(ref), "Missing independent reference")
        counts, _ = align(ref, hyp)
        total.update(counts)
        total.update(clips=1, reference_words=len(ref), empty_outputs=int(not hyp),
                     exact_opening_word=int(bool(hyp) and hyp[0] == ref[0]))
        # Written digits and their spoken English equivalents carry the same number.
        _, matches = align([DIGITS.get(w, w) for w in ref], [DIGITS.get(w, w) for w in hyp])
        for index, word in enumerate(ref):
            if word in DIGITS or word in {"half", "million"}:
                category = "number"
            elif word in ENTITIES:
                category = "entity"
            elif word in NEGATIONS or word.endswith("n't"):
                category = "negation"
            else:
                continue
            total[category + "_occurrences"] += 1
            total[category + "_correct"] += int(index in matches)
    edits = sum(total[k] for k in ("deletions", "substitutions", "insertions"))
    return {
        "clips": total["clips"], "source_contributors": len(voices), "reference_words": total["reference_words"],
        "edit_errors": edits, "wer_percent": round(100 * edits / total["reference_words"], 2),
        "substitutions": total["substitutions"], "deletions": total["deletions"], "insertions": total["insertions"],
        "empty_outputs": total["empty_outputs"], "exact_first_word": total["exact_opening_word"],
        "numbers_correct": total["number_correct"], "numbers_in_reference": total["number_occurrences"],
        "entities_correct": total["entity_correct"], "entities_in_reference": total["entity_occurrences"],
        "negations_correct": total["negation_correct"], "negations_in_reference": total["negation_occurrences"],
    }


def compile_runner(scratch):
    library = ROOT / "Vendors/whisper"
    binary = scratch / "public-audio-decode"
    subprocess.run(["xcrun", "clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-I" + str(library / "include"), str(HERE / "public_audio_whisper.c"),
                    "-L" + str(library / "lib"), "-lwhisper", "-Wl,-rpath," + str(library / "lib"),
                    "-o", str(binary)], check=True)
    return binary


def evaluate(binary, model, backend, clips, inputs):
    output = subprocess.run(["nice", "-n", "15", str(binary), str(model), backend, *map(str, inputs)],
                            text=True, capture_output=True, timeout=1800, check=True)
    gpu = "whisper_backend_init_gpu: using Metal backend" in output.stderr
    if backend == "metal":
        fail_unless(gpu, "Whisper did not confirm the Metal compute backend")
    else:
        fail_unless(not gpu and re.search(r"use gpu\s*= 0", output.stderr)
                    and "whisper_backend_init: using BLAS backend" in output.stderr,
                    "Whisper did not confirm CPU and BLAS")
    hypotheses = output.stdout.splitlines()
    fail_unless(len(hypotheses) == len(clips), "Incomplete batch")
    report = {"backend": "Metal" if gpu else "CPU BLAS"}
    for cohort in dict.fromkeys(c[0] for c in clips):
        indices = [i for i, c in enumerate(clips) if c[0] == cohort]
        report[cohort] = scores([clips[i] for i in indices], [hypotheses[i] for i in indices])
    return report


def file_sha(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True, help="existing local GGML Whisper model")
    parser.add_argument("--backend", choices=("cpu", "metal", "both"), default="both")
    args = parser.parse_args()
    fail_unless(args.model.is_file(), "Supply an already-installed Whisper model file")
    source = (HERE / "public_audio_sources.json").read_bytes()
    with TemporaryDirectory(prefix="retrace-public-au-") as folder:
        scratch = Path(folder)
        runner = compile_runner(scratch)
        clips = prepare(json.loads(source), scratch)
        clips, inputs = with_quiet_probes(clips, convert(clips))
        backends = ["cpu", "metal"] if args.backend == "both" else [args.backend]
        results = [evaluate(runner, args.model, b, clips, inputs) for b in backends]
        print(json.dumps({
            "fixture_sha256": hashlib.sha256(source).hexdigest(), "model_sha256": file_sha(args.model),
            "whisper_sha256": file_sha(ROOT / "Vendors/whisper/lib/libwhisper.dylib"),
            "macos": platform.mac_ver()[0],
            "chip": subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
            "ffmpeg": subprocess.check_output(["ffmpeg", "-version"], text=True).splitlines()[0],
            "samples_at_16000_hz": {cohort: sum(p.stat().st_size // 4 for p, c in zip(inputs, clips) if c[0] == cohort)
                                    for cohort in dict.fromkeys(c[0] for c in clips)},
            "runs": results,
        }, indent=2))


if __name__ == "__main__":
    main()
