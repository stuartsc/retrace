"""Disposal tests use only private, newly-authored delivery stores."""
import hashlib
import sqlite3
import uuid
import unittest
from contextlib import closing
from unittest.mock import patch

import test_companion
from retrace_companion import privacy
from retrace_companion.contract import CompanionError, encode
from retrace_companion.execution import permitted
from retrace_companion.queue import CompanionQueue

START = 1_800_000_000_000


class DeletedIntervalTests(unittest.TestCase):
    def setUp(self):
        self.fixture = test_companion.CompanionTests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)
        self.command = dict(version=1, intervalID=str(uuid.uuid4()), sourceStoreID=self.fixture.store,
                            startMilliseconds=START, endMilliseconds=START + 300_000)

    def confirm(self, command=None):
        data = encode(command or self.command)
        return privacy.confirm(self.fixture.queue, hashlib.sha256(data).hexdigest(), data)['state']

    def test_noncontiguous_evidence_archives_and_late_writes_across_reopen(self):
        f = self.fixture
        before = f.publish(f.job(START - 900_000))
        inside = f.job(START - 240_000)  # marker outside, later evidence starts exactly at cutoff
        job = f.publish(inside)
        digest, _ = f.finish(job)
        f.queue.acknowledge(job, digest)
        self.assertTrue((f.root/'request-archive'/(job+'.json')).is_file())
        self.assertEqual(self.confirm(), 'erased')
        self.assertEqual(f.queue.db.execute('PRAGMA user_version').fetchone()[0], 3)
        self.assertEqual((f.root/'delivery.sqlite-wal').stat().st_size, 0)
        self.assertFalse((f.root/'request-archive'/(job+'.json')).exists())
        self.assertFalse((f.root/'results'/(job+'.json')).exists())
        self.assertEqual(f.queue.status(before)['state'], 'pending')
        f.queue.close()
        f.queue = CompanionQueue(f.root)
        with self.assertRaisesRegex(CompanionError, 'deleted_interval'):
            f.publish(inside)
        with self.assertRaisesRegex(CompanionError, 'deleted_interval'):
            f.queue.result(job)
        self.assertFalse(permitted(f.queue.db, job))
        self.assertEqual(self.confirm(), 'erased')
        with self.assertRaisesRegex(CompanionError, 'privacy_command_conflict'):
            self.confirm(dict(self.command, startMilliseconds=START+7, endMilliseconds=START+300_007))
        self.assertEqual(f.queue.claim()['jobID'], before)

    def test_interrupted_archive_retirement_and_held_wal_reader(self):
        f = self.fixture
        job = f.publish(f.job())
        result, _ = f.finish(job)
        f.queue.acknowledge(job,result)
        f.queue.db.execute('PRAGMA busy_timeout=5')
        with closing(sqlite3.connect(f.root/'delivery.sqlite')) as pinned:
            pinned.execute('BEGIN')
            pinned.execute('SELECT count(*) FROM jobs').fetchone()
            underlying = privacy.os.unlink
            def crash_after_first(name, *, dir_fd):
                underlying(name,dir_fd=dir_fd)
                raise OSError('fixture simulated interruption')
            with patch.object(privacy.os,'unlink',crash_after_first), self.assertRaises(OSError):
                self.confirm()
            f.queue.close()
            f.queue = CompanionQueue(f.root)
            f.queue.db.execute('PRAGMA busy_timeout=5')
            self.assertEqual(self.confirm(), 'cleanupPending')
            with self.assertRaisesRegex(CompanionError,'deleted_interval'):
                f.queue.request(job)
            pinned.rollback()
        self.assertEqual(self.confirm(), 'erased')

    def test_source_bound_upload_and_neighbouring_track_receipt(self):
        f = self.fixture
        media = b'authored source bound staging bytes'
        source = f.speaker_job(media, START+1)
        body = encode(source)
        job_id = hashlib.sha256(body).hexdigest()
        object_id = hashlib.sha256(media).hexdigest()
        self.assertEqual(self.confirm(), 'erased')
        with self.assertRaisesRegex(CompanionError,'source_intent_required'):
            f.queue.publish_object(object_id,media)
        with self.assertRaisesRegex(CompanionError,'deleted_interval'):
            privacy.register(f.queue,job_id,body)
        next_job = f.speaker_job(media, START+300_000)
        body = encode(next_job)
        job_id = hashlib.sha256(body).hexdigest()
        privacy.register(f.queue,job_id,body)
        f.queue.publish_object(object_id,media,job_id=job_id)
        self.assertEqual(f.queue.publish(job_id,body)['state'],'pending')
        self.assertEqual(self.confirm(),'erased')

    def test_source_intent_closes_race_between_media_and_request_and_preserves_unknown_objects(self):
        f = self.fixture
        media = b'private interval media'
        job = f.speaker_job(media)
        request = encode(job)
        job_id = hashlib.sha256(request).hexdigest()
        object_id = hashlib.sha256(media).hexdigest()
        privacy.register(f.queue,job_id,request)
        f.queue.publish_object(object_id, media, job_id=job_id)
        self.assertEqual(self.confirm(), 'cleanupPending')
        with self.assertRaisesRegex(CompanionError,'source_intent_required'):
            f.queue.publish_object(object_id, media, job_id=job_id)
        with self.assertRaisesRegex(CompanionError,'deleted_interval'):
            f.queue.publish(job_id,request)
        loose = f.root / 'objects' / ('c'*64 + '.m4a')
        loose.write_bytes(b'unowned')
        self.assertEqual(self.confirm(), 'cleanupPending')
        self.assertEqual(loose.read_bytes(),b'unowned')

    def test_acknowledged_speaker_archives_are_retired_after_owned_stage_has_drained(self):
        f = self.fixture
        media = b'authorised disposable fixture media'
        job = f.speaker_job(media, START+50)
        f.queue.publish_object(hashlib.sha256(media).hexdigest(),media)
        identifier = f.publish(job)
        result, _ = f.finish(identifier)
        f.queue.acknowledge(identifier,result)
        self.assertFalse(list((f.root/'objects').iterdir()))
        self.assertEqual(self.confirm(),'cleanupPending')  # matching wall time alone cannot authorise erasure
        clock=job['speaker']['sourceIdentity']
        self.command['verifiedSamples']=[dict(track='microphone',generation=clock['recordingGeneration'],continuity=clock['continuityID'],
                                             lo=clock['startSample'],hi=clock['startSample']+clock['sampleCount'])]
        self.assertEqual(self.confirm(),'erased')
        self.assertFalse((f.root/'request-archive'/(identifier+'.json')).exists())
        self.assertFalse((f.root/'results'/(identifier+'.json')).exists())
        with self.assertRaisesRegex(CompanionError,'deleted_interval'):
            f.publish(job)

    def test_exact_generation_overrules_clock_step_and_acknowledgement_has_checked_wal(self):
        f=self.fixture
        job=f.speaker_job(observed=START-86_400_000)
        clock=job['speaker']['sourceIdentity']
        self.command['verifiedSamples']=[dict(track='microphone',generation=clock['recordingGeneration'],
                                             continuity=clock['continuityID'],lo=0,hi=16_000)]
        body=encode(self.command)
        digest=hashlib.sha256(body).hexdigest()
        receipt=privacy.confirm(f.queue,digest,body)
        self.assertEqual(receipt['commandSHA256'],digest)
        self.assertEqual(receipt['checkpoint'],dict(busy=0,log=0,checkpointed=0,walBytes=0))
        with self.assertRaisesRegex(CompanionError,'deleted_interval'):
            f.publish(job)
        self.command['sourceCoverageComplete']=False
        self.assertEqual(self.confirm(),'cleanupPending')
