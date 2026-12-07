import errno
import json
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch

import install_live_reader as installer
from verify_signed_bundle import candidate_directory, rename_exclusive


@unittest.skipUnless(sys.platform == "darwin", "The updater uses Darwin atomic directory exchange")
class LiveReaderInstallTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.work = self.root / "candidate"
        self.work.mkdir(mode=0o700)
        self.library = self.root / "recordings"
        self.library.mkdir()
        (self.library / "retrace.db").write_bytes(b"stored history")
        self.installed = self.root / "Retrace.app"
        self.candidate = self.work / "Retrace.app"
        self.recovery = self.root / "recovery"
        self.receipt_path = self.work / "signed.json"
        for path, source, build, data in [(self.installed, installer.BASELINE, "2611.13.2", b"old"),
                                         (self.candidate, installer.READER, "2612.7.1", b"candidate")]:
            mac = path / "Contents/MacOS"
            mac.mkdir(parents=True)
            (mac / "Retrace").write_bytes(data)
            (mac.parent / "Info.plist").write_bytes(plistlib.dumps(
                dict(CFBundleVersion=build, CFBundleIdentifier="io.retrace.app", RetraceSourceCommit=source, RetraceBuildGitRevision=source)))
        h = installer.digest
        self.receipt = dict(retainedCandidate=True, installed=False, sourceCommit=installer.READER, installedBuildAtPreparation="2611.13.2",
                            developerIDTeam=installer.TEAM, sameMachineCodeAfterPackaging=True, signedEntitlementsMatchSource=True,
                            matchesInstalledDesignatedRequirement=True, localBuildVersion="2612.7.1",
                            installedInfoPlistAtPreparationSHA256=h(self.installed / "Contents/Info.plist"),
                            installedExecutableAtPreparationSHA256=h(self.installed / "Contents/MacOS/Retrace"),
                            candidateInfoPlistSHA256=h(self.candidate / "Contents/Info.plist"),
                            packagedBinarySHA256=h(self.candidate / "Contents/MacOS/Retrace"))
        self.receipt_path.write_text(json.dumps(self.receipt))
        # These tiny directories exercise the real plist, binary, writer and atomic swap guards.
        # Signature and entitlement checks run against the actual application in the separate packaging rehearsal.
        self.enterContext(patch.object(installer, "signature", return_value=("io.retrace.app", installer.TEAM, "Developer ID Application: fixture", True)))
        self.enterContext(patch.object(installer, "designated_requirement", return_value="authored requirement"))
        original = installer.run
        self.enterContext(patch.object(installer, "run", side_effect=lambda *args, **opts: "" if args[0] == "/usr/bin/codesign" else original(*args, **opts)))

    def prepare(self, free=lambda _: installer.RESERVE + 10_000_000):
        installer.prepare(self.installed, self.candidate, self.receipt_path, self.recovery, free)

    def change(self, mode, guard=lambda _: None):
        return installer.change(mode, self.installed, self.recovery, self.library, guard)

    def requireExchange(self):
        try:
            installer.check_exchange_support(self.root)
        except ValueError as error:
            if isinstance(error.__cause__, OSError) and error.__cause__.errno == errno.ENOTSUP:
                self.skipTest("Use an APFS fixture volume to exercise real app exchange")
            raise

    def testStagingInstallReentryAndRollbackKeepOriginalFiles(self):
        self.requireExchange()
        database = installer.database_metadata(self.library)
        old_ino = self.installed.stat().st_ino
        self.prepare()
        self.assertFalse(self.change("status")["readerInstalled"])
        self.assertTrue(self.change("install")["readerInstalled"])
        self.assertEqual(old_ino, (self.recovery / "Alternate.app").stat().st_ino)
        self.assertFalse(self.change("install")["changed"])
        self.assertTrue(self.change("rollback")["changed"])
        self.assertFalse(self.change("rollback")["changed"])
        self.assertEqual(old_ino, self.installed.stat().st_ino)
        self.assertEqual(database, installer.database_metadata(self.library))

    def testWriterAndReplacedImageRefuseBeforeSwap(self):
        self.requireExchange()
        self.prepare()
        with self.assertRaisesRegex(ValueError, "writable"):
            self.change("install", lambda root: installer.check_writer_inventory(
                f"p123\nf4\nau\nn{root}/retrace.db-wal\n", root))
        self.assertFalse(self.change("status")["readerInstalled"])
        (self.recovery / "Alternate.app/Contents/MacOS/Retrace").write_bytes(b"replacement")
        with self.assertRaisesRegex(ValueError, "differs"):
            self.change("install")
        self.assertEqual(b"old", (self.installed / "Contents/MacOS/Retrace").read_bytes())

    def testNonRecordingWritersAndReadOnlyDatabaseReaders(self):
        root = self.library
        installer.check_writer_inventory(f"p1\nf4\nar\nn{root}/retrace.db\nf5\nau\nn{root}/retrace.db-shm\n"
                                         f"fcwd\nn{root}\nf6\naw\nn{root}-other/retrace.db", root)
        with self.assertRaisesRegex(ValueError, "writable"):
            installer.check_writer_inventory(f"p1\nf4\nn{root}/audio/track.m4a", root)

    def testLowSpaceAndBadReceiptLeaveCandidateAndInstallationAlone(self):
        with self.assertRaisesRegex(ValueError, "reserve"):
            self.prepare(lambda _: installer.RESERVE)
        self.assertFalse(self.recovery.exists())
        self.receipt["sourceCommit"] = "0" * 40
        self.receipt_path.write_text(json.dumps(self.receipt))
        with self.assertRaisesRegex(ValueError, "verified"):
            self.prepare()
        self.assertFalse(self.recovery.exists())

    def testUnsupportedExchangeRefusesDuringPreparation(self):
        with patch.object(installer, "exchange", side_effect=OSError(errno.ENOTSUP, "Unsupported")):
            with self.assertRaisesRegex(ValueError, "atomic app exchange"):
                self.prepare()
        self.assertFalse(self.recovery.exists())

    def testStageVersionAndAtomicPublication(self):
        target = self.root / "ready"
        target.mkdir(mode=0o700)
        self.assertIsNone(candidate_directory(None, None, self.installed, self.work))
        self.assertEqual(target, candidate_directory(target, "2612.7.1", self.installed, self.work))
        with self.assertRaisesRegex(ValueError, "advance"):
            candidate_directory(target, "2611.13.2", self.installed, self.work)
        protected = target / "Retrace.app"
        protected.mkdir()
        with self.assertRaises(OSError):
            rename_exclusive(self.candidate, protected)
        self.assertTrue(self.candidate.is_dir())
        with self.assertRaisesRegex(ValueError, "exists"):
            candidate_directory(target, "2612.7.1", self.installed, self.work)


if __name__ == "__main__":
    unittest.main()
