import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from uuid import uuid4

from audit import APPLE_EPOCH, AuditError, audit


def execute(path, sql, values=()):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(sql, values)


def recovery_name(source="microphone", timestamp="1800000000000"):
    return f"batch_{timestamp}_{source}_12345678-1234-1234-1234-123456789abc_recovery.wav"


def recovery_wav(samples, marker=b"RTp1\x00\x00\x00\x00"):
    # The WAV fmt chunk is signed 16-bit little-endian, 16 kHz, mono.
    chunks = (
        b"WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00"
        b"\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00"
        + marker + b"data" + len(samples).to_bytes(4, "little") + samples
    )
    return b"RIFF" + len(chunks).to_bytes(4, "little") + chunks


class StorageAuditTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.native = str(uuid4())
        self.generation, self.continuity = str(uuid4()), str(uuid4())
        self.db = self.root / "retrace.db"
        self.ctx = self.root / "context/context.db"
        self.ctx.parent.mkdir()
        (self.root / "audio").mkdir()
        with closing(sqlite3.connect(self.db)) as db, db:
            db.executescript("""
                CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY);
                INSERT INTO schema_migrations VALUES(23);
                CREATE TABLE evidence_store(storeID TEXT PRIMARY KEY, source TEXT, identity TEXT);
                CREATE TABLE audio_captures(id INTEGER PRIMARY KEY, source TEXT, audio_path TEXT,
                                            batch_audio_path TEXT, text TEXT, transcript_status TEXT);
            """)
            db.execute(
                "INSERT INTO evidence_store VALUES(?,'native','native')", (self.native,)
            )
        with closing(sqlite3.connect(self.ctx)) as ctx, ctx:
            ctx.executescript("""
                PRAGMA application_id=1381253976;
                PRAGMA user_version=5;
                CREATE TABLE context_metadata(singleton INTEGER PRIMARY KEY,native_store_id TEXT);
                CREATE TABLE audio_media_manifests(id TEXT PRIMARY KEY,relative_path TEXT UNIQUE,
                                                  payload_digest BLOB,payload BLOB);
                CREATE TABLE audio_media_ranges(manifest_id TEXT,ordinal INTEGER,recording_generation TEXT,
                            continuity_id TEXT,start_sample INTEGER,end_sample INTEGER,approximate_origin REAL,
                            batch_start_sample INTEGER,PRIMARY KEY(manifest_id,ordinal)) WITHOUT ROWID;
            """)
            ctx.execute("INSERT INTO context_metadata VALUES(1,?)", (self.native,))

    def record(self, source, name, data=b"private test input"):
        path = self.root / "audio" / name
        path.write_bytes(data)
        rel = "audio/" + name
        self.reference(source, rel)
        return rel

    def reference(self, source, path):
        execute(
            self.db,
            """INSERT INTO audio_captures(source,audio_path,batch_audio_path,text,transcript_status)
                            VALUES(?,?,?,'do not disclose private words','probable_silence')""",
            (source, path, path),
        )

    def add_manifest(self, source, path, start, count, offset=0, zero=False, zero_track=None):
        mid = str(uuid4())
        item = {
            "recordingGeneration": self.generation,
            "continuityID": self.continuity,
            "startSample": start,
            "sampleCount": count,
            "sampleRate": 16000,
            "approximateOrigin": 0.0,
        }
        payload = json.dumps(
            {
                **({"originalZeroCoverage": {"version": 1, "track": zero_track or source, "samples": item,
                                            "originalFormat": {"sampleRate": 48000, "channels": 2}}} if zero else {}),
                "id": mid,
                "nativeStoreID": self.native,
                "source": source,
                "relativePath": path,
                "sha256": hashlib.sha256((self.root / path).read_bytes()).hexdigest(),
                "sampleRate": 16000,
                "frameCount": count + offset,
                "sourceRanges": [{"batchStartSample": offset, "source": item}],
            }
        ).encode()
        with closing(sqlite3.connect(self.ctx)) as db, db:
            db.execute(
                "INSERT INTO audio_media_manifests VALUES(?,?,?,?)",
                (mid, path, hashlib.sha256(payload).digest(), payload),
            )
            db.execute(
                "INSERT INTO audio_media_ranges VALUES(?,0,?,?,?,?,?,?)",
                (
                    mid,
                    self.generation,
                    self.continuity,
                    start,
                    start + count,
                    APPLE_EPOCH,
                    offset,
                ),
            )

    def test_all_channel_capture_receipts_are_track_specific_and_do_not_authorise_deletion(self):
        system = self.record("system", "zero.m4a")
        mic = self.record("microphone", "room.m4a")
        invalid = self.record("microphone", "wrong-track.m4a")
        self.add_manifest("system", system, 0, 16000, zero=True)
        self.add_manifest("microphone", mic, 0, 16000)
        self.add_manifest("microphone", invalid, 16000, 16000, zero=True, zero_track="system")
        before = self.receipt()
        report = audit(self.root)
        self.assertEqual(report["tracks"]["system"]["allChannelZeroCaptureFiles"], 1)
        self.assertEqual(report["tracks"]["microphone"]["allChannelZeroCaptureFiles"], 0)
        self.assertEqual(report["invalidManifestPaths"], 1)
        self.assertEqual(report["verifiedBlankEligibleBytes"], 0)
        self.assertEqual(before, self.receipt())

    def test_allocated_staging_bytes_and_observed_volume_change_are_reported_separately(self):
        a = self.record("system", "one.m4a")
        b = self.record("system", "two.m4a")
        self.add_manifest("system", a, 0, 16000, zero=True)
        self.add_manifest("system", b, 16000, 16000, zero=True)
        execute(self.db, "CREATE TABLE retrace_verified_blank(row_id INTEGER PRIMARY KEY,path,digest,extent_shared,staging_allocated,free_change)")
        digest = hashlib.sha256((self.root / a).read_bytes()).hexdigest()
        execute(self.db, "INSERT INTO retrace_verified_blank VALUES(1,?,?,0,0,0)", (a,digest))
        execute(self.db, "INSERT INTO retrace_verified_blank VALUES(2,?,?,1,4096,-8192)", (b,digest))
        result = audit(self.root)["tracks"]["system"]
        self.assertEqual(result["blankStagingAllocatedBytesRetired"], 4096)
        self.assertEqual(result["latestObservedVolumeFreeChange"], -8192)
        self.assertEqual(result["blankVolumeObservations"], 2)
        self.assertEqual(result["blankFilesSharingExtents"], 1)
        execute(self.db, "UPDATE retrace_verified_blank SET digest=? WHERE row_id=2", ("a" * 64,))
        with self.assertRaisesRegex(AuditError, "invalid_allocation_receipt"):
            audit(self.root)

    def test_recovery_pcm_is_counted_separately_and_is_never_blank(self):
        (self.root / "audio/2027/01/15").mkdir(parents=True)
        pcm = self.record("microphone", "2027/01/15/" + recovery_name(), recovery_wav(bytes(64)))
        self.reference("microphone", pcm)
        self.add_manifest("microphone", pcm, 0, 32, zero=True)
        aac = self.record("microphone", "private-legacy.aac")
        flat = recovery_name("system")
        (self.root / flat).write_bytes(recovery_wav(b"\x01\x00"))
        self.reference("system", flat)
        execute(self.db, "CREATE TABLE retrace_verified_blank(row_id INTEGER PRIMARY KEY,path,digest,extent_shared,staging_allocated,free_change)")
        execute(self.db, "INSERT INTO retrace_verified_blank VALUES(1,?,?,1,4096,8192)", (pcm, "a" * 64))
        before = self.receipt()

        run = subprocess.run(
            [sys.executable, "-B", str(Path(__file__).with_name("audit.py")),
             "--snapshot-root", str(self.root)],
            capture_output=True, text=True, check=True,
        )
        report = json.loads(run.stdout)
        mic = report["tracks"]["microphone"]
        pcm_allocation = (self.root / pcm).stat().st_blocks * 512
        aac_allocation = (self.root / aac).stat().st_blocks * 512
        self.assertGreater(pcm_allocation, 0)
        self.assertEqual(mic["allocatedBytes"], pcm_allocation + aac_allocation)
        self.assertEqual(mic["aacAllocatedBytes"], aac_allocation)
        self.assertEqual(mic["recoveryPCMAllocatedBytes"], pcm_allocation)
        self.assertEqual(mic["recoveryPCMFiles"], 1)
        self.assertEqual(mic["multipleCaptureReferences"], 1)
        self.assertEqual(mic["mappedFileFrames"], 32)
        self.assertEqual(report["tracks"]["system"]["recoveryPCMFiles"], 1)
        self.assertEqual(report["tracks"]["system"]["recoveryPCMAllocatedBytes"],
                         (self.root / flat).stat().st_blocks * 512)
        for field in ("allChannelZeroCaptureFiles", "allChannelZeroCaptureAllocatedBytes",
                      "blankRetirementsMeasured", "blankStagingAllocatedBytesRetired",
                      "blankVolumeObservations"):
            self.assertEqual(mic[field], 0)
        self.assertIsNone(mic["latestObservedVolumeFreeChange"])
        self.assertEqual(report["verifiedBlankEligibleBytes"], 0)
        self.assertEqual(run.stderr, "")
        for private in (str(self.root), pcm, flat, self.native, self.continuity,
                        "private", "probable_silence"):
            self.assertNotIn(private, run.stdout)
        self.assertEqual(before, self.receipt())

    def test_only_canonical_recovery_names_and_headers_are_inventory_media(self):
        good = recovery_wav(bytes(32))
        malformed_names = (
            "private.wav", recovery_name(timestamp="01"), recovery_name(timestamp="0"),
            recovery_name(timestamp=str(2**63)), recovery_name("dictation"),
            recovery_name().replace("789abc", "789ABC"),
            "audio/2027/1/15/" + recovery_name(),
            "audio/" + recovery_name(),
        )
        for name in malformed_names:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(good)
            self.reference("microphone", name)

        invalid_wavs = (
            recovery_wav(bytes(32), marker=b""),  # Conventional PCM WAV, without RTp1.
            good[:-2],
            good + b"\x00\x00",
            good[:24] + b"\x00\x00" + good[26:],  # Wrong sample rate.
            recovery_wav(bytes(1)),
            recovery_wav(bytes(1_920_002)),
        )
        for timestamp, data in enumerate(invalid_wavs, start=10):
            name = recovery_name(timestamp=str(timestamp))
            (self.root / name).write_bytes(data)
            self.reference("microphone", name)

        report = audit(self.root)
        mic = report["tracks"]["microphone"]
        self.assertEqual(report["invalidPathReferences"], len(malformed_names))
        self.assertEqual(mic["missingOrUnsafeFiles"], len(invalid_wavs))
        self.assertEqual(mic["recoveryPCMFiles"], 0)
        self.assertEqual(mic["allocatedBytes"], 0)

    def test_recovery_links_and_incompatible_metadata_cannot_add_track_proof(self):
        pcm = recovery_name()
        good = recovery_wav(bytes(32))
        (self.root / pcm).write_bytes(good)
        self.reference("system", pcm)
        self.add_manifest("system", pcm, 0, 15)
        report = audit(self.root)
        self.assertEqual(report["unassignedPaths"], 1)
        self.assertEqual(report["invalidManifestPaths"], 1)
        self.assertEqual(report["unassignedRecoveryPCMAllocatedBytes"],
                         (self.root / pcm).stat().st_blocks * 512)
        self.assertEqual(report["tracks"]["system"]["mappedFileFrames"], 0)
        self.assertEqual(report["tracks"]["system"]["recoveryPCMAllocatedBytes"], 0)

        for timestamp, link in ((11, os.symlink), (12, os.link)):
            name = recovery_name(timestamp=str(timestamp))
            link(self.root / pcm, self.root / name)
            self.reference("microphone", name)
        fifo = recovery_name(timestamp="13")
        os.mkfifo(self.root / fifo)
        self.reference("microphone", fifo)
        (self.root / "audio/2027/01").mkdir(parents=True)
        (self.root / "audio/2027/01/15").symlink_to(self.root, target_is_directory=True)
        self.reference("microphone", "audio/2027/01/15/" + pcm)
        report = audit(self.root)
        self.assertEqual(report["tracks"]["microphone"]["missingOrUnsafeFiles"], 4)
        self.assertEqual(report["unassignedRecoveryPCMAllocatedBytes"], 0)

    def test_invalid_recovery_frame_count_preserves_manifest_track_conflict(self):
        pcm = recovery_name()
        (self.root / pcm).write_bytes(recovery_wav(bytes(32)))
        self.reference("microphone", pcm)
        self.add_manifest("system", pcm, 0, 15)
        allocation = (self.root / pcm).stat().st_blocks * 512

        report = audit(self.root)
        self.assertEqual(report["invalidManifestPaths"], 1)
        self.assertEqual(report["unassignedPaths"], 1)
        self.assertEqual(report["unassignedRecoveryPCMAllocatedBytes"], allocation)
        for track in report["tracks"].values():
            self.assertEqual(track["recoveryPCMAllocatedBytes"], 0)
            self.assertEqual(track["mappedFileFrames"], 0)

        execute(self.ctx, "DELETE FROM audio_media_ranges")
        execute(self.ctx, "DELETE FROM audio_media_manifests")
        self.add_manifest("microphone", pcm, 0, 15)
        report = audit(self.root)
        self.assertEqual(report["invalidManifestPaths"], 1)
        self.assertEqual(report["unassignedPaths"], 0)
        self.assertEqual(report["tracks"]["microphone"]["recoveryPCMAllocatedBytes"], allocation)
        self.assertEqual(report["tracks"]["microphone"]["mappedFileFrames"], 0)

    def receipt(self):
        return {
            p.relative_to(self.root): (
                p.stat().st_mtime_ns,
                p.stat().st_size,
                hashlib.sha256(p.read_bytes()).digest(),
            )
            for p in self.root.rglob("*")
            if p.is_file()
        }

    def test_tracks_provenance_overlap_uncovered_references_and_no_mutation(self):
        first = self.record("microphone", "private-first.m4a", bytes(2048))
        other = self.record("microphone", "private-second.m4a")
        last = self.record("microphone", "private-third.m4a")
        system = self.record("system", "private-system.m4a", bytes(8192))
        self.reference("microphone", first)
        self.add_manifest("microphone", first, start=0, count=30, offset=5)
        self.add_manifest("microphone", other, start=20, count=40)
        self.add_manifest("microphone", last, start=70, count=5)
        self.add_manifest("system", system, start=0, count=40)
        before = self.receipt()
        report = audit(self.root)
        mic, mac = (report["tracks"][s] for s in ("microphone", "system"))
        self.assertEqual(
            (mic["regularFiles"], mic["multipleCaptureReferences"]), (3, 1)
        )
        self.assertEqual(
            mic["allocatedBytes"],
            sum((self.root / p).stat().st_blocks * 512 for p in (first, other, last)),
        )
        self.assertEqual(
            (
                mic["mappedFileFrames"],
                mic["uncoveredFileFrames"],
                mic["overlappingSourceCopyFrames"],
                mic["sourceGapFramesWithinSample"],
            ),
            (75, 5, 10, 10),
        )
        self.assertEqual(
            mac["allocatedBytes"], (self.root / system).stat().st_blocks * 512
        )
        self.assertEqual(mac["overlappingSourceCopyFrames"], 0)
        self.assertEqual(report["verifiedBlankEligibleBytes"], 0)
        self.assertEqual(report["blankEvidence"]["readersDrained"], "unverified")
        result = json.dumps(report)
        for value in (
            "private",
            self.native,
            self.continuity,
            first,
            "probable_silence",
        ):
            self.assertNotIn(value, result)
        self.assertEqual(before, self.receipt())

    def test_legacy_bytes_even_digital_zero_have_no_preencode_or_reader_proof(self):
        self.record("microphone", "original.m4a", bytes(4000))
        self.record("system", "old.aac", bytes(5000))
        self.ctx.unlink()
        first = audit(self.root, limit=1)
        second = audit(self.root, limit=1, before=first["nextMaxRowID"])
        self.assertFalse(first["manifestStoreAvailable"])
        self.assertEqual(first["tracks"]["system"]["pathsWithoutManifest"], 1)
        self.assertEqual(second["tracks"]["microphone"]["pathsWithoutManifest"], 1)
        self.assertIsNone(second["nextMaxRowID"])
        self.assertEqual(first["verifiedBlankEligibleBytes"], 0)
        self.assertEqual(second["verifiedBlankEligibleBytes"], 0)
        run = subprocess.run(
            [
                sys.executable,
                "-B",
                str(Path(__file__).with_name("audit.py")),
                "--snapshot-root",
                str(self.root),
                "--limit",
                "1",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(json.loads(run.stdout), first)

    def test_cross_track_references_hardlinks_and_symlinks_hold_allocation_apart(self):
        common = self.record("system", "common.m4a")
        self.reference("microphone", common)
        first = self.record("microphone", "one.m4a")
        os.link(self.root / first, self.root / "audio/two.m4a")
        self.reference("system", "audio/two.m4a")
        (self.root / "audio/linked.m4a").symlink_to(self.db)
        (self.root / "audio/other").symlink_to(
            self.root / "context", target_is_directory=True
        )
        for path in (
            "audio/linked.m4a",
            "audio/other/secret.m4a",
            "audio/missing.m4a",
            "audio/../context/secret.m4a",
        ):
            self.reference("system", path)
        report = audit(self.root)
        self.assertEqual(report["unassignedPaths"], 3)
        self.assertEqual(
            report["unassignedAllocatedBytes"],
            sum((self.root / p).stat().st_blocks * 512 for p in (common, first)),
        )
        self.assertEqual(report["tracks"]["system"]["missingOrUnsafeFiles"], 3)
        self.assertEqual(report["invalidPathReferences"], 1)
        self.assertEqual(report["tracks"]["microphone"]["allocatedBytes"], 0)
        self.assertEqual(report["tracks"]["system"]["allocatedBytes"], 0)

    def test_wrong_store_invalid_manifest_and_damaged_index_are_never_proof(self):
        p = self.record("system", "ambiguous.m4a")
        self.add_manifest("microphone", p, 0, 30)
        self.assertEqual(audit(self.root)["unassignedPaths"], 1)
        execute(self.ctx, "UPDATE audio_media_ranges SET start_sample=5")
        self.assertEqual(audit(self.root)["invalidManifestPaths"], 1)
        execute(
            self.ctx, "UPDATE audio_media_manifests SET payload_digest=zeroblob(32)"
        )
        self.assertEqual(audit(self.root)["tracks"]["system"]["manifestFiles"], 0)
        execute(
            self.ctx, "UPDATE context_metadata SET native_store_id=?", (str(uuid4()),)
        )
        with self.assertRaisesRegex(AuditError, "context_store_mismatch"):
            audit(self.root)

    def test_malformed_empty_schemas_views_and_transaction_sidecars_are_rejected(self):
        execute(self.ctx, "DROP TABLE audio_media_ranges")
        execute(self.ctx, "CREATE TABLE audio_media_ranges(manifest_id TEXT)")
        with self.assertRaisesRegex(AuditError, "unsupported_schema"):
            audit(self.root)
        self.ctx.unlink()
        (self.root / "retrace.db-wal").write_bytes(b"private WAL placeholder")
        with self.assertRaisesRegex(AuditError, "transaction_sidecars"):
            audit(self.root)
        (self.root / "retrace.db-wal").unlink()
        execute(self.db, "ALTER TABLE audio_captures RENAME TO source_capture")
        execute(self.db, "CREATE VIEW audio_captures AS SELECT * FROM source_capture")
        with self.assertRaisesRegex(AuditError, "unsupported_schema"):
            audit(self.root)

    def test_unrequested_input_and_linked_database_cannot_be_opened(self):
        tool = Path(__file__).with_name("audit.py")
        launch = subprocess.run(
            [sys.executable, "-B", str(tool)], cwd=self.root, capture_output=True
        )
        self.assertEqual(launch.returncode, 2)
        self.ctx.rename(self.root / "private.db")
        self.ctx.symlink_to(self.root / "private.db")
        with self.assertRaisesRegex(AuditError, "invalid_snapshot_database"):
            audit(self.root)
