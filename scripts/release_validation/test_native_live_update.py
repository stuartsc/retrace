import unittest

from verify_signed_bundle import MANIFEST_READERS, combined_reader_changes, latency_update_sources


class NativeLiveUpdateTests(unittest.TestCase):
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
