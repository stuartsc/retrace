import hashlib
from pathlib import Path
import time
import unittest
from unittest.mock import patch
import tempfile

from retrace_companion.contract import (
    CompanionError,
    encode,
    validate_job,
    validate_result,
)
from retrace_companion.execution import (
    grant,
    lease_clock,
    heartbeat,
    report_worker_state,
    worker_status,
)
from retrace_companion.queue import CompanionQueue
from retrace_companion.worker import audio_request
from retrace_companion.worker_health import check_primary
import test_companion


class WorkerReadinessTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.queue = CompanionQueue(Path(self.temp.name), max_jobs=512)
        self.addCleanup(lambda: self.queue.close())
        self.fixture = test_companion.CompanionTests()
        self.fixture.store = "6a6b46ea-551c-42a5-b760-a8c20a47aa9a"
        self.content = b"authored test object"
        self.queue.publish_object(
            hashlib.sha256(self.content).hexdigest(), self.content
        )
        heartbeat(self.queue.db)

    def publish(self, job):
        payload = encode(job)
        identifier = hashlib.sha256(payload).hexdigest()
        self.queue.publish(identifier, payload)
        return identifier

    def pending(self, observed, *, repair=False):
        job = self.fixture.speaker_job(self.content, observed)
        if repair:
            job["processingStage"] = "repair"
        return self.publish(job)

    def test_500_pending_while_worker_broken_preserve_attempts_and_context(self):
        now = int(time.time() * 1000)
        ids = [self.pending(now - i * 1000) for i in range(500)]
        report_worker_state(self.queue.db, "unavailable", "dependency_mismatch")
        self.assertIsNone(self.queue.claim())
        self.assertEqual(
            self.queue.db.execute(
                "SELECT count(*) FROM jobs WHERE attempts=0 AND state='pending'"
            ).fetchone()[0],
            500,
        )
        self.assertEqual(worker_status(self.queue.db)["reason"], "dependency_mismatch")
        with self.assertRaisesRegex(CompanionError, "lease_worker_unavailable"):
            grant(
                self.queue.db,
                ids[0],
                {"attempt": "c" * 64, "issuedAt": time.time(), "seconds": 60},
            )
        context = self.publish(self.fixture.job(observed=now))
        self.assertEqual(self.queue.claim()["jobID"], context)
        heartbeat(self.queue.db)
        report_worker_state(self.queue.db, "ready")
        self.assertEqual(self.queue.claim()["jobID"], ids[0])

    def test_fourth_eligible_claim_is_oldest_and_streak_survives_reopening(self):
        now = int(time.time() * 1000)
        oldest = self.pending(now - 6_000_000)
        newer_old = self.pending(now - 5_000_000)
        recent = [self.pending(now - i) for i in range(4)]
        repair = self.pending(now + 100, repair=True)
        report_worker_state(self.queue.db, "ready")
        self.assertEqual([self.queue.claim()["jobID"] for _ in range(3)], recent[:3])
        self.queue.close()
        self.queue = CompanionQueue(Path(self.temp.name))
        self.assertEqual(
            [self.queue.claim()["jobID"] for _ in range(4)],
            [oldest, recent[3], newer_old, repair],
        )

    def test_dead_process_never_reports_ready_and_missing_runtime_is_detected(self):
        report_worker_state(self.queue.db, "ready")
        self.queue.db.execute(
            "UPDATE execution_worker SET heartbeat=?", (lease_clock() - 6,)
        )
        self.assertEqual(worker_status(self.queue.db)["reason"], "worker_offline")
        heartbeat(self.queue.db)
        with patch(
            "retrace_companion.worker_health.locked_runtime",
            return_value=(Path(self.temp.name) / "missing", {}),
        ):
            self.assertFalse(check_primary(self.queue.db, Path(self.temp.name)))
        self.assertEqual(
            worker_status(self.queue.db),
            {"version": 1, "state": "unavailable", "reason": "runtime_missing"},
        )

    def test_audio_source_bound_to_references_job_and_result(self):
        job = self.fixture.speaker_job(self.content)
        original = encode(job)
        self.assertEqual(audio_request(job)["source"], "microphone")
        validate_job(job)
        self.assertEqual(original, encode(job))
        job["speaker"]["source"] = "system"
        with self.assertRaisesRegex(CompanionError, "invalid_first_pass_reference"):
            validate_job(job)
        job["speaker"]["firstPassReferences"][0]["source"] = "system"
        job["processingStage"] = "repair"
        validate_job(job)
        self.assertEqual(audio_request(job)["source"], "system")
        job_id = hashlib.sha256(encode(job)).hexdigest()
        result = {
            "version": 1,
            "kind": "speaker",
            "jobID": job_id,
            "sourceStoreID": self.fixture.store,
            "speakerEnrichment": {
                "sourceIdentity": job["speaker"]["sourceIdentity"],
                "firstPassSHA256": hashlib.sha256(
                    job["speaker"]["firstPassText"].encode()
                ).hexdigest(),
                "enhancedText": "",
                "turns": [],
                "automaticNamesCalibrated": False,
                "modelFingerprint": "e" * 64,
            },
        }
        with self.assertRaisesRegex(CompanionError, "speaker_identity"):
            validate_result(result, job, job_id)
        result["speakerEnrichment"]["source"] = "system"
        validate_result(result, job, job_id)
