import unittest
from unittest.mock import patch

from verify_signed_bundle import (
    CONVERSATION_OVERLAP_SOURCES, COVERAGE_DECODING, LIVE_REPAIR_REQUIRED, MANIFEST_READERS, check_live_repair_build,
    LIVE_RECOVERY_SOURCES, check_live_recovery_build, check_live_recovery_follow_up_predecessor,
    READER_SCROLL_SOURCES, READER_SCROLL_FOLLOW_UP_SOURCES,
    reader_scroll_update_sources,
    combined_reader_changes, conversation_overlap_update_sources,
    coverage_update_sources, latency_update_sources, live_recovery_update_sources, live_repair_update_sources,
)


class NativeLiveUpdateTests(unittest.TestCase):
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
