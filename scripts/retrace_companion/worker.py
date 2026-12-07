"""Single owned inference process. Reuses immutable audio results and local-only models."""

from __future__ import annotations

import fcntl
import hashlib
import os
import resource
import tempfile
import time
from pathlib import Path

from audio_worker.contract import (
    Job,
    decode_window,
    load_result,
    naming_fingerprint,
    publish_result,
    validate_result as validate_audio_result,
)
from audio_worker.outlook_backend import OutlookBackend
from audio_worker.speakers import align_words
from audio_worker.speaker_continuity import SpeakerContinuity, scope_for

from .contract import (
    CompanionError,
    MAX_RESULT,
    decode,
    encode,
    validate_job,
    validate_result,
)
from .context import LocalRanker, propose_context
from .queue import CompanionQueue, publish_file, read_private


def audio_request(job):
    """Civil-clock placement stays approximate; UUID continuity/sample identity remains exact."""
    source = job["speaker"]
    identity = source["sourceIdentity"]
    start_ms = int(
        identity["approximateOrigin"] + identity["startSample"] * 1000 // 16000
    )
    consumed = 0
    media = []
    for item in source["media"]:
        media.append(
            {
                key: item[key]
                for key in (
                    "sha256",
                    "byteCount",
                    "offsetSamples",
                    "countSamples",
                    "mediaID",
                )
            }
            | {"startMilliseconds": start_ms + consumed * 1000 // 16000}
        )
        consumed += item["countSamples"]
    return {
        "version": 2,
        "storeID": job["sourceStoreID"],
        "source": source.get("source", "microphone"),
        "recordingGeneration": identity["recordingGeneration"],
        "continuityID": identity["continuityID"],
        "startSample": identity["startSample"],
        "startMilliseconds": start_ms,
        "media": media,
    }


class Processor:
    def __init__(self, root, outlook, *, local_governed=False, threads=2):
        self.root = root
        self.outlook = outlook
        self.ranker = LocalRanker()
        self.audio = None
        self.local_governed = local_governed
        self.threads = threads
        self.speaker_link = None
        self.continuity = SpeakerContinuity()

    def process(self, job_id, job):
        validate_job(job)
        destination = self.root / "results" / (job_id + ".json")
        if destination.exists():
            result = decode(read_private(destination, MAX_RESULT), MAX_RESULT)
            validate_result(result, job, job_id)
            return result
        result = {
            "version": 1,
            "jobID": job_id,
            "kind": job["kind"],
            "sourceStoreID": job["sourceStoreID"],
        }
        if job["kind"] == "context":
            result["contextProposal"] = propose_context(job, job_id, rank=self.ranker)
        else:
            result["speakerEnrichment"] = self.speaker(job)
        validate_result(result, job, job_id)
        return result

    def speaker(self, job):
        from .repair import accept_repair, overlaps, preview_disagrees, review_reasons

        speaker = job["speaker"]
        is_repair = job.get("processingStage") == "repair"
        preview = speaker["firstPassText"] if speaker.get("firstPassSourceIdentity", speaker["sourceIdentity"]) == speaker["sourceIdentity"] else None
        request = audio_request(job)
        data = encode(request)
        audio_id = hashlib.sha256(data).hexdigest()
        publish_file(self.root / "audio-jobs" / (audio_id + ".job.json"), data)
        parsed = Job.parse(request, audio_id)
        recipe = hashlib.sha256(
            encode(
                {
                    "stage": job.get("processingStage", "quality"),
                    "recipe": "mlx-large-v3-pyannote-exclusive-voices-v4-review",
                    "pins": Path(__file__)
                    .parents[1]
                    .joinpath("audio_worker/runtime-pins.json")
                    .read_text(),
                }
            )
        ).hexdigest()
        cache = self.root / "audio-results" / recipe
        cache.mkdir(mode=0o700, exist_ok=True)
        destination = cache / (audio_id + ".json")
        if destination.exists():
            result = load_result(destination, parsed)
        else:
            started = time.monotonic()
            with tempfile.TemporaryDirectory(prefix="retrace-companion-") as directory:
                wav = Path(directory) / "window.wav"
                decode_window(parsed, self.root / "objects", wav)
                if self.audio is None:
                    self.audio = OutlookBackend(
                        self.outlook,
                        local_governed=self.local_governed,
                        threads=self.threads,
                    )
                prepared = self.audio.transcribe(wav, parsed.sample_count / 16000)
                score = getattr(self.audio, "last_average_logprob", None)
                reasons = review_reasons(prepared, score, faint=getattr(self.audio, "last_faint", False))
                baseline = hashlib.sha256(prepared["text"].encode()).hexdigest()
                disposition = "retained"
                # A recovery job already carries the quality worker's decision. Compute
                # the acoustic alternative independently of preview spelling or names.
                if is_repair:
                    quality = dict(prepared)
                    try:
                        self.audio.permit_repair_gain = (
                            parsed.source == "system"
                            and not overlaps(quality.get("turns", []))
                        )
                        repaired, repaired_score = self.audio.repair(
                            wav, parsed.sample_count / 16000, quality
                        )
                        repair_key = hashlib.sha256(
                            encode(
                                {
                                    "stage": "repair",
                                    "recipe": "normalised-pcm-v1",
                                    "audio": audio_id,
                                    "qualityRecipe": recipe,
                                }
                            )
                        ).hexdigest()
                        publish_file(
                            self.root / "audio-jobs" / (repair_key + ".candidate.json"),
                            encode({"original": quality, "candidate": repaired}),
                        )
                        if accept_repair(quality, repaired, score, repaired_score):
                            prepared = repaired
                            disposition = "accepted"
                    except Exception:
                        prepared = quality
                observations = {
                    label: (lo + parsed.start_sample, hi + parsed.start_sample, vector)
                    for label, (lo, hi, vector) in getattr(
                        self.audio, "clean_embeddings", {}
                    ).items()
                }
                if self.speaker_link:
                    mappings = self.speaker_link(observations)
                else:
                    mappings = self.continuity.resolve(
                        scope_for(parsed, self.audio.pins),
                        parsed.start_sample,
                        parsed.start_sample + parsed.sample_count,
                        observations,
                    )
                turns = align_words(
                    prepared.pop("words"),
                    prepared.pop("turns"),
                    job_id=audio_id,
                    continuity=mappings,
                )

                result = {
                    "jobID": audio_id,
                    "storeID": parsed.store_id,
                    "source": parsed.source,
                    "status": "complete",
                    "startMilliseconds": parsed.start_ms,
                    "endMilliseconds": parsed.end_ms,
                    "sampleCount": parsed.sample_count,
                    "segments": turns,
                    "models": self.audio.pins,
                    "automaticNamesCalibrated": False,
                    "totalSeconds": time.monotonic() - started,
                    "processPeakResidentBytes": resource.getrusage(
                        resource.RUSAGE_SELF
                    ).ru_maxrss,
                    **prepared,
                    **parsed.result_identity,
                    "reviewReasons": reasons,
                    **({"repairDisposition": disposition, "repairBaselineSHA256": baseline} if is_repair else {}),
                }
                validate_audio_result(result, parsed)
                publish_result(cache, audio_id, result)
        reasons = list(result["reviewReasons"])
        if not is_repair and preview_disagrees(preview, result["text"]):
            reasons.append("disagreement")
        disposition = result.get("repairDisposition", "retained")
        if job.get("repairBaselineSHA256") != result.get("repairBaselineSHA256"):
            disposition = "retained"
        return {
            "reviewReasons": reasons,
            **({"repairDisposition": disposition} if is_repair else {}),
            **(
                {"source": job["speaker"]["source"]}
                if "source" in job["speaker"]
                else {}
            ),
            "sourceIdentity": job["speaker"]["sourceIdentity"],
            "firstPassSHA256": hashlib.sha256(
                job["speaker"]["firstPassText"].encode()
            ).hexdigest(),
            "enhancedText": result["text"],
            "turns": result["segments"],
            "automaticNamesCalibrated": False,
            "modelFingerprint": naming_fingerprint(result),
        }


def run_worker(root, outlook, once=False):
    queue = CompanionQueue(root)
    descriptor = os.open(
        root / ".inference.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600
    )
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise CompanionError("worker_already_running") from error
        from .execution import report_worker_state
        from .worker_health import liveness

        report_worker_state(queue.db, "checking")
        queue.recover_interrupted()
        with liveness(queue):
            serve_queue(queue, outlook, once)
    finally:
        os.close(descriptor)
        queue.close()


def serve_queue(queue, outlook, once):
    from audio_worker.readiness import WorkerFault
    from .execution import report_worker_state
    from .worker_health import check_primary

    root = queue.root
    next_check = 0
    processor = Processor(root, outlook)
    privacy_generation = None
    while True:
        current_generation = queue.db.execute('SELECT count(*) FROM privacy_intervals').fetchone()[0]
        if current_generation != privacy_generation:
            processor.continuity = SpeakerContinuity()
            privacy_generation = current_generation
        if time.monotonic() >= next_check:
            ready = check_primary(queue.db, outlook)
            # Success is bound to the life of this exclusively locked
            # worker; each native child still validates its frozen models.
            next_check = float("inf") if ready else time.monotonic() + 60
        work = queue.claim()
        if work:
            try:
                if work["request"]["kind"] == "speaker":
                    from .execution import supervised

                    publish_file(
                        root / "request-archive" / (work["jobID"] + ".json"),
                        encode(work["request"]),
                    )
                    from .speaker_handoff import link

                    request = audio_request(work["request"])
                    native = Job.parse(
                        request, hashlib.sha256(encode(request)).hexdigest()
                    )
                    pins = decode(
                        Path(__file__)
                        .parents[1]
                        .joinpath("audio_worker/runtime-pins.json")
                        .read_bytes(),
                        16384,
                    )
                    trial = processor.continuity.trial()
                    with link(
                        trial,
                        scope_for(native, pins),
                        native.start_sample,
                        native.start_sample + native.sample_count,
                    ) as descriptor:
                        result = supervised(queue, work, outlook, speaker_fd=descriptor)
                    queue.complete(work["jobID"], encode(result))
                    # Rejected, revoked, crashed and cancelled attempts have no
                    # effect on the acoustic context used by subsequent jobs.
                    processor.continuity = trial
                else:
                    result = processor.process(work["jobID"], work["request"])
                    queue.complete(work["jobID"], encode(result))
            except WorkerFault as fault:
                report_worker_state(queue.db, "unavailable", fault.reason)
                next_check = time.monotonic() + 60
                queue.fail(work["jobID"], fault.reason)
            except Exception as error:
                # Never expose paths, model diagnostics or captured text through status.
                reason = (
                    str(error)
                    if isinstance(error, CompanionError)
                    else type(error).__name__
                )
                queue.fail(work["jobID"], reason)
            finally:
                # The native supervisor has already joined its process group.
                # This final handoff also covers pure-context work and permits
                # cleanup after a tombstone arrived while the child was exiting.
                queue.db.execute("""INSERT OR IGNORE INTO privacy_execution_joined
                    SELECT job_id FROM privacy_jobs WHERE job_id=? AND retired=0""", (work["jobID"],))
        if once:
            return
        if not work:
            time.sleep(1)
