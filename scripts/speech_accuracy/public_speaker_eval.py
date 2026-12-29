"""Evaluate speaker suggestions on held-out public VCTK utterances with a private reference library."""

import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from audio_worker.contract import JobError
from audio_worker.speaker_continuity import MODEL, RATE
from speech_accuracy.public_audio_eval import HERE, ROOT, fail_unless, file_sha, member
from speech_accuracy.public_audio_mlx import available
from speech_accuracy.score import Segment, Span, Totals, Turn, claim_report, score_speakers

SPLIT = HERE / "public_speaker_sources.json"
EXISTING = HERE / "public_audio_sources.json"
PINS = ROOT / "scripts/audio_worker/runtime-pins.json"
ROUTES = ("studio", "simulated_8khz_mulaw", "simulated_16kbps_opus")
ENROLMENT_ROUTES = {"studio": ("studio",), "studio-plus-phone": ("studio", "simulated_8khz_mulaw")}
# Pin the original independent utterances so a changed split cannot silently alter the comparison.
FIXED_ENROLMENT_SHA256 = {
    "p326_002_mic1.flac": "c3d1c80d505d6df80653c50c9f51e25c66e29998d18dd2f5d14dc5b447191256",
    "p326_004_mic1.flac": "93d15e04a8ee6a085a3b92043b3d2ec5847718db7ab48dbdbc6a4c465c351875",
    "p326_006_mic1.flac": "5924d6b828109cfed217f1c5fc6da4c0db34008ccfcd15364c19f7648503b4be",
    "p374_002_mic1.flac": "65e9639be76a87285b2e0404470040464f2ea16c84eb8d5c85f6ed2cab155ae9",
    "p374_004_mic1.flac": "f581ec7f23a243e8e1e5f3b16cbf08a936a122f60b63b517c5ecc3a3648efbd9",
    "p374_006_mic1.flac": "d1d28813fc57775dd6c8e8b391142877698c50b26f15b694b3d81b1fc42e75ad",
}


def source_rows():
    spec = json.loads(SPLIT.read_text())
    original = json.loads(EXISTING.read_text())["vctk_members"]
    rows = {name: item for name, item in original.items() if name.endswith("_mic1.flac")}
    extras = spec["extra_members"]
    fail_unless(not (rows.keys() & extras.keys()), "An unknown recording repeats an enrolled source")
    rows.update(extras)
    known, unknown = set(spec["known_speakers"]), set(spec["unknown_speakers"])
    fail_unless(len(known) == len(unknown) == 2 and not known & unknown, "Invalid speaker partition")
    fail_unless(sum(item["length"] for item in rows.values()) <= 15 * 1024**2, "Download budget exceeded")
    files = {}
    for path, item in sorted(rows.items()):
        label = Path(path).name
        speaker, prompt, _ = label.split("_")
        fail_unless(path == f"wav48_silence_trimmed/{speaker}/{label}" and label.endswith("_mic1.flac")
                    and speaker in known | unknown and label not in files, "Unexpected source member")
        enrol = speaker in known and prompt in spec["enrolment_prompts"]
        files[label] = (item, speaker, enrol)
    fail_unless(len({item["sha256"] for item, _, _ in files.values()}) == len(files), "Repeated media")
    fail_unless(all(sum(sp == person and enrol for _, sp, enrol in files.values()) == 3 for person in known),
                "Incomplete prespecified enrolment")
    return spec, files


def prepare(scratch, cache, outlook):
    _, files = source_rows()
    source = scratch / "media"
    source.mkdir()
    def copy_one(pair):
        name, (row, _, _) = pair
        cached = cache / name if cache else None
        if cached and cached.is_file():
            fail_unless(cached.stat().st_size == row["decompressed"], "Unexpected cache file size")
            data = cached.read_bytes()
        else:
            data = member(row)
        fail_unless(hashlib.sha256(data).hexdigest() == row["sha256"], "Public recording hash mismatch")
        (source / name).write_bytes(data)
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(copy_one, files.items()))
    # Give the production adapter only its two pinned source files and a new, empty library root.
    private = scratch / "adapter"
    source_path = Path("src/intelligence/audio")
    (private / source_path).mkdir(parents=True)
    (private / "logs/autosync").mkdir(parents=True)
    (private / "logs/autosync/_role.json").write_text('{"role":"capture-only"}')
    for name, expected in json.loads(PINS.read_text())["outlook"].items():
        path = outlook / source_path / name
        fail_unless(file_sha(path) == expected, "Outlook matching source differs from worker pins")
        shutil.copyfile(path, private / source_path / name)


def recording(source, destination, route):
    args = ["ffmpeg", "-nostdin", "-loglevel", "error", "-threads", "1", "-i", str(source), "-map_metadata", "-1", "-ac", "1"]
    if route == "studio":
        subprocess.run([*args, "-ar", "16000", "-c:a", "pcm_s16le", str(destination)], check=True)
        return
    if route == "simulated_8khz_mulaw":
        encoding = ["-af", "highpass=f=300,lowpass=f=3400", "-ar", "8000", "-c:a", "pcm_mulaw", "-f", "mulaw"]
        decode = ["-f", "mulaw", "-ar", "8000", "-ac", "1"]
    else:
        fail_unless(route == "simulated_16kbps_opus", "Unknown transport simulation")
        encoding = ["-ar", "16000", "-c:a", "libopus", "-b:a", "16k", "-application", "voip", "-f", "ogg"]
        decode = []
    payload = subprocess.run([*args, *encoding, "pipe:1"], capture_output=True, check=True).stdout
    fail_unless(0 < len(payload) < 1024**2, "Unexpected encoded public fixture size")
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-threads", "1", *decode, "-i", "pipe:0",
                    "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", str(destination)], input=payload, check=True)


def frame_count(path):
    with wave.open(str(path), "rb") as wav:
        fail_unless(wav.getparams()[:3] == (1, 2, RATE), "Expected mono 16 kHz worker PCM")
        count = wav.getnframes()
        fail_unless(0 < count <= 30 * RATE and len(wav.readframes(count)) == count * 2, "Invalid public input")
        return count


def enrolment_vectors(backend, scratch, files, mode):
    routes = ENROLMENT_ROUTES[mode]
    experiment = mode == "studio-plus-phone"
    enrolled = {name: (row, person) for name, (row, person, enrol) in files.items() if enrol}
    if experiment:
        fail_unless({name: row["sha256"] for name, (row, _) in enrolled.items()} == FIXED_ENROLMENT_SHA256
                    and all(name.startswith(person + "_") for name, (_, person) in enrolled.items()),
                    "The experiment requires the six fixed enrolment recordings")

    vectors = defaultdict(list)
    independent = Counter()
    for name, (_, person) in enrolled.items():
        values = []
        for route in routes:
            failure = f"Public enrolment requires one clean vector for {name} on {route}"
            try:
                with TemporaryDirectory(dir=scratch, prefix="enrol-") as directory:
                    wav = Path(directory) / "turn.wav"
                    recording(scratch / "media" / name, wav, route)
                    count = frame_count(wav)
                    backend.transcribe(wav, count / RATE)
            except JobError as error:
                if experiment:
                    raise ValueError(failure) from error
                raise
            if len(backend.clean_embeddings) != 1:
                fail_unless(not experiment, failure)
                continue
            vector = next(iter(backend.clean_embeddings.values()))[2]
            if experiment:
                fail_unless(len(vector) == 256 and all(math.isfinite(value) for value in vector) and any(vector),
                            failure)
            values.append(vector)
        if values:
            # The library averages one vector per route, with each complete pair counting as one utterance.
            vectors[person].extend(values)
            independent[person] += 1
    return vectors, independent


def enrol_library(backend, vectors, private):
    # Exercise Outlook's normal model-ID validation, dimension check, normalisation and name lookup.
    import numpy as np
    db = private / "public-evaluation.sqlite"
    with sqlite3.connect(db) as conn:
        conn.execute("CREATE TABLE voice_references(person_id, name, email, embedding, embedding_dim, embedding_model)")
        for person, values in sorted(vectors.items()):
            centre = np.mean(np.asarray(values, dtype="float32"), axis=0)
            fail_unless(centre.shape == (256,) and np.isfinite(centre).all(), "Invalid enrollment centroid")
            conn.execute("INSERT INTO voice_references VALUES (?,?,NULL,?,?,?)",
                         (person, person, centre.astype("<f4").tobytes(), 256, MODEL))
    library = backend.voices.load_voice_library(db)
    fail_unless(set(library) == set(vectors), "Public enrolment failed")
    return library


def scored_segments(result, frames, suggestions=None):
    segments = []
    for row in result["turns"]:
        candidate = row if suggestions is None else suggestions.get(row["cluster"], {})
        span = Span(max(0, round(row["start"] * RATE)), min(frames, round(row["end"] * RATE)))
        if span.length > 0:
            who = candidate.get("personID") if candidate.get("candidateName") else None
            segments.append(Segment(span, [], who, candidate.get("score"), "suggested" if who else "unknown"))
    return segments


def account(acc, turn, segments, threshold):
    frames = turn.span.length
    score_speakers([turn], segments, SimpleNamespace(sample_count=frames), threshold, acc)
    acc.recordings += 1


def summarise(acc):
    fields = ("eligible_enrolled_turns", "excluded_enrolled_turns", "unknown_turns",
              "eligible_turns_without_timed_output", "unknown_turns_without_timed_output")
    return {"held_out_files": acc.recordings, **{k: acc.coverage[k] for k in fields},
            "at_0_55": claim_report(acc.suggestions, acc.coverage), "at_0_65": claim_report(acc.names, acc.coverage)}


class ObserveSpeakerOutput:
    """Observe the aggregate at the real model return boundary without replacing any predictions."""

    def __init__(self, real):
        self.real = real
        self.aggregate_issue = None

    def __getattr__(self, name):
        return getattr(self.real, name)

    def __call__(self, *args, **kwargs):
        import numpy as np
        result = self.real(*args, **kwargs)
        annotation, vectors = result if isinstance(result, tuple) else (result.speaker_diarization, result.speaker_embeddings)
        labels = annotation.labels()
        matrix = np.asarray(vectors)
        self.aggregate_issue = None
        if labels and matrix.shape != (len(labels), 256):
            self.aggregate_issue = "wrong_aggregate_shape"
        elif labels and not np.isfinite(matrix).all():
            self.aggregate_issue = "nonfinite_aggregate_of_expected_shape"
        return result


def evaluate(scratch, enrolment_mode="studio"):
    import numpy as np
    from audio_worker.outlook_backend import speaker_suggestion
    from audio_worker.readiness import load_backend
    spec, files = source_rows()
    for name, (row, _, _) in files.items():
        fail_unless(file_sha(scratch / "media" / name) == row["sha256"], "Source changed before scoring")
    worker_source = file_sha(ROOT / "scripts/audio_worker/outlook_backend.py")
    backend, _ = load_backend(scratch / "adapter", local=True, threads=1)
    backend.pipeline = ObserveSpeakerOutput(backend.pipeline)
    backend.library = {}
    fail_unless(backend.voices.MATCH_THRESHOLD == 0.65 and backend.voices.LIKELY_THRESHOLD == 0.55,
                "The prespecified outlook thresholds changed")
    threshold = backend.voices.MATCH_THRESHOLD
    min_free = available(scratch)
    source_lengths = {}
    vectors, independent = enrolment_vectors(backend, scratch, files, enrolment_mode)
    fail_unless(set(vectors) == set(spec["known_speakers"]), "An enrolled studio reader had no clean sample")
    library = enrol_library(backend, vectors, scratch)
    backend.library = library
    cohorts = {}
    for route in ROUTES:
        metrics, absent = Totals(), Totals()
        delta = 0
        unknown_long = 0
        failures = Counter()
        aggregate_issues = Counter()
        for name, (_, person, enrol) in files.items():
            if enrol:
                continue
            min_free = min(min_free, available(scratch))
            wav = scratch / "turn.wav"
            recording(scratch / "media" / name, wav, route)
            count = frame_count(wav)
            original = source_lengths.setdefault(name, count)
            delta = max(delta, abs(count - original))
            fail_unless(delta <= 2 and (count > 3 * RATE) == (original > 3 * RATE), "Transport changed turn timing")
            try:
                result = backend.transcribe(wav, count / RATE)
            except JobError as error:
                if str(error) != "invalid_speaker_embeddings":
                    raise
                failures["enrolled" if person in library else "unknown"] += 1
                # A failed job contributes an abstention. Never reuse the previous clip's identities.
                result = {"turns": []}
            issue = backend.pipeline.aggregate_issue
            if issue:
                aggregate_issues[issue] += 1
                if result["turns"] and backend.clean_embeddings:
                    aggregate_issues["independent_clean_embeddings_returned"] += 1
                print(f"{route} public fixture {name}: {issue}", file=sys.stderr, flush=True)
            wav.unlink()
            ref = Turn(Span(0, count), "enrolled" if person in library else "unknown",
                       person if person in library else None, True)
            unknown_long += int(ref.kind == "unknown" and count > 3 * RATE)
            account(metrics, ref, scored_segments(result, count), threshold)
            if person in library:
                # Same Australian test voice becomes an impostor against the other reader only.
                others = {key: vector for key, vector in library.items() if key != person}
                claims = {cluster: speaker_suggestion(backend.voices.match_embedding(np.asarray(vector, dtype="float32"),
                                                                                    library=others))
                          for cluster, (_, _, vector) in (backend.clean_embeddings.items() if result["turns"] else ())}
                account(absent, Turn(Span(0, count), "unknown", None, True), scored_segments(result, count, claims), threshold)
        cohorts[route] = {**summarise(metrics), "unknown_turns_over_three_seconds": unknown_long,
                          "max_sample_length_difference_from_studio": delta,
                          "worker_rejected_embeddings": dict(failures), "observed_aggregate_issues": dict(aggregate_issues),
                          "australian_leave_own_voice_out": {k: v["unknown_false_claim_rate"]
                                                               for k, v in summarise(absent).items() if k.startswith("at_")}}
        print(f"{route}: scored {metrics.recordings} public turns", file=sys.stderr, flush=True)
    return {"model": MODEL, "model_sha256": backend.pins["models"][MODEL]["files"]["pytorch_model.bin"],
            "worker_source_sha256": worker_source,
            "verified_outlook_matcher_sha256": backend.pins["outlook"]["voice_match.py"],
            "runtime_lock_sha256": file_sha(ROOT / "scripts/audio_worker/runtime-lock.json"),
            "split_sha256": file_sha(SPLIT), "base_manifest_sha256": file_sha(EXISTING),
            "primary_library_size": len(library), "held_out_unknown_voices": len(spec["unknown_speakers"]),
            "enrolment_mode": enrolment_mode, "enrolment_routes": list(ENROLMENT_ROUTES[enrolment_mode]),
            "enrolment_utterances_offered": sum(enrol for _, _, enrol in files.values()),
            "enrolment_independent_utterances_used_by_speaker": dict(sorted(independent.items())),
            "enrolment_clean_vectors_used": sorted(len(rows) for rows in vectors.values()),
            "enrolment_clean_vectors_used_by_speaker": {person: len(rows) for person, rows in sorted(vectors.items())},
            "minimum_observed_free_bytes": min_free, "profiles_enabled": 0, "cohorts": cohorts}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--outlook-code", type=Path, help="Local Outlook source tree containing the two pinned Python adapters")
    parser.add_argument("--media-cache", type=Path, help="Optional directory of checksum-matching public FLACs")
    parser.add_argument("--enrolment-mode", choices=ENROLMENT_ROUTES, default="studio",
                        help="Use studio only by default, or pair studio with simulated phone audio for enrolment")
    parser.add_argument("--evaluate", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.evaluate:
        print(json.dumps(evaluate(args.evaluate, args.enrolment_mode), indent=2))
        return
    if not args.outlook_code:
        parser.error("--outlook-code is required")
    parent = Path(os.getenv("TMPDIR", "/tmp"))
    available(parent)
    with TemporaryDirectory(dir=parent, prefix="retrace-public-speakers-") as tmp:
        scratch = Path(tmp)
        prepare(scratch, args.media_cache, args.outlook_code)
        env = {"PATH": os.environ["PATH"], "HOME": str(Path.home()), "TMPDIR": str(scratch), "PYTHONDONTWRITEBYTECODE": "1",
               "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "PYANNOTE_METRICS_ENABLED": "0",
               "HF_HUB_DISABLE_TELEMETRY": "1", "HF_HUB_DISABLE_IMPLICIT_TOKEN": "1", "HF_TOKEN_PATH": str(scratch / "no-token"),
               "OMP_NUM_THREADS": "1", "OPENBLAS_NUM_THREADS": "1", "NUMBA_CACHE_DIR": str(scratch / "numba"),
               "MPLCONFIGDIR": str(scratch / "mpl")}
        denied = [Path.home() / "outlook/data", Path.home() / "Library/Application Support/Retrace", args.outlook_code.resolve() / "data"]
        profile = "(version 1)(allow default)(deny network*)(deny file-read* file-write* " + " ".join(
            "(subpath " + json.dumps(str(d)) + ")" for d in denied) + ")"
        subprocess.run(["/usr/bin/nice", "-n", "15", "/usr/bin/sandbox-exec", "-p", profile, sys.executable, "-Bs",
                        str(Path(__file__).resolve()), "--evaluate", str(scratch), "--enrolment-mode", args.enrolment_mode],
                       check=True, cwd=scratch, env=env)


if __name__ == "__main__":
    main()
