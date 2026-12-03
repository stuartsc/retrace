"""Offline developer experiment, run with a local mlx-whisper environment and model snapshot.

python mlx_paced_preview.py --model /absolute/local/snapshot --output /tmp/new-receipt.json
"""

import argparse
import hashlib
import io
import json
import os
import platform
import re
import time
import wave
from collections import Counter, OrderedDict
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from importlib import metadata
from pathlib import Path
from threading import Condition

RATE = 16_000
BLOCK = 320                       # 20 ms capture callback
LOOKBACK = 6_400                  # 400 ms from detector wake-up
CADENCE = 6_400                   # 400 ms between partials
QUIET = 8_000                     # 500 ms below the gate ends a phrase
MAX_WINDOW = 64_000               # bound every inference to four seconds
SOURCES = ("microphone", "system")
FIXTURE = Path(__file__).resolve().parents[2] / "docs/fixtures/live-preview-onset"


class Requests:
    """One waiting prefix per detected phrase. Prefer an endpoint to another prefix."""

    def __init__(self):
        self.condition = Condition()
        self.pending = OrderedDict()
        self.finished = False
        self.counts = Counter()

    def submit(self, key, window):
        with self.condition:
            if key in self.pending:
                self.counts["supersededPrefixes"] += 1
            elif len(self.pending) >= 4:
                victim = next((k for k, v in self.pending.items() if v[2] == "partial"), None)
                if victim is None:
                    self.counts["dropped_" + window[2]] += 1
                    return
                del self.pending[victim]
                self.counts["dropped_partial"] += 1
            self.pending[key] = window
            self.condition.notify()

    def take(self):
        with self.condition:
            self.condition.wait_for(lambda: self.pending or self.finished)
            return self.pending.popitem(last=False) if self.pending else None

    def close(self):
        with self.condition:
            self.finished = True
            self.condition.notify()


def replay(stereo, np, decode, executor, cold):
    requests, events = Requests(), []
    gate = 10 ** (-52 / 20)
    start_clock = time.perf_counter()
    stats = {"maximumFeedDelaySeconds": 0.0, "quietBlocks": dict.fromkeys(SOURCES, 0), "fedFrames": dict.fromkeys(SOURCES, 0)}

    def produce():
        active, last_voiced, due = [None, None], [0, 0], [0, 0]
        last_endpoint, serial = [0, 0], [0, 0]
        try:
            for start in range(0, len(stereo), BLOCK):
                end = min(len(stereo), start + BLOCK)
                deadline = start_clock + end / RATE
                time.sleep(max(0, deadline - time.perf_counter()))
                stats["maximumFeedDelaySeconds"] = max(stats["maximumFeedDelaySeconds"], time.perf_counter() - deadline)
                for ch, name in enumerate(SOURCES):
                    packet = stereo[start:end, ch]
                    stats["fedFrames"][name] += len(packet)
                    voiced = np.mean(packet * packet) >= gate * gate
                    if voiced:
                        last_voiced[ch] = end
                        if active[ch] is None:
                            serial[ch] += 1
                            active[ch] = max(last_endpoint[ch], start - LOOKBACK)
                            due[ch] = start + CADENCE
                    else:
                        stats["quietBlocks"][name] += 1
                    if active[ch] is None:
                        continue
                    endpoint = end - last_voiced[ch] >= QUIET or end == len(stereo)
                    if end < due[ch] and not endpoint:
                        continue
                    window_start = max(active[ch], end - MAX_WINDOW)
                    requests.submit((ch, serial[ch]), (window_start, end, "endpoint" if endpoint else "partial"))
                    if endpoint:
                        active[ch], last_endpoint[ch] = None, end
                    else:
                        due[ch] += CADENCE
        finally:
            requests.close()

    def consume():
        while (item := requests.take()) is not None:
            (ch, phrase), (start, end, kind) = item
            samples = np.ascontiguousarray(stereo[start:end, ch])
            begin = time.perf_counter()
            words = decode(samples)
            done = time.perf_counter()
            events.append(dict(source=SOURCES[ch], phrase=phrase, kind=kind, frames=[start, end],
                               audioAllZero=not bool(np.any(samples)), coldModelCall=cold and not events,
                               inferenceSeconds=round(done - begin, 6), callbackSeconds=round(done - start_clock, 6), text=words))

    worker = executor.submit(consume)
    try:
        produce()
    finally:
        worker.result()
    return dict(processModelState="cold" if cold else "warm", feed=stats,
                queue=dict(requests.counts), completedCalls=len(events), events=events)


def tokens(text):
    # Accept the fixture's spoken number and currency formats, keeping exact spelling of names and negations.
    words = []
    for token in re.findall(r"[a-z]+|\$?\d+(?:[.,]\d+)*", text.lower()):
        words.extend({"7": ("seven",), "$7": ("seven", "dollars")}.get(token, (token,)))
    return words


def assess(run, labels):
    def overlaps(event, label):
        low, high = event["frames"]
        return event["source"] == label["source"] and low < label["endFrame"] and label["onsetFrame"] < high

    events = run["events"]
    per_utterance = []
    for label in labels:
        onset = label["onsetFrame"] / RATE
        associated = [event for event in events if overlaps(event, label)]
        words = [event for event in associated if tokens(event["text"])]
        expected = tokens(label["text"])
        correct = next((event for event in words if tokens(event["text"])[0] == expected[0]), None)
        final = " ".join(event["text"] for event in associated if event["kind"] == "endpoint").strip()
        wrong = list(dict.fromkeys(event["text"] for event in words if tokens(event["text"])[0] != expected[0]))
        per_utterance.append(dict(source=label["source"], ordinal=label["ordinal"], reference=label["text"],
            firstNonemptyText=words[0]["text"] if words else None,
            firstNonemptyColdModelCall=words[0]["coldModelCall"] if words else None,
            firstNonemptySeconds=round(words[0]["callbackSeconds"] - onset, 6) if words else None,
            firstCorrectText=correct["text"] if correct else None, firstCorrectColdModelCall=correct["coldModelCall"] if correct else None,
            firstCorrectSeconds=round(correct["callbackSeconds"] - onset, 6) if correct else None,
            wrongFirstWordHypotheses=wrong, settledText=final,
            missedSettledWords=list((Counter(expected) - Counter(tokens(final))).elements())))
    def during_source_silence(event):
        time_frame = event["callbackSeconds"] * RATE
        return not any(label["source"] == event["source"] and label["onsetFrame"] <= time_frame < label["endFrame"] for label in labels)
    run["utterances"] = per_utterance
    run["allZeroInputCalls"] = sum(event["audioAllZero"] for event in events)
    run["nonemptyCallsOnAllZeroInput"] = sum(event["audioAllZero"] and bool(tokens(event["text"])) for event in events)
    run["decoderHallucinationExposure"] = "No all-zero window reached the decoder" if run["allZeroInputCalls"] == 0 else "Measured on all-zero input calls"
    run["nonemptyUpdatesWithoutAnyLabelledInputSpeech"] = sum(bool(tokens(event["text"])) and not any(overlaps(event, label) for label in labels) for event in events)
    run["nonemptyPartialsDeliveredDuringSourceSilence"] = sum(event["kind"] == "partial" and bool(tokens(event["text"])) and during_source_silence(event) for event in events)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    for flag in ("HF_HUB_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "TRANSFORMERS_OFFLINE"):
        os.environ[flag] = "1"
    model = args.model.resolve(strict=True)
    config = model / "config.json"
    # Match mlx_whisper.load_models.load_model's actual preference.
    preferred = model / "weights.safetensors"
    weights = preferred if preferred.exists() else model / "weights.npz"
    if not config.is_file() or not weights.is_file() or args.output.exists():
        parser.error("Use an existing local MLX model snapshot and a new output file")
    input_stats = (config.stat(), weights.stat())
    import_started = time.perf_counter()
    import mlx.core as mx
    import mlx_whisper
    import numpy as np
    import_seconds = time.perf_counter() - import_started
    if not mx.metal.is_available() or "gpu" not in str(mx.default_device()).lower():
        raise RuntimeError("This comparison requires the MLX Metal device")
    wav = FIXTURE / "conversation.wav"
    wav_bytes = wav.read_bytes()
    digest = hashlib.sha256(wav_bytes).hexdigest()
    with wave.open(io.BytesIO(wav_bytes), "rb") as stream:
        if (stream.getframerate(), stream.getnchannels(), stream.getsampwidth()) != (RATE, 2, 2):
            raise ValueError("Unexpected authored fixture format")
        raw = stream.readframes(stream.getnframes())
    stereo = np.frombuffer(raw, dtype="<i2").reshape(-1, 2).astype(np.float32) / 32768

    def decode(samples):
        result = mlx_whisper.transcribe(samples, path_or_hf_repo=str(model), language="en", task="transcribe",
            temperature=0.0, initial_prompt=None, condition_on_previous_text=False, word_timestamps=False, verbose=None)
        mx.synchronize()
        return result["text"].strip()

    cpu, clock = time.process_time(), time.perf_counter()
    with ThreadPoolExecutor(max_workers=1) as executor:
        runs = [replay(stereo, np, decode, executor, cold) for cold in (True, False)]
    elapsed, cpu_seconds = time.perf_counter() - clock, time.process_time() - cpu
    oracle_bytes = (FIXTURE / "oracle.json").read_bytes()  # open labels only after both replays finish
    oracle = json.loads(oracle_bytes)
    if (digest != oracle["fileSHA256"] or len(stereo) != oracle["frames"]
            or any(run["feed"]["fedFrames"] != dict.fromkeys(SOURCES, oracle["frames"]) for run in runs)):
        raise ValueError("Fixture no longer matches its authored oracle")
    for run in runs:
        assess(run, oracle["utterances"])
    baseline_file = FIXTURE / "signed-local-windowed-20261203.json"
    baseline = json.loads(baseline_file.read_text())
    if baseline["fixtureSHA256"] != digest:
        raise ValueError("Frozen signed fallback uses a different fixture")
    baseline_rows = baseline["sources"][0]["rows"]
    if preferred.exists() != (weights == preferred) or any(
        (before.st_ino, before.st_size, before.st_mtime_ns) != (after.st_ino, after.st_size, after.st_mtime_ns)
        for before, after in zip(input_stats, (config.stat(), weights.stat()))
    ):
        raise ValueError("Local model files changed during replay")
    with weights.open("rb") as handle:
        weights_hash = hashlib.file_digest(handle, "sha256").hexdigest()
    receipt = dict(schemaVersion=1, measuredAt=datetime.now(timezone.utc).isoformat(timespec="seconds"),
        scope="Exploratory offline paced synthetic dual-source decoder callbacks. No capture devices, app, visible words, representative p95 or energy measurement.",
        fixtureSHA256=digest, oracleSHA256=hashlib.sha256(oracle_bytes).hexdigest(), modelSnapshot=model.name,
        weightsFile=weights.name, weightsSHA256=weights_hash, configSHA256=hashlib.sha256(config.read_bytes()).hexdigest(),
        hardware=mx.device_info()["device_name"],
        machine=platform.machine(), osVersion=platform.mac_ver()[0], gpu=str(mx.default_device()),
        python=platform.python_version(), versions={n: metadata.version(n) for n in ("mlx", "mlx-whisper", "numpy")},
        nice=os.getpriority(os.PRIO_PROCESS, 0), threadLimits={n: os.getenv(n) for n in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "VECLIB_MAXIMUM_THREADS")},
        scriptSHA256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        sampleRate=RATE, detectorRMSdBFS=-52, callbackFrames=BLOCK, lookbackFrames=LOOKBACK, prefixCadenceFrames=CADENCE,
        endSilenceFrames=QUIET, maximumWindowFrames=MAX_WINDOW, maxWaitingRequests=4, sourceOrder=list(SOURCES),
        timings="Callback times start at synthetic first frame. Oracle onset is subtracted only when scoring. The first request of the process-cold replay loads the model. Both channels share one worker; subsequent requests reuse the model.",
        comparison={"receipt": baseline_file.name, "signedSystemOnsetToFirstWordsSeconds": [r["firstWordsSeconds"] for r in baseline_rows],
                    "scope": "The signed local fallback uses Retrace's refusal and governor paths. The MLX process scores callbacks after pacing, outside the app."},
        scoring={"correctFirstWord": "First token of a hypothesis matches the first reference token, ignoring case/punctuation and accepting 7/$7 for seven.",
                 "silence": "A trailing partial can be delivered during source silence while its analysed window still contains earlier speech. Pure digital silence is gated.",
                 "missing": "Missing settled words are the reference-token multiset difference after currency normalisation. Every hypothesis is retained.",
                 "visibleDrawsObserved": 0},
        uniqueSyntheticUtterances=4, importsSeconds=round(import_seconds, 6), pairedReplayWallSeconds=round(elapsed, 6),
        pairedReplayProcessCPUSeconds=round(cpu_seconds, 6), runs=runs)
    with args.output.open("x") as out:
        json.dump(receipt, out, indent=2, ensure_ascii=False, allow_nan=False)
        out.write("\n")


if __name__ == "__main__":
    main()
