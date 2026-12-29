"""Measure supervised quality and repair on a pinned, authored 15-second AAC fixture."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import sys
import tempfile
import time
import uuid

# Isolated Python excludes the script directory and PYTHONPATH. Use this
# checkout's worker packages when the benchmark is run by file path.
if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from audio_worker.readiness import HERE, REASONS, WorkerFault
from retrace_companion import execution, privacy, worker, worker_health
from retrace_companion.contract import CompanionError, encode, validate_job
from retrace_companion.queue import CompanionQueue, publish_file, read_private
from retrace_companion.speaker_handoff import link

FIXTURE_SHA256 = "6d51031d81a13ec803dbad48ff8f0d018cdefe0657d24b250e0d30c9634615a5"
DURATION = 15
SAMPLE_RATE = 16_000
SAMPLES = DURATION * SAMPLE_RATE
MAX_INPUT_BYTES = 1024 * 1024
ADAPTERS = Path("src/intelligence/audio")
OFFLINE_ENV = {
    "HF_HUB_OFFLINE": "1",
    "TRANSFORMERS_OFFLINE": "1",
    "HF_HUB_DISABLE_TELEMETRY": "1",
    "PYANNOTE_METRICS_ENABLED": "0",
    "PYTHONDONTWRITEBYTECODE": "1",
}
EXPECTED_WORDS = (
    "the blue proposal is still a draft do not approve the payment the green proposal "
    "was approved yesterday please open the exact document and check the final amount "
    "before sending a reply"
).split()


class BenchmarkError(ValueError):
    def __init__(self, reason, phase="setup"):
        super().__init__(reason)
        self.phase = phase


class BenchmarkParser(argparse.ArgumentParser):
    def error(self, message):
        raise BenchmarkError("invalid_arguments", "arguments")


@contextmanager
def phase(name):
    try:
        yield
    except (BenchmarkError, WorkerFault) as error:
        raise BenchmarkError(str(error), name) from None
    except CompanionError as error:
        reason = str(error)
        if reason not in {"execution_failed", "execution_expired", "execution_unjoined",
                           "repair_baseline_unavailable", "repair_baseline_mismatch"}:
            reason = "operation_failed"
        raise BenchmarkError(reason, name) from None
    except Exception:
        raise BenchmarkError("operation_failed", name) from None



@contextmanager
def private_environment():
    previous_env = {key: os.environ.get(key) for key in (*OFFLINE_ENV, "TMPDIR")}
    previous_tempdir = tempfile.tempdir
    previous_umask = os.umask(0o077)
    try:
        os.environ.update(OFFLINE_ENV)
        # Recompute the scratch location before providing a private child TMPDIR.
        tempfile.tempdir = None
        with tempfile.TemporaryDirectory(prefix="retrace-authored-supervised-") as directory:
            root = Path(directory)
            child_tmp = root / "tmp"
            child_tmp.mkdir(mode=0o700)
            os.environ["TMPDIR"] = str(child_tmp)
            tempfile.tempdir = str(child_tmp)
            yield root
    finally:
        tempfile.tempdir = previous_tempdir
        os.umask(previous_umask)
        for key, value in previous_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read_fixture(path):
    content = read_private(path, MAX_INPUT_BYTES)
    if sha256(content) != FIXTURE_SHA256:
        raise BenchmarkError("fixture_digest")
    return content


def isolate_outlook(outlook, private, pins):
    data = outlook / "data"
    if outlook.is_symlink() or data.is_symlink() or not data.is_dir() or next(data.iterdir(), None) is not None:
        raise BenchmarkError("outlook_data_not_empty")

    # Only the pinned adapter source reaches the child. Package initializers,
    # metadata and the caller's data directory stay outside its import root.
    (private / ADAPTERS).mkdir(parents=True)
    (private / "data").mkdir()
    roles = private / "logs/autosync"
    roles.mkdir(parents=True)
    (roles / "_role.json").write_bytes(b'{"role":"primary"}')
    for name, expected in pins.items():
        content = read_private(outlook / ADAPTERS / name, MAX_INPUT_BYTES)
        if sha256(content) != expected:
            raise BenchmarkError("outlook_adapter_digest")
        (private / ADAPTERS / name).write_bytes(content)


def make_job(content):
    store = str(uuid.uuid4())
    origin = 1_798_566_900_000
    return {
        "version": 1,
        "kind": "speaker",
        "processingStage": "quality",
        "sourceStoreID": store,
        "observedAt": origin,
        "speaker": {
            "source": "microphone",
            "sourceIdentity": {
                "recordingGeneration": str(uuid.uuid4()),
                "continuityID": str(uuid.uuid4()),
                "approximateOrigin": origin,
                "startSample": 0,
                "sampleCount": SAMPLES,
                "sampleRate": SAMPLE_RATE,
            },
            "firstPassText": "Retrace installation authored fixture",
            "firstPassReferences": [{
                "version": 1,
                "nativeStoreID": store,
                "source": "microphone",
                "rowID": 1,
                "snapshotSHA256": sha256(b"Retrace approved studio installation fixture"),
            }],
            "media": [{
                "sha256": sha256(content),
                "byteCount": len(content),
                "mediaID": sha256(b"authored worker verification fixture"),
                "offsetSamples": 0,
                "countSamples": SAMPLES,
                "sourceStartSample": 0,
            }],
        },
    }


def make_repair(job, quality):
    return dict(job, processingStage="repair",
                repairBaselineSHA256=sha256(quality["enhancedText"].encode()),
                repairQualityEvidenceSHA256=quality["qualityEvidenceSHA256"])


def normalized_words(value):
    return re.findall(r"[^\W_]+", value.casefold())


def measure_words(enrichment):
    if normalized_words(enrichment["enhancedText"]) != EXPECTED_WORDS:
        raise BenchmarkError("authored_transcript_words")
    turns = enrichment["turns"]
    if enrichment["automaticNamesCalibrated"] is not False or any(
        turn.get("candidateName") is not None
        or turn.get("personID") is not None
        or turn.get("speakerStatus") not in {"unknown", "overlap"}
        for turn in turns
    ):
        raise BenchmarkError("authored_naming_policy")
    words = [word for turn in turns for word in turn.get("words", [])]
    if [normalized_words(word["text"]) for word in words] != [[word] for word in EXPECTED_WORDS]:
        raise BenchmarkError("authored_timed_words")
    previous = 0
    for word in words:
        start, end = word["start"], word["end"]
        if type(start) not in (int, float) or type(end) not in (int, float) or not previous <= start < end <= DURATION:
            raise BenchmarkError("authored_word_timing")
        previous = start
    timed = [[word["text"], word["start"], word["end"]] for word in words]
    return {"timedWords": len(words), "missingWords": 0, "missingTimings": 0,
            "turns": len(turns), "timedWordsSHA256": sha256(encode(timed))}


def check_repair(quality, repair):
    disposition = repair.get("repairDisposition")
    if disposition not in ("accepted", "retained") or repair.get("qualityEvidenceSHA256") != quality["qualityEvidenceSHA256"]:
        raise BenchmarkError("repair_evidence")
    if disposition == "retained" and measure_words(quality)["timedWordsSHA256"] != measure_words(repair)["timedWordsSHA256"]:
        raise BenchmarkError("repair_changed_retained_words")
    return disposition


def claim_job(queue, job, content):
    validate_job(job)
    data = encode(job)
    job_id = sha256(data)
    privacy.register(queue, job_id, data)
    queue.publish_object(sha256(content), content, job_id=job_id)
    execution.grant(queue.db, job_id, {"attempt": sha256(job_id.encode()), "issuedAt": time.time(),
                                       "seconds": execution.MAX_LEASE})
    queue.publish(job_id, data)
    claim = queue.claim()
    if claim is None or claim["jobID"] != job_id or claim["request"] != job:
        raise BenchmarkError("job_claim")
    publish_file(queue.root / "request-archive" / (job_id + ".json"), data)
    return claim


def finish_job(queue, job_id, result):
    if queue.db.execute("SELECT 1 FROM execution_owner").fetchone() is not None:
        raise BenchmarkError("execution_owner")
    if not execution.permitted(queue.db, job_id):
        raise BenchmarkError("execution_expired")
    data = encode(result)
    queue.complete(job_id, data)
    if queue.result(job_id) != data:
        raise BenchmarkError("result_readback")
    queue.acknowledge(job_id, sha256(data))
    if queue.status(job_id)["state"] != "acknowledged" or queue.result(job_id) != data:
        raise BenchmarkError("result_acknowledgement")


def clock():
    children = resource.getrusage(resource.RUSAGE_CHILDREN)
    return time.perf_counter(), children.ru_utime + children.ru_stime


def timings_since(started):
    wall, child_cpu = clock()
    return {"elapsedSeconds": wall - started[0], "childCPUSeconds": child_cpu - started[1]}


def run_job(queue, outlook, pins, job, content):
    stage = job["processingStage"]
    with phase(stage):
        started = clock()
        claim = claim_job(queue, job, content)
        request = worker.audio_request(job)
        parsed = worker.Job.parse(request, sha256(encode(request)))
        if stage == "repair":
            # Match queue service's early exact-cache check. The child checks again at use.
            worker.Processor(queue.root, outlook).repair_baseline(job, parsed)
            result = execution.supervised(queue, claim, outlook)
        else:
            scope = worker.scope_for(parsed, pins)
            with link(worker.SpeakerContinuity(), scope, parsed.start_sample, parsed.start_sample + parsed.sample_count) as fd:
                result = execution.supervised(queue, claim, outlook, speaker_fd=fd)
        finish_job(queue, claim["jobID"], result)
        enrichment = result["speakerEnrichment"]
        return enrichment, {**measure_words(enrichment), **timings_since(started)}


def display_job(receipt):
    return receipt | {key: round(receipt[key], 3) for key in ("elapsedSeconds", "childCPUSeconds")}


def summarize(receipts):
    return {
        "jobs": len(receipts),
        "elapsedSeconds": round(sum(job["elapsedSeconds"] for job in receipts), 3),
        "childCPUSeconds": round(sum(job["childCPUSeconds"] for job in receipts), 3),
        "timedWordsSHA256": sha256(encode([job["timedWordsSHA256"] for job in receipts])),
    }


def measure(fixture, outlook, runs):
    with phase("fixture"):
        content = read_fixture(fixture)
    with phase("setup"):
        pins = json.loads((HERE / "runtime-pins.json").read_bytes())
    with private_environment() as root:
        with phase("outlook"):
            private = root / "outlook"
            isolate_outlook(outlook, private, pins["outlook"])
        with phase("setup"):
            queue = CompanionQueue(root / "queue")
        pairs = []
        dispositions = {"retained": 0, "accepted": 0}
        try:
            with worker_health.liveness(queue):
                with phase("readiness"):
                    started = clock()
                    ready = worker_health.check_primary(queue.db, private)
                    state = execution.worker_status(queue.db)
                    if not ready or state["state"] != "ready":
                        reason = state.get("reason")
                        raise BenchmarkError(reason if reason in REASONS else "fixture_failed")
                    readiness = {"ready": True, **display_job(timings_since(started))}
                for _ in range(runs):
                    job = make_job(content)
                    quality, quality_receipt = run_job(queue, private, pins, job, content)
                    with phase("repair"):
                        retry = make_repair(job, quality)
                    repair, repair_receipt = run_job(queue, private, pins, retry, content)
                    with phase("repair"):
                        dispositions[check_repair(quality, repair)] += 1
                    pairs.append({"quality": quality_receipt, "repair": repair_receipt})
        finally:
            queue.close()
    return {
        "status": "passed",
        "runs": runs,
        "fixtureSamples": SAMPLES,
        "expectedWords": len(EXPECTED_WORDS),
        "readiness": readiness,
        "quality": summarize([pair["quality"] for pair in pairs]),
        "repair": summarize([pair["repair"] for pair in pairs]) | {
            "linked": len(pairs), "accepted": dispositions["accepted"], "retained": dispositions["retained"],
        },
        "pairs": [{stage: display_job(receipt) for stage, receipt in pair.items()} for pair in pairs],
    }


def main(argv=None):
    parser = BenchmarkParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--fixture", type=Path, required=True, help="The digest-pinned authored 15-second AAC")
    parser.add_argument("--outlook", type=Path, required=True, help="Pinned Outlook adapter source with an empty data directory")
    parser.add_argument("--runs", type=int, choices=range(1, 7), required=True, help="Number of quality and repair pairs")
    try:
        args = parser.parse_args(argv)
        report = measure(args.fixture, args.outlook, args.runs)
    except BenchmarkError as error:
        report = {"status": "failed", "phase": error.phase, "reason": str(error)}
    except KeyboardInterrupt:
        report = {"status": "failed", "phase": "benchmark", "reason": "interrupted"}
    except Exception:
        report = {"status": "failed", "phase": "benchmark", "reason": "operation_failed"}
    print(json.dumps(report, sort_keys=True, allow_nan=False))
    return 0 if report["status"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
