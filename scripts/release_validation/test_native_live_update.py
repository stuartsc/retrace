import json
from pathlib import Path
import plistlib
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import verify_signed_bundle as bundle
from verify_signed_bundle import (
    AUDIO_REFINEMENT_BUILD, AUDIO_REFINEMENT_COMMIT, AUDIO_REFINEMENT_SOURCES, AUDIO_REFINEMENT_SUPPORT, audio_refinement_update_sources, check_audio_refinement_predecessor,
    AUDIO_REVIEW_SCHEDULING_BASE, AUDIO_REVIEW_SCHEDULING_SOURCES, AUDIO_REVIEW_SCHEDULING_SUPPORT,
    AUDIO_REVIEW_SCHEDULING_BUILD, AUDIO_REVIEW_SCHEDULING_COMMIT,
    audio_review_scheduling_sources, check_audio_review_scheduling_predecessor,
    CONVERSATION_OVERLAP_SOURCES, COVERAGE_DECODING, LIVE_REPAIR_REQUIRED, MANIFEST_READERS, check_live_repair_build,
    LIVE_RECOVERY_SOURCES, check_live_recovery_build, check_live_recovery_follow_up_predecessor,
    METADATA_BASE, METADATA_PREDECESSOR_SOURCE, METADATA_SOURCES, READER_SCROLL_FOLLOW_UP_BUILD,
    QUIET_BACKGROUND_BASE, QUIET_BACKGROUND_NEW_SOURCES, QUIET_BACKGROUND_SOURCES, QUIET_BACKGROUND_SUPPORT,
    QUIET_BACKGROUND_TESTS, check_quiet_background_predecessor, quiet_background_sources,
    SAVED_SPEECH_CONTENTION_BUILD, SAVED_SPEECH_CONTENTION_COMMIT,
    READER_SCROLL_SOURCES, READER_SCROLL_FOLLOW_UP_SOURCES,
    SAVED_SPEECH_BASE, SAVED_SPEECH_BUILD, SAVED_SPEECH_COMMIT,
    SAVED_SPEECH_SOURCES, SAVED_SPEECH_SUPPORT, SAVED_SPEECH_TESTS,
    SAVED_SPEECH_CONTENTION_BASE, SAVED_SPEECH_CONTENTION_SOURCES, SAVED_SPEECH_CONTENTION_SUPPORT,
    SAVED_SPEECH_CONTENTION_TESTS, SAVED_SPEECH_FOLLOW_UP_BASE, SAVED_SPEECH_FOLLOW_UP_BUILD,
    SAVED_SPEECH_FOLLOW_UP_COMMIT, SAVED_SPEECH_FOLLOW_UP_SOURCES,
    SAVED_SPEECH_FOLLOW_UP_SUPPORT, SAVED_SPEECH_FOLLOW_UP_TESTS,
    check_saved_speech_contention_predecessor, saved_speech_contention_sources,
    check_saved_speech_follow_up_predecessor, check_saved_speech_predecessor,
    saved_speech_follow_up_sources, saved_speech_sources,
    QUIET_BACKGROUND_BUILD, QUIET_BACKGROUND_COMMIT,
    SMALLER_SCREENSHOTS_BASE, SMALLER_SCREENSHOTS_NEW_SOURCES, SMALLER_SCREENSHOTS_SOURCES,
    SMALLER_SCREENSHOTS_SUPPORT, SMALLER_SCREENSHOTS_TESTS,
    check_smaller_screenshots_predecessor, smaller_screenshots_sources,
    STORAGE_BUILD, STORAGE_COMMIT, STORAGE_RELEASE_RECORD, STORAGE_SOURCES, STORAGE_SUPPORT,
    check_storage_predecessor, storage_update_sources,
    TRANSCRIPT_QUALITY_BASE, TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_COMMIT,
    TRANSCRIPT_QUALITY_SOURCES, TRANSCRIPT_QUALITY_SUPPORT,
    TRANSCRIPT_QUALITY_FOLLOW_UP_BASE, TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT,
    TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES, TRANSCRIPT_QUALITY_FOLLOW_UP_SUPPORT,
    check_transcript_quality_follow_up_predecessor, transcript_quality_follow_up_sources,
    check_transcript_quality_predecessor, transcript_quality_update_sources,
    check_metadata_predecessor, metadata_update_sources, sha,
    reader_scroll_update_sources,
    combined_reader_changes, conversation_overlap_update_sources,
    coverage_update_sources, latency_update_sources, live_recovery_update_sources, live_repair_update_sources,
)


class NativeLiveUpdateTests(unittest.TestCase):
    def testTranscriptQualityBuildRequiresExactReviewedSources(self):
        self.assertTranscriptQualitySourceSet(transcript_quality_update_sources,
                                              TRANSCRIPT_QUALITY_SOURCES, TRANSCRIPT_QUALITY_SUPPORT)

    def testTranscriptQualityFollowUpRequiresExactReviewedSources(self):
        self.assertTranscriptQualitySourceSet(transcript_quality_follow_up_sources,
                                              TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES, TRANSCRIPT_QUALITY_FOLLOW_UP_SUPPORT)

    def testAudioReviewSchedulingRequiresExactReviewedSources(self):
        self.assertTranscriptQualitySourceSet(audio_review_scheduling_sources,
                                              AUDIO_REVIEW_SCHEDULING_SOURCES, AUDIO_REVIEW_SCHEDULING_SUPPORT)

    def testSavedSpeechRequiresExactReviewedSourcesAndTests(self):
        self.assertExactReviewSources(saved_speech_sources, SAVED_SPEECH_SOURCES,
                                      SAVED_SPEECH_TESTS, SAVED_SPEECH_SUPPORT)

    def testSavedSpeechFollowUpRequiresExactReviewedSourcesAndTests(self):
        self.assertExactReviewSources(saved_speech_follow_up_sources, SAVED_SPEECH_FOLLOW_UP_SOURCES,
                                      SAVED_SPEECH_FOLLOW_UP_TESTS, SAVED_SPEECH_FOLLOW_UP_SUPPORT)

    def testSavedSpeechContentionRequiresExactReviewedSourcesAndTests(self):
        self.assertExactReviewSources(saved_speech_contention_sources, SAVED_SPEECH_CONTENTION_SOURCES,
                                      SAVED_SPEECH_CONTENTION_TESTS, SAVED_SPEECH_CONTENTION_SUPPORT)

    def testQuietBackgroundRequiresExactReviewedSourcesAndTests(self):
        self.assertExactReviewSources(quiet_background_sources, QUIET_BACKGROUND_SOURCES,
                                      QUIET_BACKGROUND_TESTS, QUIET_BACKGROUND_SUPPORT)

    def testVerifiedTranscriptionAllowsOnlyReviewedSourceAndTestChanges(self):
        self.assertIn("App/Tests/SavedDraftSearchLatencyTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("Database/Tests/PendingAudioCommitTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/DataAdapter.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/Tests/LiveContextNativeViewTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("UI/Tests/SearchQueryPreservationTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("Processing/Audio/ExcerptReadingAgreement.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("Database/Queries/ConversationAudioLineage.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Shared/Protocols/TranscriptionProtocol.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("App/Tests/WindowedExcerptAudioTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("Database/Queries/AudioTranscriptionQueries.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Processing/Tests/RecordingLevelTimingTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/ConversationOverlapVerifier.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/ViewModels/ConversationRecordingOverlap.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("App/Tests/LiveTranscriptionNativeTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("UI/Tests/LiveContextWorkspaceTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/NativeFirstPassCoverage.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("App/Tests/NativeFirstPassCoverageTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("UI/ViewModels/LiveConversationModel.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/Tests/LiveConversationTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/Tests/LiveConversationStreamingTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("Shared/Models/ConversationAudioAnchor.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Shared/Models/NativeFirstPass.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/ViewModels/ConversationReading.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/Tests/ConversationReadingTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/WindowedExcerptAudio.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/Tests/WindowedExcerptPlaybackTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        for component in ("App", "Database"):
            for filename in ("RecoveryAudioPlayback", "RecoveryReviewReconciliation"):
                path = f"{component}/{filename}.swift"
                self.assertIn(path, bundle.VERIFIED_TRANSCRIPTION_SOURCES)
                self.assertIn(path, bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
            self.assertIn(f"{component}/Tests/RecoveryReviewReconciliationTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("Database/RecoveryReviewSources.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Processing/Tests/RecoverySuccessorFirstPassTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/Companion/EarlierRecordingReview.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("App/Companion/EarlierRecordingReview.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Database/Context/CompanionCandidatePersistence.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Database/Tests/CompanionEligibilityTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("UI/Tests/LiveContextRecordingFixture.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertEqual(bundle.VERIFIED_TRANSCRIPTION_BUILD, "2701.2.11")
        self.assertIn("Database/AudioPrivacyCleanup.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Storage/Audio/RegisteredAACEncoder.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/ViewModels/SimpleTimelineViewModel.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/Views/FullscreenTimeline/TimelineTapeView.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Storage/Tests/RegisteredAACEncoderTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("Storage/Audio/RegisteredAACEncoder.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("Storage/Tests/RegisteredAACEncoderTests.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("UI/Views/Audio/TranscriptTimelineSelection.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("UI/Tests/TranscriptCommandLifecycleTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("UI/Tests/TranscriptPanelViewportTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("UI/Views/Audio/TranscriptTimelineSelection.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("UI/Tests/TranscriptPanelViewportTests.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("App/Tests/ContinuousSpeechRecoveryTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        self.assertIn("App/Tests/ContinuousSpeechRecoveryTests.swift", bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
        self.assertIn("Shared/Models/VoiceRecognition.swift", bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        self.assertIn("Processing/Tests/NativeStreamingSpeechServiceTests.swift", bundle.VERIFIED_TRANSCRIPTION_TESTS)
        for path in ("UI/Views/Dashboard/DashboardView.swift", "UI/Views/Audio/TranscriptRecordingLoader.swift",
                     "UI/Views/Audio/TranscriptWindowController.swift", "Processing/Audio/ReviewModelLoader.swift",
                     "Processing/Audio/OlderCaptionReview.swift", "Shared/Models/RecordedCaption.swift"):
            self.assertIn(path, bundle.VERIFIED_TRANSCRIPTION_SOURCES)
        for name in ("MixedStockPhraseTests", "OlderCaptionReviewTests", "ReviewModelLoaderTests",
                     "SavedFollowingConfidenceTests"):
            path = f"Processing/Tests/{name}.swift"
            self.assertIn(path, bundle.VERIFIED_TRANSCRIPTION_NEW_FILES)
            self.assertIn(path, bundle.VERIFIED_TRANSCRIPTION_TESTS)
        required = bundle.VERIFIED_TRANSCRIPTION_SOURCES | bundle.VERIFIED_TRANSCRIPTION_TESTS
        changes = {path: "A" if path in bundle.VERIFIED_TRANSCRIPTION_NEW_FILES else "M" for path in required}
        changes.update({path: status for path, (status, _, _) in bundle.VERIFIED_TRANSCRIPTION_WHISPER_FILES.items()})
        self.assertEqual(bundle.verified_transcription_sources(changes), sorted(bundle.VERIFIED_TRANSCRIPTION_SOURCES))
        for extra in ("Package.resolved", "UI/Retrace.entitlements", "Database/Schema.swift",
                      "scripts/audio_worker/worker.py", "App/Other.swift", "App/Tests/Other.swift",
                      "Vendors/whisper/lib/libggml.dylib", "Vendors/whisper/include/whisper.h",
                      "docs/fixtures/release-validation/review-2612.28.3-signing.json"):
            with self.subTest(extra=extra), self.assertRaisesRegex(ValueError, "exact reviewed"):
                bundle.verified_transcription_sources({**changes, extra: "A"})
        for path in changes:
            with self.subTest(path=path):
                with self.assertRaisesRegex(ValueError, "exact reviewed"):
                    bundle.verified_transcription_sources({key: status for key, status in changes.items() if key != path})
                for status in {"A", "M", "D"} - {changes[path]}:
                    with self.assertRaisesRegex(ValueError, "reviewed file additions"):
                        bundle.verified_transcription_sources({**changes, path: status})

    def testVerifiedTranscriptionUsesTheExactSignedScreenUpdatePredecessor(self):
        record = "docs/fixtures/release-validation/review-2612.29.1-signing.json"
        pinned = (Path(__file__).resolve().parents[2] / record).read_bytes()
        receipt = json.loads(pinned)
        pair = receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]
        commit = "a" * 40
        with TemporaryDirectory() as temp:
            root = Path(temp)
            plist = root / "Contents/Info.plist"
            plist.parent.mkdir()
            fields = dict(CFBundleVersion=bundle.SMALLER_SCREENSHOTS_BUILD, RetraceSourceCommit=bundle.SMALLER_SCREENSHOTS_COMMIT,
                          RetraceBuildGitRevision=bundle.SMALLER_SCREENSHOTS_COMMIT)
            plist.write_bytes(plistlib.dumps(fields))
            with (patch.object(bundle, "tracked_bytes", return_value=pinned) as git,
                  patch.object(bundle, "verified_transcription_source", return_value={"example": True}) as check):
                result = bundle.check_verified_transcription_predecessor(root, commit, root, pair)
                self.assertEqual(result["signedPredecessorSourceCommit"], bundle.SMALLER_SCREENSHOTS_COMMIT)
                self.assertEqual(result["predecessorWorkerManifestSHA256"], receipt["worker"]["manifestSHA256"])
                git.assert_called_once_with(root, bundle.VERIFIED_TRANSCRIPTION_BASE, record)
                check.assert_called_once_with(root, commit)
                for bad_pair in (("wrong", pair[1]), (pair[0], "wrong")):
                    with self.assertRaisesRegex(ValueError, "exact signed 2612.29.1"):
                        bundle.check_verified_transcription_predecessor(root, commit, root, bad_pair)
                plist.write_bytes(plistlib.dumps({**fields, "RetraceBuildGitRevision": bundle.VERIFIED_TRANSCRIPTION_BASE}))
                with self.assertRaisesRegex(ValueError, "exact signed 2612.29.1"):
                    bundle.check_verified_transcription_predecessor(root, commit, root, pair)
            with patch.object(bundle, "tracked_bytes", return_value=pinned + b"\n"):
                with self.assertRaisesRegex(ValueError, "receipt differs from its pin"):
                    bundle.check_verified_transcription_predecessor(root, commit, root, pair)

    def testVerifiedTranscriptionNeedsTheReviewedAncestorAndRegularSourceFiles(self):
        repo, commit = Path("/authored/root"), "a" * 40
        required = bundle.VERIFIED_TRANSCRIPTION_SOURCES | bundle.VERIFIED_TRANSCRIPTION_TESTS
        status = {path: "A" if path in bundle.VERIFIED_TRANSCRIPTION_NEW_FILES else "M" for path in required}
        status.update({path: status for path, (status, _, _) in bundle.VERIFIED_TRANSCRIPTION_WHISPER_FILES.items()})
        records = {path: b"100644" for path in required}
        records.update({path: mode for path, (_, mode, _) in bundle.VERIFIED_TRANSCRIPTION_WHISPER_FILES.items()})

        def tree_entry(path, mode):
            return mode + b" blob " + b"e" * 40 + b"\t" + path.encode() + b"\0"

        raw_diff = b"".join(f"{status[path]}\0{path}\0".encode() for path in sorted(status))
        raw_tree = b"".join(tree_entry(path, records[path]) for path in sorted(records))
        response = [bundle.VERIFIED_TRANSCRIPTION_BASE_TREE, "", raw_diff, raw_tree]
        review = {path: sha(path.encode()) for path in required}
        expected = bundle.manifest_hash(review)
        vendor = bundle.VERIFIED_TRANSCRIPTION_WHISPER_SHA256
        hashes = {**review, **vendor}
        with (patch.object(bundle, "run", side_effect=response) as git,
              patch.object(bundle, "VERIFIED_TRANSCRIPTION_SWIFT_SHA256", expected),
              patch.object(bundle, "tracked", side_effect=lambda _, __, path: path),
              patch.object(bundle, "digest", side_effect=hashes.__getitem__)):
            result = bundle.verified_transcription_source(repo, commit)
            git.assert_any_call("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", bundle.VERIFIED_TRANSCRIPTION_BASE, commit)
            self.assertEqual(result["verifiedTranscriptionBaseTree"], bundle.VERIFIED_TRANSCRIPTION_BASE_TREE)
            self.assertEqual(result["changedProductionSourceSHA256"], {
                path: sha(path.encode()) for path in bundle.VERIFIED_TRANSCRIPTION_SOURCES})
            self.assertEqual(result["changedWhisperVendorSHA256"], vendor)
        # A different candidate can touch the very same reviewed files.
        for group in (bundle.VERIFIED_TRANSCRIPTION_SOURCES, bundle.VERIFIED_TRANSCRIPTION_TESTS):
            altered = {**hashes, min(group): sha(b"unreviewed bytes")}
            with (self.subTest(changed=min(group)),
                  patch.object(bundle, "run", side_effect=response),
                  patch.object(bundle, "VERIFIED_TRANSCRIPTION_SWIFT_SHA256", expected),
                  patch.object(bundle, "tracked", side_effect=lambda _, __, path: path),
                  patch.object(bundle, "digest", side_effect=altered.__getitem__)):
                with self.assertRaisesRegex(ValueError, "reviewed Swift"):
                    bundle.verified_transcription_source(repo, "b" * 40)
        for path in vendor:
            altered = {**hashes, path: sha(b"changed vendor bytes")}
            with (self.subTest(path=path),
                  patch.object(bundle, "run", side_effect=response),
                  patch.object(bundle, "VERIFIED_TRANSCRIPTION_SWIFT_SHA256", expected),
                  patch.object(bundle, "tracked", side_effect=lambda _, __, path: path),
                  patch.object(bundle, "digest", side_effect=altered.__getitem__),
                  self.assertRaisesRegex(ValueError, "reviewed Whisper vendor bytes")):
                bundle.verified_transcription_source(repo, commit)
            mode = records[path]
            wrong_regular_mode = b"100755" if mode == b"100644" else b"100644"
            for replacement in (b"", tree_entry(path, b"120000"), tree_entry(path, wrong_regular_mode)):
                rejected = raw_tree.replace(tree_entry(path, mode), replacement)
                with (self.subTest(path=path, replacement=replacement),
                      patch.object(bundle, "run", side_effect=[*response[:-1], rejected]),
                      self.assertRaisesRegex(ValueError, "regular tracked files")):
                    bundle.verified_transcription_source(repo, commit)
        with patch.object(bundle, "run", side_effect=["unreviewed tree"]):
            with self.assertRaisesRegex(ValueError, "baseline differs"):
                bundle.verified_transcription_source(repo, commit)
        with patch.object(bundle, "run", side_effect=[*response[:-1], raw_tree.replace(b"100644", b"120000", 1)]):
            with self.assertRaisesRegex(ValueError, "regular tracked files"):
                bundle.verified_transcription_source(repo, commit)

    def testTranscriptionEvidenceBindsNativeBuildAndFullSuiteToTheSameWorktree(self):
        root = Path("/authored/root")
        scratch = bundle.clean_transcription_scratch(root, "release")
        commit, binary, host = "a" * 40, "b" * 64, "c" * 64
        frozen = {"sourceCommit": commit, "sourceTree": "d" * 40, "sourceStillFrozen": True,
                  "changedWhisperVendorSHA256": bundle.VERIFIED_TRANSCRIPTION_WHISPER_SHA256}
        dependencies = {"sparkle": "e" * 40}
        test_log = (b"Build complete! (10s)\nTest Suite 'All tests' passed at 2026-12-29 19:00:00.123.\n"
                    b"\t Executed 2233 tests, with 36 tests skipped and 0 failures (0 unexpected) in 12.1 (12.2) seconds\n")
        build_log = (b"/Applications/Xcode.app/usr/bin/swiftc -module-name Retrace -O -target arm64-apple-macosx13.0\n"
                     b"Build of product 'Retrace' complete! (15.00s)\n")
        build = bundle.clean_transcription_receipt(root, "release", frozen, build_log, host, dependencies, binary)
        tests = bundle.clean_transcription_receipt(root, "debug", frozen, test_log, host, dependencies)
        self.assertEqual(tests["fullSuite"], dict(tests=2233, passed=2197, skipped=36, failedTests=0))
        self.assertIn("--disable-automatic-resolution", build["command"])
        self.assertNotIn("--filter", tests["command"])
        with (patch.object(bundle, "clean_transcription_snapshot", return_value=frozen),
              patch.object(bundle, "clean_transcription_host", return_value=host),
              patch.object(bundle, "clean_transcription_dependencies", return_value=dependencies)):
            check = bundle.check_verified_transcription_evidence
            self.assertEqual(check(root, scratch, commit, {}, binary, build_log, build, test_log, tests)["fullTestLogSHA256"],
                             sha(test_log))
            for invalid in ({**tests, "mode": "release"}, {**tests, "exit": False},
                            {**tests, "firstPartyArtifactsReused": True}, {**tests, "sourceCommit": "f" * 40},
                            {**tests, "buildHostFingerprintSHA256": "f" * 64},
                            {**tests, "changedWhisperVendorSHA256": {}},
                            {**tests, "command": tests["command"] + ["--filter", "OneTest"]}):
                with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "debug receipt differs"):
                    check(root, scratch, commit, {}, binary, build_log, build, test_log, invalid)
            with self.assertRaisesRegex(ValueError, "release receipt differs"):
                check(root, scratch, commit, {}, "3" * 64, build_log, build, test_log, tests)
            with self.assertRaisesRegex(ValueError, "release receipt differs"):
                check(root, scratch, commit, {}, binary, build_log,
                      {**build, "changedWhisperVendorSHA256": {}}, test_log, tests)
            with self.assertRaisesRegex(ValueError, "debug receipt differs"):
                check(root, scratch, commit, {}, binary, build_log, build, test_log + b"\n", tests)
            with self.assertRaisesRegex(ValueError, "isolated release scratch"):
                check(root, root / "other", commit, {}, binary, build_log, build, test_log, tests)
        for invalid in (test_log.replace(b"All tests", b"Selected tests"), test_log.replace(b"2233", b"2"),
                        test_log.replace(b"0 failures", b"1 failure"), test_log + b"Test Case 'bad' failed (0.1 seconds).\n"):
            with self.assertRaises(ValueError):
                bundle.transcription_full_suite(invalid)
        for invalid in (build_log.replace(b" -O ", b" -Onone "), build_log.replace(b"arm64", b"x86_64"),
                        build_log.splitlines(keepends=True)[-1]):
            with self.assertRaisesRegex(ValueError, "optimised arm64"):
                bundle.transcription_release_log(invalid)

    def testLegacyAndNewStagingVersionsHaveAnExplicitWorkflow(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            installed, checkout, stage = root / "Installed.app", root / "checkout", root / "stage"
            info = installed / "Contents/Info.plist"
            info.parent.mkdir(parents=True)
            stage.mkdir(mode=0o700)
            for prior, requested in (("2611.13.2", "2612.7.1"), ("2612.7.1", "2612.7.2"),
                                     ("2612.7.2", "2612.7.3"), ("2612.7.3", "2612.8.1"),
                                     (bundle.QUIET_BACKGROUND_BUILD, bundle.SMALLER_SCREENSHOTS_BUILD),
                                     (bundle.SMALLER_SCREENSHOTS_BUILD, bundle.VERIFIED_TRANSCRIPTION_BUILD)):
                info.write_bytes(plistlib.dumps({"CFBundleVersion": prior}))
                self.assertEqual(bundle.candidate_directory(stage, requested, installed, checkout), stage)
            for version in ("2612.29.2", "2612.29.3", "2612.29.4", "2612.29.5", "2612.29.6",
                            "2612.30.1", "2612.30.2", "2612.30.3", "2612.30.4", "2612.30.5", "2612.30.6",
                            "2612.30.7", "2612.30.8", "2612.30.9", "2612.30.10", "2612.30.11", "2612.30.12",
                            "2612.30.13", "2612.30.14", "2612.30.15", "2612.30.16", "2612.30.17", "2701.1.1"):
                with self.subTest(version=version), self.assertRaisesRegex(ValueError, "No signing workflow"):
                    bundle.candidate_directory(stage, version, installed, checkout)

    def testVerifiedTranscriptionRefusesToSignWithoutBothTestEvidenceFiles(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            installed, checkout, stage = root / "Installed.app", root / "checkout", root / "stage"
            info = installed / "Contents/Info.plist"
            info.parent.mkdir(parents=True)
            info.write_bytes(plistlib.dumps({"CFBundleVersion": bundle.SMALLER_SCREENSHOTS_BUILD}))
            stage.mkdir(mode=0o700)
            checkout.mkdir()
            args = ["verify_signed_bundle.py", "--source", str(checkout), "--commit", "a" * 40,
                    "--binary-sha256", "b" * 64, "--installed", str(installed), "--output", str(root / "out.json"),
                    "--release-log", str(root / "build.log"), "--stage-directory", str(stage),
                    "--local-build-version", bundle.VERIFIED_TRANSCRIPTION_BUILD]
            for extra in ([], ["--full-test-log", str(root / "test.log")], ["--full-test-receipt", str(root / "test.json")]):
                with self.subTest(extra=extra), patch("sys.argv", args + extra), patch.object(bundle, "run") as run:
                    with self.assertRaisesRegex(ValueError, "requires both the full test receipt"):
                        bundle.main()
                    run.assert_not_called()
                    self.assertEqual(list(stage.iterdir()), [])

    def testSmallerScreenshotsRequiresExactReviewedSourcesAndTests(self):
        self.assertExactReviewSources(smaller_screenshots_sources, SMALLER_SCREENSHOTS_SOURCES,
                                      SMALLER_SCREENSHOTS_TESTS, SMALLER_SCREENSHOTS_SUPPORT)

    def assertExactReviewSources(self, check_sources, sources, tests, support):
        required = sources | tests
        self.assertEqual(check_sources(required), sorted(sources))
        self.assertEqual(check_sources(required | support), sorted(sources))
        for path in required:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "exact reviewed"):
                check_sources(required - {path})
        for path in ("Package.resolved", "Database/Schema.swift", "App/Tests/Other.swift", "UI/Retrace.entitlements",
                     "scripts/audio_worker/runtime-pins.json",
                     "scripts/release_validation/install_live_reader.py",
                     "docs/fixtures/release-validation/review-2612.23.1-signing.json",
                     "docs/fixtures/release-validation/review-2612.23.2-signing.json"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "exact reviewed"):
                check_sources(required | {path})

    def assertTranscriptQualitySourceSet(self, check_sources, sources, support):
        self.assertEqual(check_sources(sources | support), sorted(sources))
        for path in ("Package.resolved", "Database/Schema.swift", "UI/Retrace.entitlements",
                     "scripts/audio_worker/runtime-pins.json", "App/Tests/Other.swift",
                     "docs/fixtures/release-validation/review-2612.21.1-signing.json",
                     "docs/fixtures/release-validation/quality-2612.21.2-signing.json",
                     "docs/fixtures/release-validation/review-2612.22.1-signing.json"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "exact reviewed"):
                check_sources(sources | {path})
        for path in sources:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "exact reviewed"):
                check_sources(sources - {path})

    def testTranscriptQualityBuildChecksPredecessorAndBothSourceBaselines(self):
        self.assertTranscriptQualityPredecessor(
            check_transcript_quality_predecessor, "TRANSCRIPT_QUALITY_COMMIT", TRANSCRIPT_QUALITY_BASE,
            TRANSCRIPT_QUALITY_SOURCES, AUDIO_REFINEMENT_BUILD, AUDIO_REFINEMENT_COMMIT,
            "review-2612.21.1-signing.json", "transcriptQualityBaseSource",
            new_source="Processing/Audio/TranscriptRevisionQuality.swift",
        )

    def testTranscriptQualityFollowUpChecksPredecessorAndBothSourceBaselines(self):
        self.assertTranscriptQualityPredecessor(
            check_transcript_quality_follow_up_predecessor, "TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT",
            TRANSCRIPT_QUALITY_FOLLOW_UP_BASE, TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES,
            TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_COMMIT,
            "quality-2612.21.2-signing.json", "transcriptQualityFollowUpBaseSource",
        )

    def testAudioReviewSchedulingChecksPredecessorAndBothSourceBaselines(self):
        self.assertTranscriptQualityPredecessor(
            check_audio_review_scheduling_predecessor, "AUDIO_REVIEW_SCHEDULING_COMMIT",
            AUDIO_REVIEW_SCHEDULING_BASE, AUDIO_REVIEW_SCHEDULING_SOURCES,
            TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT,
            "review-2612.22.1-signing.json", "audioReviewSchedulingBaseSource",
            freeze_error="frozen audio review scheduling",
        )

    def testSavedSpeechChecksPredecessorAndBothSourceBaselines(self):
        self.assertTranscriptQualityPredecessor(
            check_saved_speech_predecessor, "SAVED_SPEECH_COMMIT", SAVED_SPEECH_BASE, SAVED_SPEECH_SOURCES,
            AUDIO_REVIEW_SCHEDULING_BUILD, AUDIO_REVIEW_SCHEDULING_COMMIT,
            "review-2612.22.2-signing.json", "savedSpeechBaseSource",
            freeze_error="frozen saved speech", required_tests=SAVED_SPEECH_TESTS,
        )

    def testSavedSpeechFollowUpChecksPredecessorAndBothSourceBaselines(self):
        self.assertTranscriptQualityPredecessor(
            check_saved_speech_follow_up_predecessor, "SAVED_SPEECH_FOLLOW_UP_COMMIT",
            SAVED_SPEECH_FOLLOW_UP_BASE, SAVED_SPEECH_FOLLOW_UP_SOURCES,
            SAVED_SPEECH_BUILD, SAVED_SPEECH_COMMIT,
            "review-2612.23.1-signing.json", "savedSpeechFollowUpBaseSource",
            freeze_error="frozen saved speech follow-up", required_tests=SAVED_SPEECH_FOLLOW_UP_TESTS,
        )

    def testSavedSpeechContentionChecksPredecessorAndBothSourceBaselines(self):
        self.assertTranscriptQualityPredecessor(
            check_saved_speech_contention_predecessor, "SAVED_SPEECH_CONTENTION_COMMIT",
            SAVED_SPEECH_CONTENTION_BASE, SAVED_SPEECH_CONTENTION_SOURCES,
            SAVED_SPEECH_FOLLOW_UP_BUILD, SAVED_SPEECH_FOLLOW_UP_COMMIT,
            "review-2612.23.2-signing.json", "savedSpeechContentionBaseSource",
            freeze_error="frozen saved speech contention repair", required_tests=SAVED_SPEECH_CONTENTION_TESTS,
        )

    def testQuietBackgroundChecksPredecessorAndNewFiles(self):
        def check(**changed):
            return self.assertTranscriptQualityPredecessor(
                check_quiet_background_predecessor, "QUIET_BACKGROUND_COMMIT", QUIET_BACKGROUND_BASE, QUIET_BACKGROUND_SOURCES,
                SAVED_SPEECH_CONTENTION_BUILD, SAVED_SPEECH_CONTENTION_COMMIT,
                "review-2612.23.3-signing.json", "quietBackgroundBaseSource",
                freeze_error="frozen quiet background update", required_tests=QUIET_BACKGROUND_TESTS, **changed,
            )

        check(new_source=QUIET_BACKGROUND_NEW_SOURCES)
        with self.assertRaisesRegex(ValueError, "exactly the reviewed ones"):
            check(new_source={"App/ThermalPressure.swift"})

    def testSmallerScreenshotsChecksPredecessorAndNewFiles(self):
        def check(**changed):
            return self.assertTranscriptQualityPredecessor(
                check_smaller_screenshots_predecessor, "SMALLER_SCREENSHOTS_COMMIT", SMALLER_SCREENSHOTS_BASE,
                SMALLER_SCREENSHOTS_SOURCES, QUIET_BACKGROUND_BUILD, QUIET_BACKGROUND_COMMIT,
                "review-2612.28.3-signing.json", "smallerScreenshotsBaseSource",
                freeze_error="frozen smaller screenshots update", required_tests=SMALLER_SCREENSHOTS_TESTS, **changed,
            )

        check(new_source=SMALLER_SCREENSHOTS_NEW_SOURCES)
        with self.assertRaisesRegex(ValueError, "exactly the reviewed ones"):
            check(new_source={"Storage/WAL/WALFramePayload.swift"})

    def assertTranscriptQualityPredecessor(self, check_predecessor, commit_pin, baseline, sources,
                                           predecessor_build, predecessor_commit, receipt_name, base_field,
                                           new_source=None, freeze_error="frozen transcript quality", required_tests=()):
        commit = "a" * 40
        receipt_path = f"docs/fixtures/release-validation/{receipt_name}"
        prior_bytes = (Path(__file__).resolve().parents[2] / receipt_path).read_bytes()
        prior = json.loads(prior_bytes)
        pair = prior["packagedBinarySHA256"], prior["candidateInfoPlistSHA256"]
        native = sorted(sources)
        raw_diff = b"".join(path.encode() + b"\0" for path in sorted(set(native) | set(required_tests)))
        prior_tree = b"".join(path.encode() + b"\0" for path in native
                              if path != new_source and path not in (new_source or ()))
        git_results = ["", raw_diff, prior_tree] if new_source else ["", raw_diff]
        with TemporaryDirectory() as temp:
            root = Path(temp)
            info_file = root / "Contents/Info.plist"
            info_file.parent.mkdir()
            info = dict(CFBundleVersion=predecessor_build, RetraceSourceCommit=predecessor_commit,
                        RetraceBuildGitRevision=predecessor_commit)
            info_file.write_bytes(plistlib.dumps(info))
            for name in native:
                file = root / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(name.encode())

            def frozen_bytes(_, revision, name):
                if name == receipt_path:
                    self.assertEqual(revision, baseline)
                    return prior_bytes
                self.assertIn(revision, (commit, predecessor_commit))
                return name.encode() if revision == commit else b"predecessor source"

            with patch(f"verify_signed_bundle.{commit_pin}", commit), \
                 patch("verify_signed_bundle.tracked_bytes", side_effect=frozen_bytes), \
                 patch("verify_signed_bundle.run", side_effect=git_results) as git:
                details = check_predecessor(root, commit, root, pair)
                self.assertEqual(details[base_field], predecessor_commit)
                self.assertEqual(details["compatiblePredecessorBuild"], predecessor_build)
                self.assertEqual(details["predecessorWorkerManifestSHA256"], prior["worker"]["manifestSHA256"])
                self.assertEqual(details["changedProductionSourceSHA256"], {name: sha(name.encode()) for name in native})
                git.assert_any_call("/usr/bin/git", "-C", root, "merge-base", "--is-ancestor",
                                    baseline, commit)
                git.assert_any_call("/usr/bin/git", "-C", root, "diff", "--no-renames", "--name-only", "-z",
                                    baseline, commit, raw=True)
                if new_source:
                    git.assert_any_call("/usr/bin/git", "-C", root, "ls-tree", "-r", "-z", "--name-only",
                                        predecessor_commit, "--", *native, raw=True)
                git.side_effect = git_results
                with patch("verify_signed_bundle.tracked_bytes",
                           side_effect=lambda repo, revision, name: frozen_bytes(repo, commit, name)
                           if revision == predecessor_commit else frozen_bytes(repo, revision, name)), \
                     self.assertRaisesRegex(ValueError, "must differ from the previous build"):
                    check_predecessor(root, commit, root, pair)
                with self.assertRaisesRegex(ValueError, freeze_error):
                    check_predecessor(root, "b" * 40, root, pair)
                for other in (("2" * 64, pair[1]), (pair[0], "3" * 64)):
                    with self.subTest(pair=other), self.assertRaisesRegex(ValueError, f"exact signed {predecessor_build}"):
                        check_predecessor(root, commit, root, other)
                info_file.write_bytes(plistlib.dumps({**info, "RetraceBuildGitRevision": "b" * 40}))
                with self.assertRaisesRegex(ValueError, f"exact signed {predecessor_build}"):
                    check_predecessor(root, commit, root, pair)
            with patch(f"verify_signed_bundle.{commit_pin}", commit), \
                 patch("verify_signed_bundle.tracked_bytes", return_value=prior_bytes + b"\n"), \
                 self.assertRaisesRegex(ValueError, "signing receipt differs"):
                check_predecessor(root, commit, root, pair)

    def testAudioRefinementBuildRequiresExactReviewedSources(self):
        sources = AUDIO_REFINEMENT_SOURCES
        self.assertEqual(audio_refinement_update_sources(sources | AUDIO_REFINEMENT_SUPPORT), sorted(sources))
        for path in ("Package.resolved", "Database/Schema.swift", "UI/Retrace.entitlements",
                     "scripts/audio_worker/runtime-pins.json", "App/Tests/Other.swift",
                     "docs/fixtures/release-validation/storage-2612.16.1-signing.json"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "exact reviewed"):
                audio_refinement_update_sources(sources | {path})
        for path in sources:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "exact reviewed"):
                audio_refinement_update_sources(sources - {path})

    def testAudioRefinementBuildUsesPinnedSourceReceiptAndInstalledPair(self):
        commit = "a" * 40
        receipt_path = "docs/fixtures/release-validation/storage-2612.16.1-signing.json"
        prior_bytes = (Path(__file__).resolve().parents[2] / receipt_path).read_bytes()
        prior = json.loads(prior_bytes)
        pair = prior["packagedBinarySHA256"], prior["candidateInfoPlistSHA256"]
        native = sorted(AUDIO_REFINEMENT_SOURCES)
        raw_diff = b"".join(path.encode() + b"\0" for path in native)
        with TemporaryDirectory() as temp:
            root = Path(temp)
            info_file = root / "Contents/Info.plist"
            info_file.parent.mkdir()
            info = dict(CFBundleVersion=STORAGE_BUILD, RetraceSourceCommit=STORAGE_COMMIT,
                        RetraceBuildGitRevision=STORAGE_COMMIT)
            info_file.write_bytes(plistlib.dumps(info))
            for name in native:
                file = root / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(name.encode())

            def frozen_bytes(_, revision, name):
                if name == receipt_path:
                    self.assertEqual(revision, STORAGE_RELEASE_RECORD)
                    return prior_bytes
                self.assertIn(revision, (commit, STORAGE_COMMIT))
                return name.encode() if revision == commit else b"predecessor source"

            with patch("verify_signed_bundle.AUDIO_REFINEMENT_COMMIT", commit), \
                 patch("verify_signed_bundle.tracked_bytes", side_effect=frozen_bytes), \
                 patch("verify_signed_bundle.run", side_effect=["", raw_diff]) as git:
                details = check_audio_refinement_predecessor(root, commit, root, pair)
                self.assertEqual(details["audioRefinementBaseSource"], STORAGE_COMMIT)
                self.assertEqual(details["compatiblePredecessorBuild"], STORAGE_BUILD)
                self.assertEqual(details["predecessorWorkerManifestSHA256"], prior["worker"]["manifestSHA256"])
                self.assertEqual(details["changedProductionSourceSHA256"], {name: sha(name.encode()) for name in native})
                git.assert_any_call("/usr/bin/git", "-C", root, "merge-base", "--is-ancestor",
                                    STORAGE_RELEASE_RECORD, commit)
                git.assert_any_call("/usr/bin/git", "-C", root, "diff", "--no-renames", "--name-only", "-z",
                                    STORAGE_RELEASE_RECORD, commit, raw=True)
                with self.assertRaisesRegex(ValueError, "frozen audio refinement"):
                    check_audio_refinement_predecessor(root, "b" * 40, root, pair)
                for other in (("2" * 64, pair[1]), (pair[0], "3" * 64)):
                    with self.subTest(pair=other), self.assertRaisesRegex(ValueError, "exact signed 2612.16.1"):
                        check_audio_refinement_predecessor(root, commit, root, other)
                info_file.write_bytes(plistlib.dumps({**info, "RetraceBuildGitRevision": "b" * 40}))
                with self.assertRaisesRegex(ValueError, "exact signed 2612.16.1"):
                    check_audio_refinement_predecessor(root, commit, root, pair)
            with patch("verify_signed_bundle.AUDIO_REFINEMENT_COMMIT", commit), \
                 patch("verify_signed_bundle.tracked_bytes", return_value=prior_bytes + b"\n"), \
                 self.assertRaisesRegex(ValueError, "signing receipt differs"):
                check_audio_refinement_predecessor(root, commit, root, pair)

    def testStorageBuildIsLimitedToReviewedCaptureAndWriters(self):
        self.assertEqual(storage_update_sources(STORAGE_SOURCES | STORAGE_SUPPORT), sorted(STORAGE_SOURCES))
        for extra in ("Database/Schema.swift", "UI/Retrace.entitlements", "Package.resolved",
                      "scripts/audio_worker/worker.py", "Capture/Audio/MicrophoneAudioCapture.swift"):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                storage_update_sources(STORAGE_SOURCES | {extra})
        for missing in STORAGE_SOURCES:
            with self.subTest(missing=missing), self.assertRaises(ValueError):
                storage_update_sources(STORAGE_SOURCES - {missing})

    def testStorageBuildRejectsDifferentSourceOrInstalledPair(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaisesRegex(ValueError, "frozen storage"):
                check_storage_predecessor(root, "a" * 40, root, ("binary", "plist"))
            (root / "Contents").mkdir()
            info = {"CFBundleVersion": "2612.15.1", "RetraceSourceCommit": "old", "RetraceBuildGitRevision": "old"}
            (root / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            prior = dict(localBuildVersion="2612.15.1", sourceCommit="old", packagedBinarySHA256="binary",
                         candidateInfoPlistSHA256="plist")
            with patch("verify_signed_bundle.tracked_bytes", return_value=json.dumps(prior).encode()):
                for pair in (("other", "plist"), ("binary", "other")):
                    with self.subTest(pair=pair), self.assertRaisesRegex(ValueError, "exact signed"):
                        check_storage_predecessor(root, STORAGE_COMMIT, root, pair)

    def testConversationScrollingRequiresTheExactReaderAndQueryChanges(self):
        sources = sorted(READER_SCROLL_SOURCES)
        self.assertEqual(reader_scroll_update_sources(sources + ["App/Tests/Reader.swift", "docs/rollback.md"]), sources)
        for changes in (sources[:-1], sources + ["Database/Migrations/V99.swift"],
                        sources + ["Capture/Audio/MicrophoneAudioCapture.swift"],
                        sources + ["App/AudioPrivacyController.swift"], sources + ["Package.resolved"],
                        sources + ["scripts/audio_worker/worker.py"], sources + ["UI/Retrace.entitlements"]):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "exact reviewed reader scope"):
                reader_scroll_update_sources(changes)

    def testConversationScrollingFollowUpRequiresTheExactReaderAndScrollChanges(self):
        sources = sorted(READER_SCROLL_FOLLOW_UP_SOURCES)
        self.assertEqual(reader_scroll_update_sources(sources + ["UI/Tests/Reader.swift"], READER_SCROLL_FOLLOW_UP_SOURCES),
                         sources)
        for changes in (sources[:-1], sources + ["Database/Queries/AudioTranscriptionQueries.swift"],
                        sources + ["App/LiveAudioContextReader.swift"], sources + ["UI/Retrace.entitlements"],
                        sources + ["UI/ViewModels/LiveContextWorkspaceModel.swift"],
                        sources + ["Package.resolved"], sources + ["scripts/audio_worker/worker.py"]):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "exact reviewed reader scope"):
                reader_scroll_update_sources(changes, READER_SCROLL_FOLLOW_UP_SOURCES)

    def testMetadataUpdateRequiresExactlyFiveReviewedProductionFiles(self):
        native = sorted(METADATA_SOURCES)
        supporting = ["Capture/Tests/SystemWindowPolicyTests.swift", "CHANGELOG.md",
                      "scripts/release_validation/verify_signed_bundle.py"]
        self.assertEqual(metadata_update_sources(native + supporting), native)
        for changes in (native[:-1], native + ["Capture/Audio/MicrophoneAudioCapture.swift"],
                        native + ["Capture/Tests/Unreviewed.swift"], native + ["Package.resolved"],
                        native + ["Database/Migrations/V99.swift"], native + ["UI/Retrace.entitlements"],
                        native + ["scripts/audio_worker/worker.py"]):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "reviewed production files"):
                metadata_update_sources(changes)

    def testMetadataPredecessorUsesThePinnedBaseAndExactSignedBundle(self):
        commit, executable, info_hash, worker = "a" * 40, "b" * 64, "c" * 64, "d" * 64
        receipt_name = "docs/fixtures/release-validation/conversation-freeze-2612.14.4-signing.json"
        receipt = dict(sourceCommit=METADATA_PREDECESSOR_SOURCE, localBuildVersion=READER_SCROLL_FOLLOW_UP_BUILD,
                       packagedBinarySHA256=executable, candidateInfoPlistSHA256=info_hash,
                       worker={"manifestSHA256": worker})
        prior_info = dict(CFBundleVersion=READER_SCROLL_FOLLOW_UP_BUILD,
                          RetraceSourceCommit=METADATA_PREDECESSOR_SOURCE,
                          RetraceBuildGitRevision=METADATA_PREDECESSOR_SOURCE)
        with TemporaryDirectory() as temp:
            repo = Path(temp)
            installed = repo / "Fixture.app"
            info = installed / "Contents/Info.plist"
            info.parent.mkdir(parents=True)
            info.write_bytes(plistlib.dumps(prior_info))
            prepared_sources = {}
            for source in METADATA_SOURCES:
                path = repo / source
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(source.encode())
                prepared_sources[source] = sha(source.encode())

            def frozen_contents(_, revision, path):
                if path == receipt_name:
                    self.assertEqual(revision, METADATA_BASE)
                    return json.dumps(receipt).encode()
                return b"old production bytes" if revision == METADATA_BASE else path.encode()

            raw_diff = b"".join(path.encode() + b"\0" for path in sorted(METADATA_SOURCES))
            with patch("verify_signed_bundle.tracked_bytes", side_effect=frozen_contents), \
                 patch("verify_signed_bundle.run", side_effect=["", raw_diff]) as git:
                details = check_metadata_predecessor(repo, commit, installed, (executable, info_hash))
                self.assertEqual(details["metadataBaseSource"], METADATA_BASE)
                self.assertEqual(details["predecessorWorkerManifestSHA256"], worker)
                self.assertEqual(details["changedProductionSourceSHA256"], prepared_sources)
                git.assert_any_call("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", METADATA_BASE, commit)
                git.assert_any_call("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                                    METADATA_BASE, commit, raw=True)
                for invalid in (("e" * 64, info_hash), (executable, "f" * 64)):
                    with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "exact signed 2612.14.4"):
                        check_metadata_predecessor(repo, commit, installed, invalid)
                info.write_bytes(plistlib.dumps({**prior_info, "RetraceBuildGitRevision": "f" * 40}))
                with self.assertRaisesRegex(ValueError, "exact signed 2612.14.4"):
                    check_metadata_predecessor(repo, commit, installed, (executable, info_hash))

    def testLiveRepairPreservesTheCaptureAndStorageContract(self):
        expected = sorted(LIVE_REPAIR_REQUIRED | {"App/LiveTranscriptionController.swift"})
        self.assertEqual(live_repair_update_sources([*expected, "App/Tests/LiveConversationStreamingTests.swift"]), expected)
        for paths in (["docs/installation.md"], [*expected, "Database/Migrations/New.swift"],
                      [*expected, "App/AudioPrivacyController.swift"], [*expected, "Capture/Audio/AudioCaptureManager.swift"],
                      [*expected, "Package.resolved"], [*expected, "scripts/audio_worker/worker.py"]):
            with self.subTest(paths=paths), self.assertRaisesRegex(ValueError, "outside the verified"):
                live_repair_update_sources(paths)

    def testConversationOverlapRequiresTheExactReviewScope(self):
        readers = sorted(CONVERSATION_OVERLAP_SOURCES)
        self.assertEqual(conversation_overlap_update_sources(readers + ["Database/Tests/Overlap.swift"]), readers)
        for paths in (readers[:-1], readers[1:], readers + ["Database/Migrations/V99_New.swift"],
                      readers + ["App/LiveTranscriptionController.swift"], readers + ["Package.resolved"]):
            with self.subTest(paths=paths), self.assertRaisesRegex(ValueError, "reader scope"):
                conversation_overlap_update_sources(paths)

    def testCleanLiveRepairRequiresExactFrozenSourceAndProduct(self):
        sources = sorted(LIVE_REPAIR_REQUIRED)
        commit, binary, log = "1" * 40, "2" * 64, "3" * 64
        receipt = dict(sourceCommit=commit, cleanNativeBuild=True,
                       rawReleaseBinarySHA256=binary, releaseBuildLogSHA256=log, changedProductionSources=sources,
                       sourceStillFrozen=True)
        check_live_repair_build(receipt, commit, binary, log, sources)
        for changes in ({"sourceStillFrozen": False}, {"releaseBuildLogSHA256": "5" * 64},
                        {"cleanNativeBuild": False}, {"sourceCommit": "0" * 40}):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "requires the verified clean build"):
                check_live_repair_build({**receipt, **changes}, commit, binary, log, sources)

    def testLiveRecoveryExcludesWindowServerAndDependencyChanges(self):
        native = sorted(LIVE_RECOVERY_SOURCES)
        supporting = ["Processing/Tests/Refinement.swift", "Capture/Tests/MicrophoneInputRoutingTests.swift"]
        self.assertEqual(live_recovery_update_sources(native + supporting), native)
        for changes in (native[:-1], native + ["Capture/ScreenCapture/CGWindowListCapture.swift"],
                        native + ["Capture/Tests/SystemWindowPolicyTests.swift"],
                        native + ["Package.resolved"], native + ["Database/Migrations/V99.swift"],
                        native + ["scripts/audio_worker/worker.py"], native + ["UI/Retrace.entitlements"]):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "exact reviewed app scope"):
                live_recovery_update_sources(changes)

    def testLiveRecoveryRequiresExactSourceHashesAndCleanOfflineBuild(self):
        hashes = {name: "a" * 64 for name in LIVE_RECOVERY_SOURCES}
        package_lock = "b" * 64
        receipt = dict(exit=0, firstPartyArtifactsReused=False, automaticDependencyResolutionEnabled=False,
                       packageLockSHA256=package_lock, changedProductionSourceSHA256=hashes)
        check_live_recovery_build(receipt, hashes, package_lock)
        for changes in ({"exit": 1}, {"firstPartyArtifactsReused": True}, {"automaticDependencyResolutionEnabled": True},
                        {"packageLockSHA256": "c" * 64}, {"changedProductionSourceSHA256": {}}):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "exact source hashes"):
                check_live_recovery_build({**receipt, **changes}, hashes, package_lock)

    def testLiveRecoveryFollowUpCannotRelabelTheSameProductionSource(self):
        native = sorted(LIVE_RECOVERY_SOURCES)
        details = {"changedProductionSources": native}
        with patch("verify_signed_bundle.check_live_recovery_predecessor", return_value=details), \
             patch("verify_signed_bundle.run", side_effect=["", b""]):
            with self.assertRaisesRegex(ValueError, "must change production source"):
                check_live_recovery_follow_up_predecessor(None, "a" * 40, None, None)
        with patch("verify_signed_bundle.check_live_recovery_predecessor", return_value=details), \
             patch("verify_signed_bundle.run", side_effect=["", native[0].encode() + b"\0"]):
            receipt = check_live_recovery_follow_up_predecessor(None, "b" * 40, None, None)
            self.assertEqual(receipt["followUpChangedProductionSources"], native[:1])

    def testCoverageUpdateRequiresBothDecodingAndPublicationAndPreservesTheStoreContract(self):
        expected = sorted(COVERAGE_DECODING | {"UI/Views/Dashboard/ConversationReadingView.swift", "Shared/Models/VoiceRecognition.swift"})
        supporting = ["App/Tests/Coverage.swift", "docs/installation.md", "scripts/validate_noninteractive.py",
                      "scripts/test_validate_noninteractive.py"]
        self.assertEqual(coverage_update_sources([*expected, *supporting]), expected)
        for paths in (["App/LocalWindowedPreviewRecognizer.swift"], [*expected, "Database/Migrations/New.swift"],
                      [*expected, "scripts/audio_worker/worker.py"], [*expected, "App/AudioPrivacyController.swift"],
                      [*expected, "Shared/Protocols/AudioCaptureProtocol.swift"],
                      [*expected, "Vendors/whisper/lib/libwhisper.1.dylib"], [*expected, "UI/Retrace.entitlements"]):
            with self.subTest(paths=paths), self.assertRaisesRegex(ValueError, "coverage repair"):
                coverage_update_sources(paths)

    def testSpeedOnlyAndDocumentationChangesCannotBePackagedAsTheCombinedUpdate(self):
        reader = "UI/ViewModels/ConversationReading.swift"
        self.assertEqual(combined_reader_changes([reader, "UI/Tests/ConversationReadingTests.swift"]), [reader])
        for changes in ([], ["App/BackgroundProcessingGovernor.swift"], ["docs/conversation.md"],
                        ["UI/Views/Dashboard/ConversationReadingView.swift"]):
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "no saved-conversation overlap"):
                combined_reader_changes(changes)

    def testCompatibleRollbackRequiresTheSameSchemasPrivacyAndWorkerContracts(self):
        live = ["App/Audio/WhisperConfigLoader.swift", "App/ResourceProcessingPolicy.swift",
                "UI/ViewModels/LiveContextWorkspaceModel.swift"]
        validated = live + ["UI/Tests/LiveContextWorkspaceTests.swift", "CHANGELOG.md", "Vendors/whisper/README.md",
                            "scripts/live_preview_benchmark/run_signed.py"]
        self.assertEqual(latency_update_sources(validated), sorted(live))
        readback = [*MANIFEST_READERS, "UI/ViewModels/ConversationRecordingOverlap.swift"]
        self.assertEqual(latency_update_sources([*validated, *readback, "Database/Tests/SpokenMarkerPersistenceTests.swift"]),
                         sorted([*live, *readback]))
        for path in ("Database/Migrations/V39_NewContract.swift", "App/AudioPrivacyController.swift",
                     "Storage/Audio/ExactAudioDecoder.swift", "scripts/audio_worker/contract.py",
                     "App/ServiceContainer.swift", "Vendors/whisper/lib/libwhisper.1.dylib", "Package.swift"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "outside the verified"):
                latency_update_sources([*validated, path])
        with self.assertRaisesRegex(ValueError, "outside the verified"):
            latency_update_sources(["UI/ViewModels/LiveContextWorkspaceModel.swift"])
