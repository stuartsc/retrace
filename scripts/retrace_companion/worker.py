"""Single owned inference process. Reuses immutable audio results and local-only models."""

from __future__ import annotations

import fcntl
import hashlib
import os
import resource
import tempfile
import time
from copy import deepcopy
from pathlib import Path

from audio_worker.contract import (
    Job,
    JobError,
    decode_window,
    load_result,
    naming_fingerprint,
    publish_result,
    quality_evidence_sha256,
    validate_result as validate_audio_result,
    validate_tail_recovery,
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
            if job.get("processingStage") == "repair":
                request = audio_request(job)
                parsed = Job.parse(request, hashlib.sha256(encode(request)).hexdigest())
                self.repair_baseline(job, parsed)
                if result["speakerEnrichment"].get("qualityEvidenceSHA256") != job["repairQualityEvidenceSHA256"]:
                    raise CompanionError("repair_baseline_mismatch")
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

    def cache(self, stage):
        # An outstanding repair still needs its exact v5 quality receipt.
        # Give newly issued repairs their own recipe so pre-fix confidence
        # flags cannot leak in from an earlier acoustic cache entry.
        version = "v6-repair-word-confidence" if stage == "repair" else "v5-exact-quality"
        recipe = hashlib.sha256(encode({
            "stage": stage,
            "recipe": f"mlx-large-v3-pyannote-exclusive-voices-{version}",
            "pins": Path(__file__).parents[1].joinpath("audio_worker/runtime-pins.json").read_text(),
        })).hexdigest()
        return self.root / "audio-results" / recipe

    def repair_baseline(self, job, parsed):
        expected_text = job.get("repairBaselineSHA256")
        expected_evidence = job.get("repairQualityEvidenceSHA256")
        if not expected_text or not expected_evidence:
            raise CompanionError("repair_baseline_unavailable")
        try:
            baseline = load_result(self.cache("quality") / (parsed.identifier + ".json"), parsed)
            evidence = quality_evidence_sha256(baseline)
        except (OSError, JobError) as error:
            raise CompanionError("repair_baseline_unavailable") from error
        if hashlib.sha256(baseline["text"].encode()).hexdigest() != expected_text or evidence != expected_evidence:
            raise CompanionError("repair_baseline_mismatch")
        return baseline

    def quality(self, parsed, wav):
        from .repair import missing_tail, restore_tail, review_reasons

        started = time.monotonic()
        duration = parsed.sample_count / 16000
        prepared = dict(self.audio.transcribe(wav, duration))
        prepared.pop("tailRecovery", None)
        score = getattr(self.audio, "last_average_logprob", None)
        # A confident first sentence can hide an entirely undecoded last turn.
        # Check it before sealing the quality result. The two bounded crops stay
        # inside this job's lease, with the original audio and speaker map.
        gap = missing_tail(prepared, duration)
        unresolved = False
        if gap:
            try:
                readings = self.audio.read_tail(wav, duration, gap)
            except (TimeoutError, InterruptedError, JobError):
                raise
            except (OSError, RuntimeError, ValueError):
                # The optional crops failed. Keep the valid full-window
                # reading and ask for a separate, leased review instead.
                readings = []
            recovered = restore_tail(prepared, duration, readings)
            unresolved = recovered is prepared
            prepared = dict(recovered, processingSeconds=time.monotonic() - started)
        reasons = review_reasons(prepared, score, faint=getattr(self.audio, "last_faint", False))
        if unresolved:
            reasons.append("disagreement")
        observations = {
            label: (lo + parsed.start_sample, hi + parsed.start_sample, vector)
            for label, (lo, hi, vector) in getattr(self.audio, "clean_embeddings", {}).items()
        }
        mappings = (self.speaker_link(observations) if self.speaker_link else
                    self.continuity.resolve(scope_for(parsed, self.audio.pins), parsed.start_sample,
                                            parsed.start_sample + parsed.sample_count, observations))
        words = prepared.pop("words")
        # Persist only the original intervals, suggestions and opaque continuity IDs.
        fields = ("start", "end", "cluster", "candidateName", "personID", "score")
        turns = [{k: turn.get(k) for k in fields} for turn in prepared.pop("turns")]
        segments = align_words(words, turns, job_id=parsed.identifier, continuity=mappings)
        evidence = {"averageLogprob": score, "turns": turns, "continuity": mappings}
        tail = prepared.pop("tailRecovery", None)
        if tail is not None:
            # Attribution strips recogniser whitespace. No other change to
            # the observed near words can enter the receipt.
            observed_tail = [dict(word, text=word["text"].strip()) for word in words[tail["prefixWordCount"]:]]
            try:
                published_tail = validate_tail_recovery(tail, prepared["text"], segments, duration)
            except JobError:
                pass
            else:
                if published_tail == observed_tail:
                    evidence["tailRecovery"] = tail
        return {
            "jobID": parsed.identifier, "storeID": parsed.store_id, "source": parsed.source, "status": "complete",
            "startMilliseconds": parsed.start_ms, "endMilliseconds": parsed.end_ms, "sampleCount": parsed.sample_count,
            "segments": segments,
            "models": self.audio.pins, "automaticNamesCalibrated": False,
            "totalSeconds": time.monotonic() - started,
            "processPeakResidentBytes": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
            **prepared, **parsed.result_identity, "reviewReasons": reasons,
            "qualityEvidence": evidence,
        }

    def repair(self, parsed, wav, baseline):
        from .repair import accept_repair, overlaps, review_reasons

        started = time.monotonic()
        evidence = baseline["qualityEvidence"]
        fields = ("text", "language", "unplacedWords", "processingSeconds")
        original = {key: baseline[key] for key in fields}
        original["words"] = [word for row in baseline["segments"] for word in row["words"]]
        original["turns"] = evidence["turns"]
        self.audio.permit_repair_gain = parsed.source == "system" and not overlaps(evidence["turns"])
        candidate, score = self.audio.repair(wav, parsed.sample_count / 16000, deepcopy(original))
        result = deepcopy({key: value for key, value in baseline.items() if key != "qualityEvidence"})
        accepted = bool(candidate.get("words")) and accept_repair(original, candidate, evidence["averageLogprob"], score)
        if accepted:
            # The quality receipt describes the previous reading. Keep the
            # recording-level warnings, then score the words we actually send.
            # An improved mean alone cannot vouch for every token.
            original_reasons = baseline.get("reviewReasons", ())
            selected = dict(candidate, turns=evidence["turns"])
            reasons = review_reasons(selected, score, faint="faint" in original_reasons)
            for reason in ("overlap", "uncertainName", "disagreement"):
                if reason in original_reasons and reason not in reasons:
                    reasons.append(reason)
            if "lowConfidence" not in reasons and any(
                word.get("asrProbability") is None for word in selected["words"]
            ):
                reasons.append("lowConfidence")
            result["reviewReasons"] = reasons
            result.update({key: candidate[key] for key in fields})
            result["segments"] = align_words(candidate["words"], evidence["turns"], job_id=parsed.identifier,
                                             continuity=evidence["continuity"])
        result.update(
            repairDisposition="accepted" if accepted else "retained",
            repairBaselineSHA256=hashlib.sha256(baseline["text"].encode()).hexdigest(),
            repairQualityEvidenceSHA256=quality_evidence_sha256(baseline),
            totalSeconds=baseline["totalSeconds"] + time.monotonic() - started,
            processPeakResidentBytes=max(baseline["processPeakResidentBytes"],
                                         resource.getrusage(resource.RUSAGE_SELF).ru_maxrss),
        )
        return result

    def speaker(self, job):
        from .repair import preview_disagrees

        speaker = job["speaker"]
        stage = job.get("processingStage", "quality")
        preview = speaker["firstPassText"] if speaker.get("firstPassSourceIdentity", speaker["sourceIdentity"]) == speaker["sourceIdentity"] else None
        request = audio_request(job)
        data = encode(request)
        audio_id = hashlib.sha256(data).hexdigest()
        parsed = Job.parse(request, audio_id)
        baseline = self.repair_baseline(job, parsed) if stage == "repair" else None
        publish_file(self.root / "audio-jobs" / (audio_id + ".job.json"), data)
        cache = self.cache(stage)
        cache.mkdir(mode=0o700, exist_ok=True)
        destination = cache / (audio_id + ".json")
        if destination.exists():
            result = load_result(destination, parsed)
        else:
            with tempfile.TemporaryDirectory(prefix="retrace-companion-") as directory:
                wav = Path(directory) / "window.wav"
                decode_window(parsed, self.root / "objects", wav)
                if self.audio is None:
                    self.audio = OutlookBackend(self.outlook, local_governed=self.local_governed, threads=self.threads)
                result = self.repair(parsed, wav, baseline) if baseline is not None else self.quality(parsed, wav)
                validate_audio_result(result, parsed)
                publish_result(cache, audio_id, result)
        reasons = list(result["reviewReasons"])
        tail = None
        if stage == "repair":
            proof = job["repairQualityEvidenceSHA256"]
            if result.get("repairQualityEvidenceSHA256") != proof or result.get("repairBaselineSHA256") != job["repairBaselineSHA256"]:
                raise CompanionError("repair_baseline_mismatch")
        else:
            proof = quality_evidence_sha256(result)
            tail = result["qualityEvidence"].get("tailRecovery")
        # The same PCM may have several Live hypotheses. Check only the
        # exact request interval, after the acoustic cache read and outside
        # its evidence digest, for either an accepted or a retained reading.
        if "disagreement" not in reasons and preview_disagrees(preview, result["text"]):
            reasons.append("disagreement")
        return {
            "reviewReasons": reasons,
            "qualityEvidenceSHA256": proof,
            **({"tailRecovery": tail} if tail is not None else {}),
            **({"repairDisposition": result["repairDisposition"]} if baseline is not None else {}),
            **({"source": speaker["source"]} if "source" in speaker else {}),
            "sourceIdentity": speaker["sourceIdentity"],
            "firstPassSHA256": hashlib.sha256(speaker["firstPassText"].encode()).hexdigest(),
            "enhancedText": result["text"], "turns": result["segments"], "automaticNamesCalibrated": False,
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


def _require_drained(db, error):
    if db.execute("SELECT 1 FROM execution_owner LIMIT 1").fetchone():
        raise CompanionError("execution_unjoined") from error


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
                    if work["request"].get("processingStage") == "repair":
                        # Expose absent/foreign evidence on this host's queue before
                        # launching the leased child. The child rechecks at use.
                        processor.repair_baseline(work["request"], native)
                        result = supervised(queue, work, outlook)
                        queue.complete(work["jobID"], encode(result))
                    else:
                        pins = decode(Path(__file__).parents[1].joinpath("audio_worker/runtime-pins.json").read_bytes(), 16384)
                        trial = processor.continuity.trial()
                        with link(trial, scope_for(native, pins), native.start_sample,
                                  native.start_sample + native.sample_count) as descriptor:
                            result = supervised(queue, work, outlook, speaker_fd=descriptor)
                        queue.complete(work["jobID"], encode(result))
                        # Only a completed quality claim teaches new continuity.
                        processor.continuity = trial
                else:
                    result = processor.process(work["jobID"], work["request"])
                    queue.complete(work["jobID"], encode(result))
            except WorkerFault as fault:
                _require_drained(queue.db, fault)
                report_worker_state(queue.db, "unavailable", fault.reason)
                next_check = time.monotonic() + 60
                queue.fail(work["jobID"], fault.reason)
            except Exception as error:
                _require_drained(queue.db, error)
                # Never expose paths, model diagnostics or captured text through status.
                reason = (
                    str(error)
                    if isinstance(error, CompanionError)
                    else type(error).__name__
                )
                queue.fail(work["jobID"], reason)
            finally:
                # A failed stop must leave the running fence in place, even
                # when a privacy tombstone arrived during the final handoff.
                queue.db.execute("""INSERT OR IGNORE INTO privacy_execution_joined
                    SELECT job_id FROM privacy_jobs WHERE job_id=? AND retired=0
                    AND NOT EXISTS(SELECT 1 FROM execution_owner)""", (work["jobID"],))
        if once:
            return
        if not work:
            time.sleep(1)
