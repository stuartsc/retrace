import errno
import json
from pathlib import Path
import plistlib
import shutil
import sqlite3
import sys
import tempfile
import unittest
from contextlib import closing
from unittest.mock import Mock, patch

import install_live_reader as installer
from verify_signed_bundle import LIVE_RECOVERY_BUILD, candidate_directory, rename_exclusive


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
        self.database = self.library / "retrace.db"
        self.sql("CREATE TABLE authored(id INTEGER PRIMARY KEY)")
        self.sql("INSERT INTO authored VALUES(37)")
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

    def sql(self, text, parameters=(), path=None):
        with closing(sqlite3.connect(path or self.database)) as db:
            with db:
                return db.execute(text, parameters).fetchall()

    def integrated(self):
        commit = "f" * 40
        info_file = self.candidate / "Contents/Info.plist"
        info = plistlib.loads(info_file.read_bytes())
        info.update(CFBundleVersion="2612.7.2", RetraceSourceCommit=commit, RetraceBuildGitRevision=commit)
        info_file.write_bytes(plistlib.dumps(info))
        self.receipt.update(localBuildVersion="2612.7.2", sourceCommit=commit,
                            candidateInfoPlistSHA256=installer.digest(info_file))
        self.receipt_path.write_text(json.dumps(self.receipt))
        return commit, self.receipt["packagedBinarySHA256"], self.receipt["candidateInfoPlistSHA256"]

    def december_pair(self, native=False, coverage=False, live_repair=False, overlap=False, recovery=None, scroll=None,
                      metadata=False, storage=False, audio_refinement=False, transcript_quality=False,
                      transcript_quality_follow_up=False, audio_review_scheduling=False, saved_speech=False,
                      saved_speech_follow_up=False, saved_speech_contention=False, quiet_background=False,
                      smaller_screenshots=False):
        if smaller_screenshots:
            older, newer = installer.QUIET_BACKGROUND_BUILD, installer.SMALLER_SCREENSHOTS_BUILD
            old_pins, new_pins = installer.QUIET_BACKGROUND_RELEASES, installer.SMALLER_SCREENSHOTS_RELEASES
        elif quiet_background:
            older, newer = installer.SAVED_SPEECH_CONTENTION_BUILD, installer.QUIET_BACKGROUND_BUILD
            old_pins, new_pins = installer.SAVED_SPEECH_CONTENTION_RELEASES, installer.QUIET_BACKGROUND_RELEASES
        elif saved_speech_contention:
            older, newer = installer.SAVED_SPEECH_FOLLOW_UP_BUILD, installer.SAVED_SPEECH_CONTENTION_BUILD
            old_pins, new_pins = installer.SAVED_SPEECH_FOLLOW_UP_RELEASES, installer.SAVED_SPEECH_CONTENTION_RELEASES
        elif saved_speech_follow_up:
            older, newer = installer.SAVED_SPEECH_BUILD, installer.SAVED_SPEECH_FOLLOW_UP_BUILD
            old_pins, new_pins = installer.SAVED_SPEECH_RELEASES, installer.SAVED_SPEECH_FOLLOW_UP_RELEASES
        elif saved_speech:
            older, newer = installer.AUDIO_REVIEW_SCHEDULING_BUILD, installer.SAVED_SPEECH_BUILD
            old_pins, new_pins = installer.AUDIO_REVIEW_SCHEDULING_RELEASES, installer.SAVED_SPEECH_RELEASES
        elif audio_review_scheduling:
            older, newer = installer.TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, installer.AUDIO_REVIEW_SCHEDULING_BUILD
            old_pins, new_pins = installer.TRANSCRIPT_QUALITY_FOLLOW_UP_RELEASES, installer.AUDIO_REVIEW_SCHEDULING_RELEASES
        elif transcript_quality_follow_up:
            older, newer = installer.TRANSCRIPT_QUALITY_BUILD, installer.TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD
            old_pins, new_pins = installer.TRANSCRIPT_QUALITY_RELEASES, installer.TRANSCRIPT_QUALITY_FOLLOW_UP_RELEASES
        elif transcript_quality:
            older, newer = installer.AUDIO_REFINEMENT_BUILD, installer.TRANSCRIPT_QUALITY_BUILD
            old_pins, new_pins = installer.AUDIO_REFINEMENT_RELEASES, installer.TRANSCRIPT_QUALITY_RELEASES
        elif audio_refinement:
            older, newer = installer.STORAGE_BUILD, installer.AUDIO_REFINEMENT_BUILD
            old_pins, new_pins = installer.STORAGE_RELEASES, installer.AUDIO_REFINEMENT_RELEASES
        elif storage:
            older, newer = installer.METADATA_BUILD, installer.STORAGE_BUILD
            old_pins, new_pins = installer.METADATA_RELEASES, installer.STORAGE_RELEASES
        elif metadata:
            older, newer = installer.READER_SCROLL_FOLLOW_UP_BUILD, installer.METADATA_BUILD
            old_pins, new_pins = installer.READER_SCROLL_RELEASES, installer.METADATA_RELEASES
        elif scroll == installer.READER_SCROLL_FOLLOW_UP_BUILD:
            older, newer = installer.READER_SCROLL_BUILD, scroll
            old_pins = new_pins = installer.READER_SCROLL_RELEASES
        elif scroll == installer.READER_SCROLL_BUILD:
            older, newer = installer.LIVE_RECOVERY_FOLLOW_UP_BUILD, installer.READER_SCROLL_BUILD
            old_pins, new_pins = installer.LIVE_RECOVERY_RELEASES, installer.READER_SCROLL_RELEASES
        elif recovery:
            older, newer = installer.CONVERSATION_OVERLAP_BUILD, recovery
            old_pins, new_pins = installer.CONVERSATION_OVERLAP_RELEASES, installer.LIVE_RECOVERY_RELEASES
        elif overlap:
            older, newer = installer.LIVE_REPAIR_BUILD, installer.CONVERSATION_OVERLAP_BUILD
            old_pins, new_pins = installer.LIVE_REPAIR_RELEASES, installer.CONVERSATION_OVERLAP_RELEASES
        elif live_repair:
            older, newer = "2612.9.1", installer.LIVE_REPAIR_BUILD
            old_pins, new_pins = installer.COVERAGE_RELEASES, installer.LIVE_REPAIR_RELEASES
        elif coverage:
            older, newer = "2612.8.2", "2612.9.1"
            old_pins, new_pins = installer.LATENCY_RELEASES, installer.COVERAGE_RELEASES
        elif native:
            older, newer = "2612.8.1", "2612.8.2"
            old_pins, new_pins = installer.WORKER_RELEASES, installer.LATENCY_RELEASES
        else:
            older, newer = "2612.7.3", "2612.8.1"
            old_pins, new_pins = installer.INTEGRATED_RELEASES, installer.WORKER_RELEASES
        quality_pair = (transcript_quality or transcript_quality_follow_up or audio_review_scheduling
                        or saved_speech or saved_speech_follow_up or saved_speech_contention or quiet_background
                        or smaller_screenshots)
        old_source = old_pins[older][0] if storage or audio_refinement or quality_pair else "3" * 40
        new_source = new_pins[newer][0] if storage else "8" * 40
        old, new = self.author_pair(older, old_source, newer, new_source)
        self.enterContext(patch.dict(old_pins, {older: old}))
        self.enterContext(patch.dict(new_pins, {newer: new}))
        if coverage or live_repair or overlap or recovery or scroll or metadata or storage or audio_refinement or quality_pair:
            worker = "0ebd0b2fac1457afd40de7de3ea2a8ad304b2d42c2cb11f4be82b9cd8b9ecfcb"
            self.receipt.update(compatiblePredecessorBuild=older,
                                predecessorWorkerManifestSHA256=worker, worker={"manifestSHA256": worker},
                                optionalLivePreview={"defaultEnabled": True, "explicitCPUChoicePreserved": True})
            if recovery or scroll or metadata or storage or audio_refinement or quality_pair:
                if smaller_screenshots:
                    sources = installer.SMALLER_SCREENSHOTS_SOURCES
                    self.receipt.update(smallerScreenshotsBaseSource=installer.QUIET_BACKGROUND_COMMIT)
                elif quiet_background:
                    sources = installer.QUIET_BACKGROUND_SOURCES
                    self.receipt.update(quietBackgroundBaseSource=installer.SAVED_SPEECH_CONTENTION_COMMIT)
                elif saved_speech_contention:
                    sources = installer.SAVED_SPEECH_CONTENTION_SOURCES
                    self.receipt.update(savedSpeechContentionBaseSource=installer.SAVED_SPEECH_FOLLOW_UP_COMMIT)
                elif saved_speech_follow_up:
                    sources = installer.SAVED_SPEECH_FOLLOW_UP_SOURCES
                    self.receipt.update(savedSpeechFollowUpBaseSource=installer.SAVED_SPEECH_COMMIT)
                elif saved_speech:
                    sources = installer.SAVED_SPEECH_SOURCES
                    self.receipt.update(savedSpeechBaseSource=installer.AUDIO_REVIEW_SCHEDULING_COMMIT)
                elif audio_review_scheduling:
                    sources = installer.AUDIO_REVIEW_SCHEDULING_SOURCES
                    self.receipt.update(audioReviewSchedulingBaseSource=installer.TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT)
                elif transcript_quality_follow_up:
                    sources = installer.TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES
                    self.receipt.update(transcriptQualityFollowUpBaseSource=installer.TRANSCRIPT_QUALITY_COMMIT)
                elif transcript_quality:
                    sources = installer.TRANSCRIPT_QUALITY_SOURCES
                    self.receipt.update(transcriptQualityBaseSource=installer.AUDIO_REFINEMENT_COMMIT)
                elif audio_refinement:
                    sources = installer.AUDIO_REFINEMENT_SOURCES
                    self.receipt.update(audioRefinementBaseSource=installer.STORAGE_COMMIT)
                elif storage:
                    sources = installer.STORAGE_SOURCES
                    self.receipt.update(storageBaseSource=installer.STORAGE_BASE)
                elif metadata:
                    sources = installer.METADATA_SOURCES
                    self.receipt.update(metadataBaseSource=installer.METADATA_BASE)
                elif scroll == installer.READER_SCROLL_FOLLOW_UP_BUILD:
                    sources = installer.READER_SCROLL_FOLLOW_UP_SOURCES
                else:
                    sources = installer.READER_SCROLL_SOURCES if scroll else installer.LIVE_RECOVERY_SOURCES
                self.receipt.update(packagingMethod=installer.LIVE_REPAIR_PACKAGING, cleanBuildReceiptSHA256="7" * 64,
                                    changedProductionSources=sorted(sources),
                                    changedProductionSourceSHA256={path: "a" * 64 for path in sources})
                if recovery == installer.LIVE_RECOVERY_FOLLOW_UP_BUILD:
                    self.receipt.update(followUpBaseSource=installer.LIVE_RECOVERY_FIRST_RELEASE_SOURCE,
                                        followUpChangedProductionSources=[sorted(sources)[0]])
            elif live_repair or overlap:
                sources = installer.CONVERSATION_OVERLAP_SOURCES if overlap else installer.LIVE_REPAIR_REQUIRED
                self.receipt.update(packagingMethod=installer.LIVE_REPAIR_PACKAGING, cleanBuildReceiptSHA256="7" * 64,
                                    changedProductionSources=sorted(sources))
            else:
                self.receipt.update(packagingMethod="clean_optimised_swiftpm_build",
                                    changedProductionSources=sorted(installer.COVERAGE_DECODING))
        elif native:
            self.receipt.update(packagingMethod="clean_optimised_swiftpm_build", compatiblePredecessorBuild=older,
                                liveSchedulerSource=installer.LIVE_SCHEDULER_SOURCE,
                                changedOverlapReaderSources=["UI/ViewModels/ConversationReading.swift"],
                                optionalLivePreview={"defaultEnabled": True, "explicitCPUChoicePreserved": True})
        else:
            self.receipt.update(completeUnsignedMachOMatches=True, packagingMethod="worker_resource_update_from_signed_application")
        self.receipt_path.write_text(json.dumps(self.receipt))

    def author_pair(self, older, old_source, newer, new_source):
        pins = []
        for build, bundle, source in ((older, self.installed, old_source), (newer, self.candidate, new_source)):
            path = bundle / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes())
            info.update(CFBundleVersion=build, RetraceSourceCommit=source, RetraceBuildGitRevision=source)
            path.write_bytes(plistlib.dumps(info))
            pins.append((source, installer.digest(bundle / "Contents/MacOS/Retrace"), installer.digest(path)))
        old, new = pins
        self.receipt.update(localBuildVersion=newer, sourceCommit=new[0], installedBuildAtPreparation=older,
                            installedSourceAtPreparation=old[0], installedExecutableAtPreparationSHA256=old[1],
                            installedInfoPlistAtPreparationSHA256=old[2], packagedBinarySHA256=new[1],
                            candidateInfoPlistSHA256=new[2])
        return old, new

    def author_verified_transcription_pair(self):
        older, newer = installer.SMALLER_SCREENSHOTS_BUILD, installer.VERIFIED_TRANSCRIPTION_BUILD
        old, new = self.author_pair(older, installer.SMALLER_SCREENSHOTS_COMMIT, newer, "8" * 40)
        self.enterContext(patch.dict(installer.SMALLER_SCREENSHOTS_RELEASES, {older: old}))
        worker = "0ebd0b2fac1457afd40de7de3ea2a8ad304b2d42c2cb11f4be82b9cd8b9ecfcb"
        sources = sorted(installer.VERIFIED_TRANSCRIPTION_SOURCES)
        name = installer.VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY
        vendor = installer.VERIFIED_TRANSCRIPTION_WHISPER_SHA256
        library = self.candidate / "Contents/lib" / name
        library.parent.mkdir()
        library.write_bytes(b"authored packaged Whisper library")
        self.receipt.update(
            compatiblePredecessorBuild=older, signedPredecessorSourceCommit=old[0],
            verifiedTranscriptionBaseSource=installer.VERIFIED_TRANSCRIPTION_BASE,
            verifiedTranscriptionBaseTree=installer.VERIFIED_TRANSCRIPTION_BASE_TREE,
            changedProductionSources=sources,
            changedProductionSourceSHA256={path: "a" * 64 for path in sources},
            changedWhisperVendorSHA256=vendor,
            whisperInputSHA256={name: vendor[f"Vendors/whisper/lib/{name}"]},
            packagedWhisperLibrarySHA256=installer.digest(library),
            packagingMethod=installer.LIVE_REPAIR_PACKAGING, cleanBuildReceiptSHA256="b" * 64,
            rawReleaseBinarySHA256="c" * 64, releaseBuildLogSHA256="d" * 64,
            fullTestReceiptSHA256="e" * 64, fullTestLogSHA256="f" * 64,
            fullTestSummary={"tests": 2244, "passed": 2202, "skipped": 42, "failedTests": 0},
            predecessorWorkerManifestSHA256=worker, worker={"manifestSHA256": worker, "workerExecuted": False},
            optionalLivePreview={"defaultEnabled": True, "explicitCPUChoicePreserved": True},
            bundleIdentifier="io.retrace.app", deepStrictAllArchitectures=True, hardenedRuntime=True,
            candidateLaunched=False, runtimePermissionsQueried=False, installedExecutableAndPlistUnchanged=True,
        )
        # Deliberately use an authored formatting to prove staging retains the exact verified bytes.
        self.receipt_path.write_text(json.dumps(self.receipt) + "\n")
        return {newer: new}, {newer: installer.digest(self.receipt_path)}

    def requireExchange(self):
        try:
            installer.check_exchange_support(self.root)
        except ValueError as error:
            if isinstance(error.__cause__, OSError) and error.__cause__.errno == errno.ENOTSUP:
                self.skipTest("Use an APFS fixture volume to exercise real app exchange")
            raise

    def prepare_saved_speech_pair(self, follow_up=False, contention=False, quiet=False, smaller=False):
        self.requireExchange()
        if smaller:
            self.december_pair(smaller_screenshots=True)
            version = installer.SMALLER_SCREENSHOTS_BUILD
            signing_pins = installer.SMALLER_SCREENSHOTS_SIGNING_RECEIPTS
        elif quiet:
            self.december_pair(quiet_background=True)
            version = installer.QUIET_BACKGROUND_BUILD
            signing_pins = installer.QUIET_BACKGROUND_SIGNING_RECEIPTS
        elif contention:
            self.december_pair(saved_speech_contention=True)
            version = installer.SAVED_SPEECH_CONTENTION_BUILD
            signing_pins = installer.SAVED_SPEECH_CONTENTION_SIGNING_RECEIPTS
        elif follow_up:
            self.december_pair(saved_speech_follow_up=True)
            version = installer.SAVED_SPEECH_FOLLOW_UP_BUILD
            signing_pins = installer.SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPTS
        else:
            self.december_pair(saved_speech=True)
            version = installer.SAVED_SPEECH_BUILD
            signing_pins = installer.SAVED_SPEECH_SIGNING_RECEIPTS
        self.receipt_path.write_text(json.dumps(self.receipt, indent=2, sort_keys=True) + "\n")
        self.enterContext(patch.dict(signing_pins, {version: installer.digest(self.receipt_path)}))
        self.prepare()

    def testFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped(self):
        self.prepare_saved_speech_pair()
        self.assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped()

    def testFailedFollowUpInstallRestoresUnchangedPairOnlyWhileStopped(self):
        self.prepare_saved_speech_pair(follow_up=True)
        self.assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped()

    def testFailedContentionRepairInstallRestoresUnchangedPairOnlyWhileStopped(self):
        self.prepare_saved_speech_pair(contention=True)
        self.assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped()

    def testFailedQuietBackgroundInstallRestoresUnchangedPairOnlyWhileStopped(self):
        self.prepare_saved_speech_pair(quiet=True)
        self.assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped()

    def testFailedSmallerScreenshotsInstallRestoresUnchangedPairOnlyWhileStopped(self):
        self.prepare_saved_speech_pair(smaller=True)
        self.assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped()

    def testFailedVerifiedTranscriptionInstallRestoresUnchangedPairOnlyWhileStopped(self):
        self.requireExchange()
        packages, receipts = self.author_verified_transcription_pair()
        with (patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages),
              patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipts)):
            self.prepare()
            self.assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped()

    def assertFailedInstallVerificationRestoresUnchangedPairOnlyWhileStopped(self):
        checked_pair = installer.installed_candidate
        for stopped in [True, False]:
            with self.subTest(stopped=stopped):
                original = checked_pair(self.installed, self.recovery / "Alternate.app", installer.read_receipt(self.recovery / "receipt.json"))
                guard = Mock(side_effect=[None, None if stopped else ValueError("writer started")])
                with patch.object(installer, "installed_candidate", side_effect=[original, ValueError("post-swap failure")]):
                    with self.assertRaisesRegex(ValueError, "post-swap failure" if stopped else "writer started"):
                        self.change("install", guard)
                self.assertEqual(guard.call_count, 2)
                self.assertEqual(self.change("status")["readerInstalled"], not stopped)

    def testFailedInstallNeverRestoresDamagedPredecessor(self):
        self.prepare_saved_speech_pair()
        original = self.installed.stat().st_ino
        exchange = installer.exchange

        def damage_previous(left, right):
            exchange(left, right)
            (right / "Contents/MacOS/Retrace").write_bytes(b"corrupt")

        with patch.object(installer, "exchange", side_effect=damage_previous) as swap:
            with self.assertRaisesRegex(ValueError, "differs from the signed release"):
                self.change("install")
        self.assertEqual(swap.call_count, 1)
        self.assertEqual((self.recovery / "Alternate.app").stat().st_ino, original)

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

    def testIntegratedPairRequiresItsSpecificSourcePlistAndExecutable(self):
        expected = self.integrated()
        with patch.dict(installer.INTEGRATED_RELEASES, {}, clear=True):
            with self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)
        with patch.dict(installer.INTEGRATED_RELEASES, {"2612.7.2": expected}):
            self.assertEqual(installer.read_receipt(self.receipt_path)["localBuildVersion"], "2612.7.2")
            for field in ("sourceCommit", "packagedBinarySHA256", "candidateInfoPlistSHA256", "localBuildVersion"):
                self.receipt_path.write_text(json.dumps(dict(self.receipt, **{field: "wrong"})))
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testWorkerUpdateRequiresBothExactSignedAppsAndNativeIdentity(self):
        self.december_pair()
        self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
        for field in ("sourceCommit", "packagedBinarySHA256", "candidateInfoPlistSHA256", "localBuildVersion",
                      "installedBuildAtPreparation", "installedSourceAtPreparation", "installedExecutableAtPreparationSHA256",
                      "installedInfoPlistAtPreparationSHA256", "completeUnsignedMachOMatches", "packagingMethod"):
            with self.subTest(field=field):
                self.receipt_path.write_text(json.dumps(dict(self.receipt, **{field: "wrong"})))
                with self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testCompatibleWorkerRollbackPreservesHoldTombstoneAndReadsNoHistory(self):
        self.requireExchange()
        self.december_pair()
        self.sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        self.sql("INSERT INTO retrace_audio_privacy_interval VALUES('held'),('deleted_interval')")
        before = installer.database_metadata(self.library)
        old_app = self.installed.stat().st_ino
        self.prepare()
        with patch.object(installer, "verify_november_rollback", side_effect=AssertionError("wrong contract")):
            self.assertTrue(self.change("install")["changed"])
            self.assertTrue(self.change("rollback")["changed"])
        self.assertEqual(self.installed.stat().st_ino, old_app)
        self.assertEqual(before, installer.database_metadata(self.library))
        self.assertEqual(self.sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid"), [("held",), ("deleted_interval",)])

    def testNativeLivePreviewRequiresBothFingerprintsAndTheVerifiedDefault(self):
        self.december_pair(native=True)
        self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
        for key in ("installedBuildAtPreparation", "installedSourceAtPreparation", "installedExecutableAtPreparationSHA256",
                    "installedInfoPlistAtPreparationSHA256", "sourceCommit", "packagedBinarySHA256", "candidateInfoPlistSHA256",
                    "packagingMethod", "compatiblePredecessorBuild", "optionalLivePreview", "liveSchedulerSource",
                    "changedOverlapReaderSources"):
            with self.subTest(key=key):
                self.receipt_path.write_text(json.dumps(dict(self.receipt, **{key: "incorrect"})))
                with self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)
        self.receipt_path.write_text(json.dumps(dict(self.receipt, optionalLivePreview={"defaultEnabled": False, "explicitCPUChoicePreserved": True})))
        with self.assertRaisesRegex(ValueError, "verified"):
            installer.read_receipt(self.receipt_path)
        for sources in ([], ["UI/Tests/Fake.swift"], [[]]):
            self.receipt_path.write_text(json.dumps(dict(self.receipt, changedOverlapReaderSources=sources)))
            with self.subTest(sources=sources), self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)

    def testNativeLiveRollbackPreservesBothIntervalsAndExactPreviousApp(self):
        self.requireExchange()
        self.december_pair(native=True)
        self.sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        self.sql("INSERT INTO retrace_audio_privacy_interval VALUES('held'),('deleted_interval')")
        before, original = installer.database_metadata(self.library), self.installed.stat().st_ino
        self.prepare()
        self.assertTrue(self.change("install")["changed"])
        self.assertTrue(self.change("rollback")["changed"])
        self.assertEqual((installer.database_metadata(self.library), self.installed.stat().st_ino), (before, original))
        self.assertEqual(self.sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid"), [("held",), ("deleted_interval",)])

    def testCoverageReleaseRequiresTheExactUpdatePairAndSameWorker(self):
        self.december_pair(coverage=True)
        self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
        for key in ("installedBuildAtPreparation", "installedSourceAtPreparation", "installedExecutableAtPreparationSHA256",
                    "installedInfoPlistAtPreparationSHA256", "sourceCommit", "packagedBinarySHA256", "candidateInfoPlistSHA256",
                    "compatiblePredecessorBuild", "predecessorWorkerManifestSHA256", "worker", "packagingMethod",
                    "optionalLivePreview", "changedProductionSources"):
            with self.subTest(key=key):
                self.receipt_path.write_text(json.dumps(dict(self.receipt, **{key: "incorrect"})))
                with self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)
        for invalid in ([], [[]], [*sorted(installer.COVERAGE_DECODING), "Database/Migrations/Unexpected.swift"]):
            self.receipt_path.write_text(json.dumps(dict(self.receipt, changedProductionSources=invalid)))
            with self.subTest(sources=invalid), self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)

    def testRegisteredBuildsCannotExchangeTheirSignedPackageReceipts(self):
        for version, pin in installer.INTEGRATED_RELEASES.items():
            payload = dict(self.receipt, localBuildVersion=version, sourceCommit=pin[0],
                           packagedBinarySHA256=pin[1], candidateInfoPlistSHA256=pin[2])
            self.receipt_path.write_text(json.dumps(payload))
            self.assertEqual(installer.read_receipt(self.receipt_path)["localBuildVersion"], version)
            for other in installer.INTEGRATED_RELEASES.keys() - {version}:
                self.receipt_path.write_text(json.dumps(dict(payload, localBuildVersion=other)))
                with self.subTest(version=version, relabelled=other), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testLiveRepairRequiresTheExactSignedPairAndCleanBuildReceipt(self):
        self.december_pair(live_repair=True)
        self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
        for change in ({"installedExecutableAtPreparationSHA256": "4" * 64}, {"packagedBinarySHA256": "5" * 64},
                       {"cleanBuildReceiptSHA256": None}, {"changedProductionSources": ["App/Other.swift"]},
                       {"packagingMethod": "verified_incremental_optimised_swiftpm_plan"}):
            self.receipt_path.write_text(json.dumps({**self.receipt, **change}))
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)

    def testConversationOverlapPinsTheCleanBuildAndCompatibleReaderPair(self):
        self.december_pair(overlap=True)
        self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
        for change in (
            {"installedBuildAtPreparation": "2612.9.1"},
            {"installedInfoPlistAtPreparationSHA256": "4" * 64},
            {"packagedBinarySHA256": "5" * 64},
            {"cleanBuildReceiptSHA256": None},
            {"changedProductionSources": self.receipt["changedProductionSources"][1:]},
            {"changedProductionSources": ["App/Other.swift", *self.receipt["changedProductionSources"]]},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **change}))
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)

    def testConversationScrollingRequiresThePinnedReceiptAndExactSignedPredecessor(self):
        version = installer.READER_SCROLL_BUILD
        self.december_pair(scroll=version)
        with self.assertRaisesRegex(ValueError, "verified"):
            installer.read_receipt(self.receipt_path)
        with patch.dict(installer.READER_SCROLL_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
            self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
            self.receipt_path.write_text(self.receipt_path.read_text() + "\n")
            with self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)
        for change in (
            {"installedBuildAtPreparation": LIVE_RECOVERY_BUILD},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"changedProductionSourceSHA256": {}},
            {"changedProductionSources": self.receipt["changedProductionSources"][1:]},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **change}))
            with patch.dict(installer.READER_SCROLL_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testConversationScrollingFollowUpPinsExactAppPairAndPreservesAuthoredDatabaseOnRollback(self):
        version = installer.READER_SCROLL_FOLLOW_UP_BUILD
        self.december_pair(scroll=version)
        with self.assertRaisesRegex(ValueError, "verified"):
            installer.read_receipt(self.receipt_path)
        native = self.receipt["changedProductionSources"]
        hashes = self.receipt["changedProductionSourceSHA256"]
        for change in (
            {"installedBuildAtPreparation": installer.LIVE_RECOVERY_FOLLOW_UP_BUILD},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"packagedBinarySHA256": "5" * 64},
            {"changedProductionSourceSHA256": {}},
            {"changedProductionSources": [*native, "App/LiveAudioContextReader.swift"]},
            {"changedProductionSources": native[1:],
             "changedProductionSourceSHA256": {path: hashes[path] for path in native[1:]}},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **change}))
            with patch.dict(installer.READER_SCROLL_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)
        canonical = json.dumps(self.receipt, indent=2, sort_keys=True) + "\n"
        self.receipt_path.write_text(canonical)
        with patch.dict(installer.READER_SCROLL_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
            self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
            self.receipt_path.write_text(canonical + "\n")
            with self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)
            self.receipt_path.write_text(canonical)
            self.requireExchange()
            database = installer.database_metadata(self.library)
            previous = self.installed.stat().st_ino
            self.prepare()
            self.assertTrue(self.change("install")["readerInstalled"])
            self.assertEqual(previous, (self.recovery / "Alternate.app").stat().st_ino)
            self.assertTrue(self.change("rollback")["changed"])
            self.assertEqual(previous, self.installed.stat().st_ino)
            self.assertEqual(database, installer.database_metadata(self.library))

    def testMetadataUpdatePinsAppPairReceiptAndExactSourceScope(self):
        self.december_pair(metadata=True)
        version = installer.METADATA_BUILD
        canonical = json.dumps(self.receipt, indent=2, sort_keys=True) + "\n"
        self.receipt_path.write_text(canonical)
        with self.assertRaisesRegex(ValueError, "verified"):
            installer.read_receipt(self.receipt_path)
        with patch.dict(installer.METADATA_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
            self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
            with patch.dict(installer.METADATA_RELEASES, {version: None}):
                with self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)
            self.receipt_path.write_text(canonical + "\n")
            with self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)
            self.receipt_path.write_text(canonical)
            self.requireExchange()
            database = installer.database_metadata(self.library)
            original = self.installed.stat().st_ino
            self.prepare()
            self.assertTrue(self.change("install")["readerInstalled"])
            self.assertEqual(original, (self.recovery / "Alternate.app").stat().st_ino)
            self.assertTrue(self.change("rollback")["changed"])
            self.assertEqual(original, self.installed.stat().st_ino)
            self.assertEqual(database, installer.database_metadata(self.library))

    def testMetadataUpdateRejectsIncompatibleBuildPrivacyOrSourceEvidence(self):
        self.december_pair(metadata=True)
        version = installer.METADATA_BUILD
        sources = self.receipt["changedProductionSources"]
        for change in (
            {"installedBuildAtPreparation": installer.READER_SCROLL_BUILD},
            {"installedSourceAtPreparation": "4" * 40},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"installedInfoPlistAtPreparationSHA256": "4" * 64},
            {"packagedBinarySHA256": "5" * 64},
            {"metadataBaseSource": "6" * 40},
            {"changedProductionSources": sources[1:]},
            {"changedProductionSources": [*sources, "App/LiveAudioContextReader.swift"]},
            {"changedProductionSourceSHA256": {}},
            {"predecessorWorkerManifestSHA256": "7" * 64},
            {"cleanBuildReceiptSHA256": None},
            {"signedEntitlementsMatchSource": False},
            {"matchesInstalledDesignatedRequirement": False},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **change}))
            with patch.dict(installer.METADATA_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testStorageUpdatePinsReceiptAndPreservesCompatiblePrivacyState(self):
        self.december_pair(storage=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.STORAGE_BUILD, installer.STORAGE_SIGNING_RECEIPTS)

    def assertPinnedReceiptPreservesCompatiblePrivacy(self, version, signing_pins):
        canonical = json.dumps(self.receipt, indent=2, sort_keys=True) + "\n"
        self.receipt_path.write_text(canonical)
        with self.assertRaisesRegex(ValueError, "verified"):
            installer.read_receipt(self.receipt_path)
        with patch.dict(signing_pins, {version: installer.digest(self.receipt_path)}):
            self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
            self.receipt_path.write_text(canonical + "\n")
            with self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)
            self.receipt_path.write_text(canonical)
            self.requireExchange()
            self.sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
            states = [("held",), ("deleted_interval",)]
            for state in states:
                self.sql("INSERT INTO retrace_audio_privacy_interval VALUES(?)", state)
            database = installer.database_metadata(self.library)
            original = self.installed.stat().st_ino
            self.prepare()
            self.assertEqual((self.recovery / "receipt.json").read_text(), canonical)
            self.assertTrue(self.change("install")["readerInstalled"])
            self.assertEqual(original, (self.recovery / "Alternate.app").stat().st_ino)
            self.assertTrue(self.change("rollback")["changed"])
            self.assertEqual(original, self.installed.stat().st_ino)
            self.assertEqual(database, installer.database_metadata(self.library))
            self.assertEqual(self.sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid"), states)
            self.assertEqual(self.sql("SELECT id FROM authored"), [(37,)])

    def testStorageUpdateRejectsUnpinnedReleaseAndSourceEvidence(self):
        self.december_pair(storage=True)
        version = installer.STORAGE_BUILD
        sources = self.receipt["changedProductionSources"]
        source_hashes = self.receipt["changedProductionSourceSHA256"]
        for mutation in (
            {"localBuildVersion": "2612.16.2"},
            {"installedBuildAtPreparation": installer.READER_SCROLL_FOLLOW_UP_BUILD},
            {"compatiblePredecessorBuild": installer.READER_SCROLL_FOLLOW_UP_BUILD},
            {"installedSourceAtPreparation": "4" * 40},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"installedInfoPlistAtPreparationSHA256": "4" * 64},
            {"sourceCommit": "4" * 40},
            {"packagedBinarySHA256": "5" * 64},
            {"candidateInfoPlistSHA256": "5" * 64},
            {"storageBaseSource": "6" * 40},
            {"changedProductionSources": sources[1:]},
            {"changedProductionSources": ["App/Other.swift", *sources]},
            {"changedProductionSourceSHA256": {**source_hashes, "App/Other.swift": "b" * 64}},
            {"changedProductionSourceSHA256": {**source_hashes, sources[0]: "wrong"}},
            {"predecessorWorkerManifestSHA256": "7" * 64},
            {"optionalLivePreview": {"defaultEnabled": True, "explicitCPUChoicePreserved": False}},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **mutation}))
            with patch.dict(installer.STORAGE_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
                with self.subTest(mutation=mutation), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

        pending = ("PENDING_STORAGE_BINARY", "PENDING_STORAGE_PLIST")
        self.receipt_path.write_text(json.dumps(dict(
            self.receipt, packagedBinarySHA256=pending[0], candidateInfoPlistSHA256=pending[1],
        )))
        with patch.dict(installer.STORAGE_RELEASES, {version: (self.receipt["sourceCommit"], *pending)}):
            with patch.dict(installer.STORAGE_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
                with self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testAudioRefinementUpdatePinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(audio_refinement=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.AUDIO_REFINEMENT_BUILD,
                                                           installer.AUDIO_REFINEMENT_SIGNING_RECEIPTS)

    def testAudioRefinementUpdateRejectsChangedReleaseEvidence(self):
        self.december_pair(audio_refinement=True)
        version = installer.AUDIO_REFINEMENT_BUILD
        sources = self.receipt["changedProductionSources"]
        for mutation in (
            {"localBuildVersion": "2612.21.2"},
            {"compatiblePredecessorBuild": installer.METADATA_BUILD},
            {"installedSourceAtPreparation": "4" * 40},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"installedInfoPlistAtPreparationSHA256": "4" * 64},
            {"sourceCommit": "5" * 40},
            {"packagedBinarySHA256": "5" * 64},
            {"candidateInfoPlistSHA256": "5" * 64},
            {"audioRefinementBaseSource": "6" * 40},
            {"changedProductionSources": sources[1:]},
            {"changedProductionSourceSHA256": {}},
            {"worker": {"manifestSHA256": "7" * 64}},
            {"cleanBuildReceiptSHA256": None},
            {"optionalLivePreview": {"defaultEnabled": True, "explicitCPUChoicePreserved": False}},
            {"signedEntitlementsMatchSource": False},
            {"matchesInstalledDesignatedRequirement": False},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **mutation}))
            with patch.dict(installer.AUDIO_REFINEMENT_SIGNING_RECEIPTS, {version: installer.digest(self.receipt_path)}):
                with self.subTest(mutation=mutation), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testTranscriptQualityUpdatePinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(transcript_quality=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.TRANSCRIPT_QUALITY_BUILD,
                                                           installer.TRANSCRIPT_QUALITY_SIGNING_RECEIPTS)

    def testTranscriptQualityFollowUpPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(transcript_quality_follow_up=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD,
                                                           installer.TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPTS)

    def testTranscriptQualityUpdateRejectsChangedReleaseEvidence(self):
        self.december_pair(transcript_quality=True)
        self.assertRejectsChangedQualityEvidence(installer.TRANSCRIPT_QUALITY_BUILD,
                                                 installer.TRANSCRIPT_QUALITY_SIGNING_RECEIPTS,
                                                 "transcriptQualityBaseSource")

    def testTranscriptQualityFollowUpRejectsChangedReleaseEvidence(self):
        self.december_pair(transcript_quality_follow_up=True)
        self.assertRejectsChangedQualityEvidence(installer.TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD,
                                                 installer.TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPTS,
                                                 "transcriptQualityFollowUpBaseSource")

    def testAudioReviewSchedulingPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(audio_review_scheduling=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.AUDIO_REVIEW_SCHEDULING_BUILD,
                                                           installer.AUDIO_REVIEW_SCHEDULING_SIGNING_RECEIPTS)

    def testAudioReviewSchedulingRejectsChangedReleaseEvidence(self):
        self.december_pair(audio_review_scheduling=True)
        self.assertRejectsChangedQualityEvidence(installer.AUDIO_REVIEW_SCHEDULING_BUILD,
                                                 installer.AUDIO_REVIEW_SCHEDULING_SIGNING_RECEIPTS,
                                                 "audioReviewSchedulingBaseSource")

    def testSavedSpeechPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(saved_speech=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.SAVED_SPEECH_BUILD,
                                                           installer.SAVED_SPEECH_SIGNING_RECEIPTS)

    def testSavedSpeechRejectsChangedReleaseEvidence(self):
        self.december_pair(saved_speech=True)
        self.assertRejectsChangedQualityEvidence(installer.SAVED_SPEECH_BUILD,
                                                 installer.SAVED_SPEECH_SIGNING_RECEIPTS,
                                                 "savedSpeechBaseSource")

    def testSavedSpeechOriginalSigningReceiptRemainsAccepted(self):
        path = Path(__file__).resolve().parents[2] / "docs/fixtures/release-validation/review-2612.23.1-signing.json"
        self.assertEqual(installer.read_receipt(path)["localBuildVersion"], installer.SAVED_SPEECH_BUILD)

    def testSavedSpeechFollowUpPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(saved_speech_follow_up=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.SAVED_SPEECH_FOLLOW_UP_BUILD,
                                                           installer.SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPTS)

    def testSavedSpeechFollowUpRejectsChangedReleaseEvidence(self):
        self.december_pair(saved_speech_follow_up=True)
        self.assertRejectsChangedQualityEvidence(installer.SAVED_SPEECH_FOLLOW_UP_BUILD,
                                                 installer.SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPTS,
                                                 "savedSpeechFollowUpBaseSource")

    def testSavedSpeechFollowUpSigningReceiptRemainsAccepted(self):
        path = Path(__file__).resolve().parents[2] / "docs/fixtures/release-validation/review-2612.23.2-signing.json"
        self.assertEqual(installer.read_receipt(path)["localBuildVersion"], installer.SAVED_SPEECH_FOLLOW_UP_BUILD)

    def testSavedSpeechContentionPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(saved_speech_contention=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.SAVED_SPEECH_CONTENTION_BUILD,
                                                           installer.SAVED_SPEECH_CONTENTION_SIGNING_RECEIPTS)

    def testSavedSpeechContentionRejectsChangedReleaseEvidence(self):
        self.december_pair(saved_speech_contention=True)
        self.assertRejectsChangedQualityEvidence(installer.SAVED_SPEECH_CONTENTION_BUILD,
                                                 installer.SAVED_SPEECH_CONTENTION_SIGNING_RECEIPTS,
                                                 "savedSpeechContentionBaseSource")

    def testSavedSpeechContentionSigningReceiptRemainsAccepted(self):
        path = Path(__file__).resolve().parents[2] / "docs/fixtures/release-validation/review-2612.23.3-signing.json"
        self.assertEqual(installer.read_receipt(path)["localBuildVersion"], installer.SAVED_SPEECH_CONTENTION_BUILD)

    def testQuietBackgroundPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(quiet_background=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.QUIET_BACKGROUND_BUILD,
                                                           installer.QUIET_BACKGROUND_SIGNING_RECEIPTS)

    def testQuietBackgroundRejectsChangedReleaseEvidence(self):
        self.december_pair(quiet_background=True)
        self.assertRejectsChangedQualityEvidence(installer.QUIET_BACKGROUND_BUILD,
                                                 installer.QUIET_BACKGROUND_SIGNING_RECEIPTS,
                                                 "quietBackgroundBaseSource")

    def testQuietBackgroundSigningReceiptRemainsAccepted(self):
        path = Path(__file__).resolve().parents[2] / "docs/fixtures/release-validation/review-2612.28.3-signing.json"
        self.assertEqual(installer.read_receipt(path)["localBuildVersion"], installer.QUIET_BACKGROUND_BUILD)

    def testSmallerScreenshotsPinsSignedPairAndPreservesPrivacyDuringRollback(self):
        self.december_pair(smaller_screenshots=True)
        self.assertPinnedReceiptPreservesCompatiblePrivacy(installer.SMALLER_SCREENSHOTS_BUILD,
                                                           installer.SMALLER_SCREENSHOTS_SIGNING_RECEIPTS)

    def testSmallerScreenshotsRejectsChangedReleaseEvidence(self):
        self.december_pair(smaller_screenshots=True)
        self.assertRejectsChangedQualityEvidence(installer.SMALLER_SCREENSHOTS_BUILD,
                                                 installer.SMALLER_SCREENSHOTS_SIGNING_RECEIPTS,
                                                 "smallerScreenshotsBaseSource")

    def testVerifiedTranscriptionRequiresIndependentPackageAndReceiptPins(self):
        packages, receipts = self.author_verified_transcription_pair()
        for package_pin, receipt_pin in (({}, {}), (packages, {}), ({}, receipts)):
            with (self.subTest(package_pin=bool(package_pin), receipt_pin=bool(receipt_pin)),
                  patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, package_pin, clear=True),
                  patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipt_pin, clear=True),
                  self.assertRaisesRegex(ValueError, "pinned Retrace transcription package and signing receipt")):
                self.prepare()
            self.assertFalse(self.recovery.exists())
        with (patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages),
              patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipts)):
            self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
            self.receipt_path.write_bytes(self.receipt_path.read_bytes() + b"\n")
            with self.assertRaisesRegex(ValueError, "pinned Retrace transcription package and signing receipt"):
                installer.read_receipt(self.receipt_path)

    def testVerifiedTranscriptionRejectsMalformedEvidenceEvenWithReceiptPin(self):
        packages, _ = self.author_verified_transcription_pair()
        version = installer.VERIFIED_TRANSCRIPTION_BUILD
        sources = self.receipt["changedProductionSources"]
        hashes = self.receipt["changedProductionSourceSHA256"]
        vendor = self.receipt["changedWhisperVendorSHA256"]
        summary = self.receipt["fullTestSummary"]
        changes = (
            {"installedBuildAtPreparation": installer.QUIET_BACKGROUND_BUILD},
            {"compatiblePredecessorBuild": installer.QUIET_BACKGROUND_BUILD},
            {"installedSourceAtPreparation": installer.VERIFIED_TRANSCRIPTION_BASE},
            {"signedPredecessorSourceCommit": installer.VERIFIED_TRANSCRIPTION_BASE},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"installedInfoPlistAtPreparationSHA256": "4" * 64},
            {"verifiedTranscriptionBaseSource": installer.SMALLER_SCREENSHOTS_COMMIT},
            {"verifiedTranscriptionBaseTree": "4" * 40},
            {"sourceCommit": "4" * 40},
            {"packagedBinarySHA256": "4" * 64},
            {"candidateInfoPlistSHA256": "4" * 64},
            {"changedProductionSources": sources[1:]},
            {"changedProductionSources": sorted([*sources, "App/Other.swift"])},
            {"changedProductionSources": sorted([*sources, sources[0]])},
            {"changedProductionSourceSHA256": {}},
            {"changedProductionSourceSHA256": {**hashes, sources[0]: "wrong"}},
            {"changedWhisperVendorSHA256": None},
            {"changedWhisperVendorSHA256": {**vendor, "Vendors/whisper/LICENSE": "4" * 64}},
            *({"changedWhisperVendorSHA256": {**vendor, path: "4" * 64}} for path in vendor),
            *({"changedWhisperVendorSHA256": {key: value for key, value in vendor.items() if key != path}}
              for path in vendor),
            {"whisperInputSHA256": {installer.VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY: "4" * 64}},
            {"whisperInputSHA256": {}},
            {"packagedWhisperLibrarySHA256": None},
            {"packagedWhisperLibrarySHA256": "malformed"},
            {"predecessorWorkerManifestSHA256": "4" * 64, "worker": {"manifestSHA256": "4" * 64,
                                                                    "workerExecuted": False}},
            {"worker": {**self.receipt["worker"], "workerExecuted": True}},
            {"optionalLivePreview": {"defaultEnabled": True, "explicitCPUChoicePreserved": False}},
            {"packagingMethod": "worker_resource_update_from_signed_application"},
            {"rawReleaseBinarySHA256": None},
            {"releaseBuildLogSHA256": None},
            {"cleanBuildReceiptSHA256": None},
            {"fullTestReceiptSHA256": None},
            {"fullTestLogSHA256": "wrong"},
            {"fullTestSummary": None},
            {"fullTestSummary": {**summary, "unexpected": 0}},
            {"fullTestSummary": {**summary, "failedTests": 1}},
            {"fullTestSummary": {**summary, "failedTests": False}},
            {"fullTestSummary": {**summary, "passed": summary["passed"] - 1}},
            {"fullTestSummary": {"tests": 2201, "passed": 2201, "skipped": 0, "failedTests": 0}},
            {"fullTestSummary": {"tests": 2202, "passed": 2159, "skipped": 43, "failedTests": 0}},
            {"fullTestSummary": {"tests": 2202, "passed": 2203, "skipped": -1, "failedTests": 0}},
            {"deepStrictAllArchitectures": False},
            {"signedEntitlementsMatchSource": False},
            {"matchesInstalledDesignatedRequirement": False},
            {"installedExecutableAndPlistUnchanged": False},
        )
        with patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages):
            for mutation in changes:
                self.receipt_path.write_text(json.dumps({**self.receipt, **mutation}))
                with (self.subTest(mutation=mutation),
                      patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS,
                                 {version: installer.digest(self.receipt_path)}),
                      self.assertRaisesRegex(ValueError, "verified transcription|verified, pinned|verified 2612.29.1")):
                    installer.read_receipt(self.receipt_path)

    def testVerifiedTranscriptionRefusesChangedPredecessorOrCandidateBundle(self):
        packages, receipts = self.author_verified_transcription_pair()
        initial_database = installer.database_metadata(self.library), installer.digest(self.database)
        with (patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages),
              patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipts)):
            for bundle in (self.installed, self.candidate):
                for name in ("Info.plist", "MacOS/Retrace"):
                    path = bundle / "Contents" / name
                    data = path.read_bytes()
                    # Keep the plist parseable while changing its exact digest.
                    path.write_bytes(data + b"\n")
                    try:
                        with (self.subTest(bundle=bundle.name, file=name),
                              self.assertRaisesRegex(ValueError, "Application differs from the signed release")):
                            self.prepare()
                    finally:
                        path.write_bytes(data)
                    self.assertFalse(self.recovery.exists())
                    self.assertEqual(initial_database, (installer.database_metadata(self.library), installer.digest(self.database)))

    def testVerifiedTranscriptionRefusesChangedMissingOrLinkedPackagedWhisper(self):
        packages, receipts = self.author_verified_transcription_pair()
        library = self.candidate / "Contents/lib" / installer.VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY
        original = library.read_bytes()
        elsewhere = self.root / "same-bytes.dylib"
        elsewhere.write_bytes(original)
        with (patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages),
              patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipts)):
            library.write_bytes(original + b"changed")
            with self.assertRaisesRegex(ValueError, "packaged Whisper library differs"):
                self.prepare()
            library.unlink()
            with self.assertRaisesRegex(ValueError, "packaged Whisper library differs"):
                self.prepare()
            library.symlink_to(elsewhere)
            with self.assertRaisesRegex(ValueError, "packaged Whisper library differs"):
                self.prepare()
        self.assertFalse(self.recovery.exists())

    def testVerifiedTranscriptionInstallAndRollbackPreserveReceiptAndAuthoredHistory(self):
        self.requireExchange()
        packages, receipts = self.author_verified_transcription_pair()
        self.sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        states = [("held",), ("deleted_interval",)]
        for state in states:
            self.sql("INSERT INTO retrace_audio_privacy_interval VALUES(?)", state)
        initial_database = installer.database_metadata(self.library), installer.digest(self.database)
        original_inode = self.installed.stat().st_ino
        with (patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages),
              patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipts)):
            self.prepare()
            alternate = self.recovery / "Alternate.app"
            staged_receipt = self.recovery / "receipt.json"
            original_receipt = self.receipt_path.read_bytes()
            self.assertEqual(staged_receipt.read_bytes(), original_receipt)
            staged_receipt.write_bytes(original_receipt + b"\n")
            with self.assertRaisesRegex(ValueError, "pinned Retrace transcription package and signing receipt"):
                self.change("install")
            self.assertEqual(original_inode, self.installed.stat().st_ino)
            staged_receipt.write_bytes(original_receipt)
            self.assertTrue(self.change("install")["readerInstalled"])
            self.assertEqual(original_inode, alternate.stat().st_ino)
            self.assertFalse(self.change("install")["changed"])
            self.assertEqual(initial_database, (installer.database_metadata(self.library), installer.digest(self.database)))
            result = self.change("rollback")
            self.assertTrue(result["changed"])
            self.assertFalse(result["readerInstalled"])
            self.assertEqual(original_inode, self.installed.stat().st_ino)
            self.assertEqual(initial_database, (installer.database_metadata(self.library), installer.digest(self.database)))
        self.assertEqual(self.sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid"), states)
        self.assertEqual(self.sql("SELECT id FROM authored"), [(37,)])

    def assertRejectsChangedQualityEvidence(self, version, receipt_pins, base_field):
        sources = self.receipt["changedProductionSources"]
        for mutation in (
            {"installedBuildAtPreparation": installer.STORAGE_BUILD},
            {"compatiblePredecessorBuild": installer.STORAGE_BUILD},
            {"installedSourceAtPreparation": "4" * 40},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"installedInfoPlistAtPreparationSHA256": "4" * 64},
            {"sourceCommit": "5" * 40},
            {"packagedBinarySHA256": "5" * 64},
            {"candidateInfoPlistSHA256": "5" * 64},
            {base_field: installer.STORAGE_COMMIT},
            {"changedProductionSources": sources[1:]},
            {"changedProductionSources": sorted([*sources, "App/Other.swift"])},
            {"changedProductionSourceSHA256": {}},
            {"changedProductionSourceSHA256": {**self.receipt["changedProductionSourceSHA256"], sources[0]: "bad"}},
            {"worker": {"manifestSHA256": "7" * 64}},
            {"cleanBuildReceiptSHA256": None},
            {"optionalLivePreview": {"defaultEnabled": True, "explicitCPUChoicePreserved": False}},
            {"signedEntitlementsMatchSource": False},
            {"matchesInstalledDesignatedRequirement": False},
        ):
            self.receipt_path.write_text(json.dumps({**self.receipt, **mutation}))
            with patch.dict(receipt_pins, {version: installer.digest(self.receipt_path)}):
                with self.subTest(mutation=mutation), self.assertRaisesRegex(ValueError, "verified"):
                    installer.read_receipt(self.receipt_path)

    def testLiveRecoveryPinsOnlyTheExactSignedPredecessorAndSuccessor(self):
        self.december_pair(recovery=LIVE_RECOVERY_BUILD)
        def write_signing_receipt(payload):
            self.receipt_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")

        write_signing_receipt(self.receipt)
        self.enterContext(patch.dict(installer.LIVE_RECOVERY_SIGNING_RECEIPTS, {
            LIVE_RECOVERY_BUILD: installer.digest(self.receipt_path),
        }))
        self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
        self.requireExchange()
        self.prepare()
        self.assertEqual(installer.read_receipt(self.recovery / "receipt.json"), self.receipt)
        hashes = self.receipt["changedProductionSourceSHA256"]
        first_path = self.receipt["changedProductionSources"][0]
        for change in (
            {"localBuildVersion": installer.CONVERSATION_OVERLAP_BUILD},
            {"installedBuildAtPreparation": installer.LIVE_REPAIR_BUILD},
            {"installedExecutableAtPreparationSHA256": "4" * 64},
            {"packagedBinarySHA256": "5" * 64},
            {"changedProductionSourceSHA256": {}},
            {"changedProductionSourceSHA256": {**hashes, first_path: "incorrect"}},
            {"changedProductionSourceSHA256": {**hashes, first_path: "b" * 64}},
            {"cleanBuildReceiptSHA256": "8" * 64},
            {"changedProductionSources": self.receipt["changedProductionSources"][1:]},
            {"worker": {"manifestSHA256": "6" * 64}},
        ):
            write_signing_receipt({**self.receipt, **change})
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "verified"):
                installer.read_receipt(self.receipt_path)

    def testLiveRecoveryFollowUpRequiresItsOwnPinnedReceiptFromTheOriginalPredecessor(self):
        follow_up = installer.LIVE_RECOVERY_FOLLOW_UP_BUILD
        self.december_pair(recovery=follow_up)
        write = self.receipt_path.write_text
        write(json.dumps(self.receipt))
        with patch.dict(installer.LIVE_RECOVERY_SIGNING_RECEIPTS, {follow_up: installer.digest(self.receipt_path)}):
            self.assertEqual(installer.read_receipt(self.receipt_path), self.receipt)
            for mutation in ({"localBuildVersion": LIVE_RECOVERY_BUILD},
                             {"installedBuildAtPreparation": LIVE_RECOVERY_BUILD},
                             {"followUpChangedProductionSources": []},
                             {"cleanBuildReceiptSHA256": "8" * 64}):
                with self.subTest(mutation=mutation), self.assertRaisesRegex(ValueError, "verified"):
                    write(json.dumps({**self.receipt, **mutation}))
                    installer.read_receipt(self.receipt_path)

    def testRealApfsRehearsalNeverSwapsItsSourceBundleOrOpensOtherHistory(self):
        self.requireExchange()
        with patch.dict(installer.INTEGRATED_RELEASES, {"2612.7.2": self.integrated()}):
            self.assertApfsRehearsalPreservesSourceAndHistory("heldAndErasedIntervalsPreventedRollback")

    def testVerifiedTranscriptionRehearsalKeepsBothOriginalsAndPrivateHistory(self):
        self.requireExchange()
        packages, receipts = self.author_verified_transcription_pair()
        source = installer.digest(self.candidate / "Contents/MacOS/Retrace")
        with (patch.dict(installer.VERIFIED_TRANSCRIPTION_RELEASES, packages, clear=True),
              patch.dict(installer.VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS, receipts, clear=True)):
            self.assertApfsRehearsalPreservesSourceAndHistory(
                "heldAndErasedIntervalsPreservedThroughCompatibleRollback")
        self.assertEqual(installer.digest(self.candidate / "Contents/MacOS/Retrace"), source)

    def testSavedSpeechContentionRehearsalPreservesSourceAndPrivacyHistory(self):
        self.requireExchange()
        self.december_pair(saved_speech_contention=True)
        self.receipt_path.write_text(json.dumps(self.receipt, indent=2, sort_keys=True) + "\n")
        with patch.dict(installer.SAVED_SPEECH_CONTENTION_SIGNING_RECEIPTS, {
            installer.SAVED_SPEECH_CONTENTION_BUILD: installer.digest(self.receipt_path),
        }):
            self.assertApfsRehearsalPreservesSourceAndHistory("heldAndErasedIntervalsPreservedThroughCompatibleRollback")

    def assertApfsRehearsalPreservesSourceAndHistory(self, privacy_field):
        inode = self.installed.stat().st_ino
        before = installer.database_metadata(self.library)
        try:
            result = installer.rehearse(self.installed, self.candidate, self.receipt_path, self.root,
                                        free_bytes=lambda _: installer.RESERVE + 10_000_000)
        except ValueError as error:
            if "requires an APFS fixture" in str(error):
                self.skipTest("Run on an APFS fixture volume")
            raise
        self.assertTrue(result["privateSignedSwapAndRollback"])
        self.assertTrue(result[privacy_field])
        self.assertEqual(before, installer.database_metadata(self.library))
        self.assertEqual(inode, self.installed.stat().st_ino)
        self.assertFalse(any(self.root.glob("retrace-signed-rehearsal-*")))

    def testPrivacyRollbackPermitsOnlyAbsentOrCancelledHoldsIncludingAfterReopen(self):
        installer.verify_november_rollback(self.library)
        self.sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        self.sql("INSERT INTO retrace_audio_privacy_interval VALUES('cancelled')")
        installer.verify_november_rollback(self.library)
        for protected in ("held", "deleted_interval", "future", None):
            self.sql("INSERT INTO retrace_audio_privacy_interval VALUES(?)", (protected,))
            meta = installer.database_metadata(self.library)
            with self.subTest(state=protected), self.assertRaisesRegex(ValueError, "cannot honour"):
                installer.verify_november_rollback(self.library)
            self.assertEqual(installer.database_metadata(self.library), meta)
            self.sql("DELETE FROM retrace_audio_privacy_interval WHERE state IS ?", (protected,))
        self.assertEqual(self.sql("SELECT id FROM authored"), [(37,)])

    def testCommittedWalOnlyHoldIsVisibleAndMissingWalIndexFailsClosed(self):
        with closing(sqlite3.connect(self.database)) as writer:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("PRAGMA wal_autocheckpoint=0")
            writer.execute("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
            writer.execute("INSERT INTO retrace_audio_privacy_interval VALUES('held')")
            writer.commit()
            before = installer.database_metadata(self.library)
            with self.assertRaisesRegex(ValueError, "cannot honour"):
                installer.verify_november_rollback(self.library)
            self.assertEqual(installer.database_metadata(self.library), before)
            offline = self.root / "missing-index"
            offline.mkdir()
            for f in ("retrace.db", "retrace.db-wal"):
                shutil.copyfile(self.library / f, offline / f)
            with self.assertRaisesRegex(ValueError, "shared-memory index"):
                installer.verify_november_rollback(offline)
            self.assertFalse((offline / "retrace.db-shm").exists())

    def testDowngradeKeepsNewReaderAfterHoldAppearsDuringAtomicExchange(self):
        self.requireExchange()
        with patch.dict(installer.INTEGRATED_RELEASES, {"2612.7.2": self.integrated()}):
            self.prepare()
            self.change("install")
            real_exchange = installer.exchange
            calls = []
            def transition(first, second):
                real_exchange(first, second)
                calls.append(1)
                if len(calls) == 1:
                    self.sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
                    self.sql("INSERT INTO retrace_audio_privacy_interval VALUES('deleted_interval')")
            with patch.object(installer, "exchange", side_effect=transition):
                with self.assertRaisesRegex(ValueError, "Database changed"):
                    self.change("rollback")
            self.assertEqual(len(calls), 2)
            self.assertTrue(self.change("status")["readerInstalled"])
            with self.assertRaisesRegex(ValueError, "cannot honour"):
                self.change("rollback")
            self.assertEqual(self.sql("SELECT id FROM authored"), [(37,)])

    def testIncompleteBlankPublicationAndNewFormatCompanionJobsDeferRollback(self):
        self.sql("CREATE TABLE retrace_verified_blank(staging_allocated INTEGER)")
        self.sql("INSERT INTO retrace_verified_blank VALUES(NULL)")
        with self.assertRaisesRegex(ValueError, "verified blank"):
            installer.verify_november_rollback(self.library)
        self.sql("UPDATE retrace_verified_blank SET staging_allocated=0")
        folder = self.library / ".retrace-blank-staging"
        folder.mkdir()
        work = folder / "fixture"
        work.mkdir()
        with self.assertRaisesRegex(ValueError, "unfinished"):
            installer.verify_november_rollback(self.library)
        work.rmdir()
        catalog = self.library / "context/companion/delivery/delivery.db"
        catalog.parent.mkdir(parents=True)
        self.sql("CREATE TABLE jobs(active INTEGER,kind TEXT,request BLOB)", path=catalog)
        self.sql("INSERT INTO jobs VALUES(1,'speaker',?)", (b'{"speaker":{}}',), catalog)
        installer.verify_november_rollback(self.library)
        for request in ({"processingStage": "repair", "speaker": {}}, {"speaker": {"source": "system"}}):
            self.sql("INSERT INTO jobs VALUES(1,'speaker',?)", (json.dumps(request).encode(),), catalog)
            with self.assertRaisesRegex(ValueError, "new-format"):
                installer.verify_november_rollback(self.library)
            self.sql("UPDATE jobs SET active=0", path=catalog)
        installer.verify_november_rollback(self.library)
        jobs = self.library / "context/companion/execution-routing/assignments"
        jobs.mkdir(parents=True)
        (jobs / "running.json").touch()
        with self.assertRaisesRegex(ValueError, "unfinished"):
            installer.verify_november_rollback(self.library)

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
