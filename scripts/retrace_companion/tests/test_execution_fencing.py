import hashlib
import sqlite3
import time
import unittest
from unittest.mock import patch

import test_companion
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


def request(attempt="b" * 64, seconds=120):
    return {"attempt": attempt, "issuedAt": time.time(), "seconds": seconds}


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
