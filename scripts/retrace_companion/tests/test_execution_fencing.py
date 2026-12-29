import hashlib
import sqlite3
import time
import unittest
import uuid
from unittest.mock import patch

from retrace_companion.tests import test_companion
from retrace_companion import privacy
from retrace_companion.contract import CompanionError, encode
from retrace_companion.execution import (
    grant,
    heartbeat,
    initialize,
    permitted,
    report_worker_state,
    revoke,
)
from retrace_companion.queue import CompanionQueue
from retrace_companion.worker import serve_queue


def request(attempt="b" * 64, seconds=120):
    return {"attempt": attempt, "issuedAt": time.time(), "seconds": seconds}


class ExecutionRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.fixture = test_companion.CompanionTests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)

    def test_unjoined_execution_keeps_privacy_cleanup_pending_until_recovery(self):
        self.assert_unjoined_execution_is_fenced(erase=True)

    def test_unjoined_execution_cannot_be_retried_until_recovery(self):
        self.assert_unjoined_execution_is_fenced(erase=False)

    def assert_unjoined_execution_is_fenced(self, *, erase):
        fixture = self.fixture
        queue = fixture.queue
        media = b"authored recording with a simulated running decoder"
        object_id = hashlib.sha256(media).hexdigest()
        queue.publish_object(object_id, media)
        job = fixture.speaker_job(media)
        job_id = fixture.publish(job)
        pgid = 43210
        heartbeat(queue.db)
        report_worker_state(queue.db, "ready")

        clock = job["speaker"]["sourceIdentity"]
        command = encode(
            {
                "version": 1,
                "intervalID": str(uuid.uuid4()),
                "sourceStoreID": fixture.store,
                "startMilliseconds": job["observedAt"],
                "endMilliseconds": job["observedAt"] + 300_000,
                "verifiedSamples": [
                    {
                        "track": "microphone",
                        "generation": clock["recordingGeneration"],
                        "continuity": clock["continuityID"],
                        "lo": clock["startSample"],
                        "hi": clock["startSample"] + clock["sampleCount"],
                    }
                ],
                "verifiedWholeObjects": [object_id],
            }
        )
        command_id = hashlib.sha256(command).hexdigest()
        denied = PermissionError("simulated process group signal denied")

        def supervise(queue, work, outlook, *, speaker_fd):
            queue.db.execute(
                "INSERT INTO execution_owner(singleton,job_id,pgid) VALUES(1,?,?)",
                (work["jobID"], pgid),
            )
            if erase:
                receipt = privacy.confirm(queue, command_id, command)
                self.assertEqual(receipt["state"], "cleanupPending")
            raise denied

        with (
            patch("retrace_companion.worker_health.check_primary", return_value=True),
            patch("retrace_companion.execution.supervised", side_effect=supervise),
            patch("retrace_companion.execution.group_alive", return_value=True) as alive,
        ):
            with self.assertRaisesRegex(CompanionError, "^execution_unjoined$") as raised:
                serve_queue(queue, outlook=fixture.root, once=True)
            self.assertIs(raised.exception.__cause__, denied)

            queue.close()
            fixture.queue = queue = CompanionQueue(fixture.root)
            running = "SELECT state FROM jobs WHERE id=?"
            self.assertEqual(queue.db.execute(running, (job_id,)).fetchone()[0], "running")
            # Even the previous release's unconditional restart query must not
            # turn a recording over to cleanup while native ownership remains.
            with self.assertRaisesRegex(sqlite3.IntegrityError, "execution_unjoined"):
                queue.db.execute(
                    "UPDATE jobs SET state='pending',retry_after=0,reason='interrupted' WHERE state='running'"
                )
            self.assertIsNone(
                queue.db.execute(
                    "SELECT 1 FROM privacy_execution_joined WHERE job_id=?", (job_id,)
                ).fetchone()
            )

            with self.assertRaisesRegex(CompanionError, "^execution_unjoined$"):
                queue.recover_interrupted()
            alive.assert_called_with(pgid)
            self.assertEqual(queue.db.execute(running, (job_id,)).fetchone()[0], "running")
            if erase:
                receipt = privacy.confirm(queue, command_id, command)
                self.assertEqual(receipt["state"], "cleanupPending")
                self.assertTrue((fixture.root / "objects" / (object_id + ".m4a")).is_file())

            alive.return_value = False
            queue.recover_interrupted()
            self.assertIsNone(queue.db.execute("SELECT 1 FROM execution_owner").fetchone())

        if erase:
            self.assertEqual(privacy.confirm(queue, command_id, command)["state"], "erased")
            self.assertIsNone(queue.claim())
        else:
            self.assertEqual(queue.status(job_id)["state"], "pending")


class ExecutionFencingTests(unittest.TestCase):
    def test_delayed_leased_speech_stays_fenced_while_legacy_speech_can_run(self):
        fixture = test_companion.CompanionTests()
        fixture.setUp()
        self.addCleanup(fixture.tearDown)
        media = b"authored recording"
        observed = int(time.time() * 1000)
        expired = fixture.speaker_job(media, observed)
        revoked = fixture.speaker_job(media, observed + 1)
        legacy = fixture.speaker_job(media, observed - 1)
        expired_id = hashlib.sha256(encode(expired)).hexdigest()
        revoked_id = hashlib.sha256(encode(revoked)).hexdigest()

        with patch("retrace_companion.execution.lease_clock", return_value=100):
            heartbeat(fixture.queue.db)
            report_worker_state(fixture.queue.db, "ready")
            grant(fixture.queue.db, expired_id, request(seconds=1))
            grant(fixture.queue.db, revoked_id, request(seconds=1))
            self.assertTrue(revoke(fixture.queue.db, revoked_id, "b" * 64)["joined"])

        with patch("retrace_companion.execution.lease_clock", return_value=200):
            heartbeat(fixture.queue.db)
            grant(fixture.queue.db, "c" * 64, request())
            fixture.queue.close()
            fixture.queue = CompanionQueue(fixture.root)
            fixture.queue.publish_object(hashlib.sha256(media).hexdigest(), media)
            fixture.publish(expired)
            fixture.publish(revoked)
            legacy_id = fixture.publish(legacy)
            self.assertFalse(permitted(fixture.queue.db, expired_id))
            self.assertFalse(permitted(fixture.queue.db, revoked_id))
            self.assertTrue(permitted(fixture.queue.db, legacy_id))
            self.assertEqual(fixture.queue.claim()["jobID"], legacy_id)
            self.assertIsNone(fixture.queue.claim())
            for job_id in (expired_id, revoked_id):
                self.assertEqual(fixture.queue.status(job_id)["attempts"], 0)
            with self.assertRaisesRegex(CompanionError, "execution_fenced"):
                grant(fixture.queue.db, expired_id, request(attempt="d" * 64))
            with self.assertRaisesRegex(CompanionError, "execution_fenced"):
                grant(fixture.queue.db, revoked_id, request())
            grant(fixture.queue.db, expired_id, request())
            self.assertEqual(fixture.queue.claim()["jobID"], expired_id)

    def test_only_live_grants_consume_capacity_including_renewals(self):
        db = sqlite3.connect(":memory:", isolation_level=None)
        self.addCleanup(db.close)
        initialize(db)
        db.execute("CREATE TABLE jobs(id TEXT PRIMARY KEY, state TEXT)")
        expiring = "a" * 64
        added = "c" * 64
        with patch("retrace_companion.execution.lease_clock", return_value=100):
            heartbeat(db)
            report_worker_state(db, "ready")
            grant(db, expiring, request(seconds=1))
            for index in range(255):
                grant(db, f"{index:064x}", request())
            # Renewing an already active grant does not use an extra slot.
            grant(db, f"{0:064x}", request())
            with self.assertRaisesRegex(CompanionError, "execution_capacity"):
                grant(db, added, request())
        with patch("retrace_companion.execution.lease_clock", return_value=102):
            grant(db, added, request())
            self.assertFalse(permitted(db, expiring))
            with self.assertRaisesRegex(CompanionError, "execution_capacity"):
                grant(db, expiring, request())
            revoke(db, added, "b" * 64)
            grant(db, expiring, request())
            self.assertTrue(permitted(db, expiring))
