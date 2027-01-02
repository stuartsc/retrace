"""Verify an optimised Retrace executable in a never-launched Developer ID bundle.

Provide the full frozen Git commit and the executable hash independently recorded when the
clean release build completed. The installed app supplies only its public signing identity.
"""
import argparse
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

LIBRARIES = ("libwhisper.1.dylib", "libggml.dylib", "libggml-base.dylib",
             "libggml-cpu.dylib", "libggml-blas.dylib", "libggml-metal.dylib")
USAGE = ("NSMicrophoneUsageDescription", "NSScreenCaptureUsageDescription", "NSAppleEventsUsageDescription")
SYSTEM_PATHS = ("/System/Library/", "/usr/lib/")
ALLOWED_RPATHS = {"/usr/lib/swift", "@loader_path", "@executable_path/../lib", "@executable_path/../Frameworks"}
SIGN = "/usr/bin/codesign"
PREVIEW_MODEL_SHA256 = "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b"
PREVIEW_MODEL_BYTES = 77_694_699


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def run(*args, raw=False, timeout=90):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{Path(args[0]).name}: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout if raw else (result.stdout + result.stderr).decode().strip()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(path):
    with path.open("rb") as fh:
        return hashlib.file_digest(fh, "sha256").hexdigest()


def manifest_hash(files):
    return sha(json.dumps(files, sort_keys=True, separators=(",", ":")).encode())


def tree(folder):
    result = {}
    for path in sorted(folder.rglob("*")):
        name = path.relative_to(folder).as_posix()
        if path.is_symlink():
            require(not path.readlink().is_absolute() and path.resolve(strict=True).is_relative_to(folder.resolve()),
                    "Framework symlink escapes its bundle")
            result[name] = "link:" + str(path.readlink())
        elif path.is_file():
            result[name] = digest(path)
        else:
            require(path.is_dir(), "Unexpected special file in package inputs")
    return result


def tracked_bytes(repo, commit, name):
    return run("/usr/bin/git", "-C", repo, "show", f"{commit}:{name}", raw=True)


def preview_decoder_defaults(repo, commit, model, scratch):
    """Exercise the frozen Swift selection code without opening Retrace or reading its preferences."""
    probe = scratch / "preview-defaults-probe"
    probe.mkdir()
    shared = probe / "AppPaths.swift"
    selector = probe / "WhisperConfigLoader.swift"
    shared.write_bytes(tracked_bytes(repo, commit, "Shared/AppPaths.swift"))
    selector.write_bytes(tracked_bytes(repo, commit, "App/Audio/WhisperConfigLoader.swift"))
    driver = probe / "main.swift"
    shutil.copyfile(Path(__file__).with_name("live_preview_defaults_probe.swift"), driver)
    module = probe / "Shared.swiftmodule"
    obj = probe / "Shared.o"
    run("/usr/bin/xcrun", "swiftc", "-j1", "-parse-as-library", "-module-name", "Shared",
        "-emit-module", "-emit-module-path", module, "-emit-object", shared, "-o", obj, timeout=300)
    executable = probe / "preview-defaults"
    included = ["-D", "CAN_SELECT_BUNDLED_MODEL"] if "static let includedModelURL" in selector.read_text() else []
    run("/usr/bin/xcrun", "swiftc", "-j1", "-I", probe, *included, selector, driver, obj, "-o", executable, timeout=300)
    configured = probe / "configured-model.bin"
    configured.write_bytes(b"lmgg")
    def evaluate(mode):
        return json.loads(run(executable, model, configured, mode, raw=True))
    automatic, cpu = evaluate("unmodified"), evaluate("explicitCPU")
    active = automatic["selectedIncludedModel"]
    require(automatic == {"selectedIncludedModel": active, "selectedConfiguredModel": not active, "requestsMetal": active}
            and cpu == {"selectedIncludedModel": False, "selectedConfiguredModel": True, "requestsMetal": False},
            "Unexpected native Live decoder preference behaviour")
    return {"defaultEnabled": active, "defaultScope": "localFallbackDecoderWithUnmodifiedDecoderPreferences",
            "explicitCPUChoicePreserved": True, "selectorSourceSHA256": digest(selector)}


LIVE_SCHEDULER_SOURCE = "7f2b3d2732102612de89b3e7e385531dbae99a77"
OVERLAP_READERS = {"UI/ViewModels/ConversationReading.swift", "UI/ViewModels/ConversationRecordingOverlap.swift"}
MANIFEST_READERS = {"App/AppCoordinator.swift", "App/TimelineMarkerService.swift", "Database/Context/ContextDatabase.swift",
                    "Database/Queries/ConversationAudioLineage.swift"}

COVERAGE_DECODING = {"App/LocalWindowedPreviewRecognizer.swift", "App/WindowedRecordingExcerpts.swift"}
COVERAGE_SOURCES = COVERAGE_DECODING | {
    "App/LiveTranscriptionController.swift", "Shared/Models/ConversationAudioAnchor.swift", "Shared/Models/VoiceRecognition.swift",
    "Shared/Models/WindowedRecordingExcerpt.swift", "Database/Queries/ConversationAudioLineage.swift",
    "Processing/Audio/AudioProcessingManager.swift", "Database/Queries/AudioTranscriptionQueries.swift",
    "UI/ViewModels/ConversationReading.swift", "UI/ViewModels/ConversationRecordingOverlap.swift", "UI/ViewModels/LiveConversationModel.swift",
    "UI/Views/Dashboard/ConversationReadingView.swift", "UI/Views/Dashboard/LiveContextWorkspaceView.swift",
}
LIVE_REPAIR_BUILD = "2612.10.1"
LIVE_REPAIR_REQUIRED = {"App/LocalWindowedPreviewRecognizer.swift"}
LIVE_REPAIR_SOURCES = LIVE_REPAIR_REQUIRED | {
    "App/LiveTranscriptionController.swift", "App/BackgroundProcessingGovernor.swift",
    "App/ResourceProcessingPolicy.swift", "UI/ViewModels/LiveConversationModel.swift",
}
LIVE_REPAIR_PACKAGING = "clean_optimised_swiftpm_build"
CONVERSATION_OVERLAP_BUILD = "2612.10.2"
CONVERSATION_OVERLAP_SOURCES = OVERLAP_READERS | {
    "App/AppCoordinator.swift", "App/BackgroundProcessingGovernor.swift", "App/ConversationOverlapVerifier.swift",
    "App/ServiceContainer.swift", "App/TimelineMarkerService.swift", "App/TranscriptPreparation.swift",
    "App/VoiceMarkers/MarkerAudioMediaService.swift", "Database/Queries/ConversationAudioLineage.swift",
    "Processing/Audio/WhisperCppTranscriptionService.swift", "Shared/Models/ConversationOverlapEvidence.swift",
    "Shared/Protocols/BackgroundProcessingProtocol.swift", "Storage/Audio/ExactAudioDecoder.swift",
    "UI/ViewModels/LiveContextWorkspaceModel.swift", "UI/Views/Dashboard/ConversationReadingView.swift",
}
LIVE_RECOVERY_BUILD = "2612.14.1"
LIVE_RECOVERY_FOLLOW_UP_BUILD = "2612.14.2"
LIVE_RECOVERY_BUILDS = (LIVE_RECOVERY_BUILD, LIVE_RECOVERY_FOLLOW_UP_BUILD)
LIVE_RECOVERY_BASE = "44482c1652fea40926550401c62eb2a0479e7fac"
LIVE_RECOVERY_FIRST_RELEASE_SOURCE = "7cf3a4896c71878c40dd0a2b9ed4abc630e5e588"
LIVE_RECOVERY_SOURCES = {
    "App/AppCoordinator.swift", "App/BackgroundProcessingGovernor.swift", "App/BackgroundTranscriptionService.swift",
    "App/LiveAudioContextReader.swift", "App/LiveRecognitionPacketBridge.swift", "App/ServiceContainer.swift",
    "Capture/Audio/MicrophoneAudioCapture.swift", "Capture/Audio/MicrophoneCaptureHardware.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift", "Processing/Audio/AudioRefinementManager.swift",
    "Shared/Models/AudioPreparationStatus.swift", "Shared/Protocols/BackgroundProcessingProtocol.swift",
    "UI/ViewModels/LiveContextWorkspaceModel.swift", "UI/Views/Dashboard/ConversationReadingView.swift",
    "UI/Views/Dashboard/DashboardWindowController.swift", "UI/Views/Settings/AudioSessionSettingsView.swift",
    "UI/Views/Settings/SettingsView.swift",
}
LIVE_RECOVERY_SUPPORT = (
    "docs/", "App/Tests/", "Database/Tests/", "Processing/Tests/", "UI/Tests/", "scripts/release_validation/",
)
READER_SCROLL_BUILD = "2612.14.3"
READER_SCROLL_BASE = "979090c53d7c0308da8b55d53f42affd3f1698b3"
READER_SCROLL_SOURCES = {
    "App/LiveAudioContextReader.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "UI/ViewModels/ConversationReading.swift",
    "UI/ViewModels/LiveContextWorkspaceModel.swift",
    "UI/Views/Dashboard/ConversationReadingView.swift",
}
READER_SCROLL_FOLLOW_UP_BUILD = "2612.14.4"
READER_SCROLL_BUILDS = (READER_SCROLL_BUILD, READER_SCROLL_FOLLOW_UP_BUILD)
READER_SCROLL_FOLLOW_UP_BASE = "9d8a04e38cc43f84c364cafe50ac4515cd556be1"
READER_SCROLL_FOLLOW_UP_SOURCES = {
    "UI/ViewModels/ConversationReading.swift",
    "UI/Views/Dashboard/ConversationReadingView.swift",
    "UI/Views/Dashboard/LiveContextScrollInteractionObserver.swift",
    "UI/Views/Dashboard/LiveContextWorkspaceView.swift",
}

METADATA_BUILD = "2612.15.1"
METADATA_BASE = "c841328605c4948229abc82720b3beead7e4f7cc"
METADATA_PREDECESSOR_SOURCE = "e4e491732ce12ba12f00d2976aa259c25c282f59"
METADATA_SOURCES = {
    "Capture/ActivityMonitor.swift",
    "Capture/Metadata/AppInfoProvider.swift",
    "Capture/Metadata/CaptureAttribution.swift",
    "Capture/ScreenCapture/CGWindowListCapture.swift",
    "Shared/CapturedURLPolicy.swift",
}
METADATA_SUPPORT = {
    "CHANGELOG.md",
    "Capture/AGENTS.md",
    "Capture/Tests/ActivityContextPrivacyTests.swift",
    "Capture/Tests/ActivityMonitorAttributionTests.swift",
    "Capture/Tests/CaptureSamplingSourceTests.swift",
    "Capture/Tests/SystemWindowPolicyTests.swift",
    "scripts/release_validation/install_live_reader.py",
    "scripts/release_validation/test_install_live_reader.py",
    "scripts/release_validation/test_native_live_update.py",
    "scripts/release_validation/verify_signed_bundle.py",
}


STORAGE_BUILD = "2612.16.1"
STORAGE_BASE = "0ed74f0d48dc9fedb2170eb7446c1a4ac16e8143"
STORAGE_COMMIT = "c1014808888c6783e27cd01c7024c2932b98c7e5"
STORAGE_SOURCES = {"Capture/CaptureManager.swift", "Storage/IncrementalSegmentWriter.swift",
                   "Storage/SegmentWriterImpl.swift"}
STORAGE_SUPPORT = {"Storage/AGENTS.md", "docs/metadata-recovery-20261215.md",
                   "docs/native-storage-20261216.md", "scripts/audio_storage_audit/README.md",
                   "scripts/audio_storage_audit/mac_media_probe.swift"}
STORAGE_RELEASE_RECORD = "a7bfbffbcd6778aae032be620fa97318353ec44f"
STORAGE_SIGNING_RECEIPT_SHA256 = "33bc1864301006324048baea269bcc50fb1949d362eb66ebadd7c9f997bcf6ac"

AUDIO_REFINEMENT_BUILD = "2612.21.1"
# Set in the signing tools after freezing the source worktree.
AUDIO_REFINEMENT_COMMIT = "4f1a5f68fcd85fed404cdc4dda152f44ea23e039"
AUDIO_REFINEMENT_SOURCES = {
    "App/AppCoordinator.swift",
    "App/BackgroundProcessingGovernor.swift",
    "App/ServiceContainer.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
}
AUDIO_REFINEMENT_SUPPORT = {
    "App/Tests/BackgroundProcessingGovernorTests.swift",
    "CHANGELOG.md",
    "Processing/Tests/RecordingLevelTimingTests.swift",
    "scripts/release_validation/install_live_reader.py",
    "scripts/release_validation/test_install_live_reader.py",
    "scripts/release_validation/test_native_live_update.py",
    "scripts/release_validation/verify_signed_bundle.py",
}

AUDIO_REFINEMENT_SIGNING_RECEIPT_SHA256 = "14e13d6804b7aafe0651353a381f612c10fde18dc2273524bead700e129cb8f8"
TRANSCRIPT_QUALITY_BUILD = "2612.21.2"
TRANSCRIPT_QUALITY_BASE = "e827b6086b42261d9f5059e3faef6863bd7c54a3"
# Set in the signing tools after freezing the source worktree.
TRANSCRIPT_QUALITY_COMMIT = "40ecb0cecdd40d1070cb39728ffabef1a6501589"
TRANSCRIPT_QUALITY_SOURCES = {
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Processing/Audio/AudioBackfillManager.swift",
    "UI/Views/Dashboard/ConversationReadingView.swift",
    "Processing/Audio/AudioProcessingManager.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
    "Processing/Audio/TranscriptRevisionQuality.swift",
}
TRANSCRIPT_QUALITY_SUPPORT = {
    "App/Tests/LocalQualityReplayTests.swift",
    "App/Tests/WindowedExcerptAudioTests.swift",
    "App/Tests/WindowedRecordingExcerptTests.swift",
    "Processing/AGENTS.md",
    "Processing/Tests/AudioTranscriptionCompletenessPolicyTests.swift",
    "Processing/Tests/NativeFirstPassPersistenceTests.swift",
    "Processing/Tests/RecordingLevelTimingTests.swift",
    "UI/Tests/ConversationReadingTests.swift",
    "CHANGELOG.md",
    "scripts/release_validation/install_live_reader.py",
    "scripts/release_validation/test_install_live_reader.py",
    "scripts/release_validation/test_native_live_update.py",
    "scripts/release_validation/verify_signed_bundle.py",
}


def transcript_quality_update_sources(changes):
    native = set(changes) - TRANSCRIPT_QUALITY_SUPPORT
    require(native == TRANSCRIPT_QUALITY_SOURCES,
            "The transcript quality update must match the exact reviewed production files")
    return sorted(native)


def check_transcript_quality_predecessor(repo, commit, installed, binary_and_plist):
    require(re.fullmatch(r"[a-f0-9]{40}", commit) and commit == TRANSCRIPT_QUALITY_COMMIT,
            "Expected the frozen transcript quality update")
    prior_bytes = tracked_bytes(repo, TRANSCRIPT_QUALITY_BASE,
                                "docs/fixtures/release-validation/review-2612.21.1-signing.json")
    require(sha(prior_bytes) == AUDIO_REFINEMENT_SIGNING_RECEIPT_SHA256,
            "The 2612.21.1 signing receipt differs from its pin")
    receipt = json.loads(prior_bytes)
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == AUDIO_REFINEMENT_BUILD
            and receipt["sourceCommit"] == info["RetraceSourceCommit"]
            == info["RetraceBuildGitRevision"] == AUDIO_REFINEMENT_COMMIT
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The transcript quality update requires the exact signed 2612.21.1 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", TRANSCRIPT_QUALITY_BASE, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                TRANSCRIPT_QUALITY_BASE, commit, raw=True)
    native = transcript_quality_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    hashes = {path: digest(tracked(repo, commit, path)) for path in native}
    prior_sources = checked_sources(repo, AUDIO_REFINEMENT_COMMIT, native)
    require(all(hashes[path] != sha(tracked_bytes(repo, AUDIO_REFINEMENT_COMMIT, path)) for path in prior_sources),
            "All reviewed transcript quality sources must differ from the previous build")
    return {"compatiblePredecessorBuild": info["CFBundleVersion"],
            "transcriptQualityBaseSource": AUDIO_REFINEMENT_COMMIT,
            "changedProductionSources": native, "changedProductionSourceSHA256": hashes,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


TRANSCRIPT_QUALITY_SIGNING_RECEIPT_SHA256 = "7b2cbb732f4b47a6fb8ba62afb8d9a10dbc1ce83ffb5fddfe86f66b1b733038c"
TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD = "2612.22.1"
TRANSCRIPT_QUALITY_FOLLOW_UP_BASE = "c76b84a8e2fb97496032c7d0443325232a60e224"
TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT = "6893e33bd9c5dca3b3729c3acd5bf1ce5bcc705b"
TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES = {
    "UI/Views/Dashboard/LiveContextScrollInteractionObserver.swift",
    "Processing/Audio/AudioProcessingManager.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
    "Processing/Audio/TranscriptRevisionQuality.swift",
}
TRANSCRIPT_QUALITY_FOLLOW_UP_SUPPORT = {
    "UI/Tests/LiveTranscriptReadingViewTests.swift",
    "Processing/Tests/AudioProcessingFreshnessTests.swift",
    "CHANGELOG.md",
    "App/Tests/LocalQualityReplayTests.swift",
    "Database/Tests/AudioRepairPolicyTests.swift",
    "Processing/Tests/RecordingLevelTimingTests.swift",
    "Processing/Tests/AudioTranscriptionCompletenessPolicyTests.swift",
    "scripts/release_validation/install_live_reader.py",
    "scripts/release_validation/test_install_live_reader.py",
    "scripts/release_validation/test_native_live_update.py",
    "scripts/release_validation/verify_signed_bundle.py",
}


TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPT_SHA256 = "e4f5fc9c5d0edeff01f00f9305b7907e37cd4f8370dca4143dcdad203b2dab51"
AUDIO_REVIEW_SCHEDULING_BUILD = "2612.22.2"
AUDIO_REVIEW_SCHEDULING_BASE = "15fa63a62ff1a86962df492d8cbe2a039b7e174e"
# Set in the signing tools after freezing the source worktree.
AUDIO_REVIEW_SCHEDULING_COMMIT = "26e300811bdd4a52ff3ec9fb739792441df67239"
AUDIO_REVIEW_SCHEDULING_SOURCES = {
    "App/BackgroundProcessingGovernor.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
}
AUDIO_REVIEW_SCHEDULING_SUPPORT = {
    "AGENTS.md",
    "CHANGELOG.md",
    "App/Tests/BackgroundProcessingGovernorTests.swift",
    "App/Tests/LocalQualityReplayTests.swift",
    "Database/Tests/AutomaticAudioSelectionTests.swift",
    "Processing/Tests/AudioRefinementSchedulingPolicyTests.swift",
    "Processing/Tests/RecordingLevelTimingTests.swift",
    "scripts/release_validation/install_live_reader.py",
    "scripts/release_validation/test_install_live_reader.py",
    "scripts/release_validation/test_native_live_update.py",
    "scripts/release_validation/verify_signed_bundle.py",
}
SAVED_SPEECH_BUILD = "2612.23.1"
SAVED_SPEECH_BASE = "484a5658eb9b6334a2d36b40c32132c164823945"
SAVED_SPEECH_COMMIT = "40bede837a72b1d0c8f9cfc3fbe3f00c8f70c476"
SAVED_SPEECH_SIGNING_RECEIPT_SHA256 = "bf104b89e51e14740fa650b818bdc6298c81e611e6966881bc57f1ec510728ac"
SAVED_SPEECH_SOURCES = {
    "App/AppCoordinator.swift",
    "App/LiveAudioContextReader.swift",
    "App/ServiceContainer.swift",
    "Database/DatabaseManager.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioProcessingManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
}
SAVED_SPEECH_TESTS = {
    "App/Tests/LiveAudioContextReaderTests.swift",
    "Database/Tests/AudioRepairPolicyTests.swift",
    "Database/Tests/AutomaticAudioSelectionTests.swift",
    "Processing/Tests/AudioProcessingFreshnessTests.swift",
    "Processing/Tests/RecordingLevelTimingTests.swift",
}
SAVED_SPEECH_SUPPORT = {
    "AGENTS.md",
    "CHANGELOG.md",
    "docs/transcription-handoff-20261223.md",
    "App/Tests/LocalQualityReplayTests.swift",
    "Processing/Tests/AudioRefinementSchedulingPolicyTests.swift",
}
SAVED_SPEECH_FOLLOW_UP_BUILD = "2612.23.2"
SAVED_SPEECH_FOLLOW_UP_BASE = "d0d700f293543184855172009e45382bbb5c2124"
SAVED_SPEECH_FOLLOW_UP_COMMIT = "023c50201f54a8b54a29d2259e23088ff4e614d7"
SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPT_SHA256 = "fd58c325942a208edefd1d1afbc55108672f157b651fc0ea25bdccb5f4b3c84e"
SAVED_SPEECH_FOLLOW_UP_SOURCES = {
    "App/LiveAudioContextReader.swift",
    "App/ServiceContainer.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Processing/Audio/AudioProcessingManager.swift",
    "Processing/Audio/NativeStreamingSpeechService.swift",
}
SAVED_SPEECH_FOLLOW_UP_TESTS = {
    "App/Tests/LiveAudioContextReaderTests.swift",
    "Database/Tests/AutomaticAudioSelectionTests.swift",
    "Processing/Tests/AudioProcessingFreshnessTests.swift",
    "Processing/Tests/NativeStreamingSpeechServiceTests.swift",
}
SAVED_SPEECH_FOLLOW_UP_SUPPORT = {
    "AGENTS.md",
    "CHANGELOG.md",
    "docs/transcription-handoff-20261223.md",
}
SAVED_SPEECH_CONTENTION_BUILD = "2612.23.3"
SAVED_SPEECH_CONTENTION_BASE = "c6d62937c15a71a335bb891390e9474822383e11"
# Signing requires a frozen production source commit. Installation also requires the final artifact pins.
SAVED_SPEECH_CONTENTION_COMMIT = "383c71e00ace72045eef388dd356ace6b89811f4"
SAVED_SPEECH_CONTENTION_SIGNING_RECEIPT_SHA256 = "7231efbda02ed0f5cc33443556cba491682dca39b4a5f30b6a9cad7797857e3a"
SAVED_SPEECH_CONTENTION_SOURCES = {
    "App/LiveTranscriptionInput.swift",
    "App/RollingLiveSpeechRecognizer.swift",
    "App/LiveAudioContextReader.swift",
    "App/ServiceContainer.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioProcessingManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
    "Processing/FrameProcessingQueue.swift",
    "Storage/StorageManager.swift",
}
SAVED_SPEECH_CONTENTION_TESTS = {
    "Processing/Tests/RecordingLevelTimingTests.swift",
    "App/Tests/LiveTranscriptionControllerTests.swift",
    "App/Tests/LiveAudioContextReaderTests.swift",
    "Processing/Tests/AudioProcessingFreshnessTests.swift",
    "Storage/Tests/StorageManagerTests.swift",
}
SAVED_SPEECH_CONTENTION_SUPPORT = {
    "CHANGELOG.md",
    "docs/transcription-handoff-20261223.md",
}
QUIET_BACKGROUND_BUILD = "2612.28.3"
QUIET_BACKGROUND_BASE = "11bf5f54f1f862bfa94cb37ca278f08516302fd6"
QUIET_BACKGROUND_COMMIT = "5b5e89fca46ecc76d7abcd7a547870b64d87e050"
QUIET_BACKGROUND_SIGNING_RECEIPT_SHA256 = "f867550651dc485ef98b0a2494cec15c5060781ec7ac1d5ec2548a4315fc6bd5"
QUIET_BACKGROUND_SOURCES = {
    "App/AppCoordinator.swift",
    "App/BackgroundProcessingGovernor.swift",
    "App/LiveTranscriptionController.swift",
    "App/LiveTranscriptionInput.swift",
    "App/ServiceContainer.swift",
    "App/StorageUsageService.swift",
    "App/ThermalPressure.swift",
    "Capture/CaptureManager.swift",
    "Capture/ScreenCapture/CGWindowListCapture.swift",
    "Capture/ScreenCapture/ScreenPixelConverter.swift",
    "Processing/FrameProcessingQueue.swift",
    "Shared/EmergencyDiagnostics.swift",
    "Shared/Protocols/BackgroundProcessingProtocol.swift",
    "Shared/Protocols/StorageUsageReportingProtocol.swift",
    "Storage/FileManager/StorageUsageMonitor.swift",
    "Storage/StorageModuleError.swift",
    "Storage/VideoEncoder/HEVCEncoder.swift",
    "UI/Components/HotkeyManager.swift",
    "UI/Components/MenuBarManager.swift",
    "UI/Components/StorageUsageCard.swift",
    "UI/Views/Dashboard/DashboardView.swift",
    "UI/Views/Onboarding/OnboardingView.swift",
}
QUIET_BACKGROUND_NEW_SOURCES = {
    "App/ThermalPressure.swift",
    "Capture/ScreenCapture/ScreenPixelConverter.swift",
}
QUIET_BACKGROUND_TESTS = {
    "App/Tests/BackgroundProcessingGovernorTests.swift",
    "App/Tests/EmergencyDiagnosticsTests.swift",
    "App/Tests/LiveTranscriptionControllerTests.swift",
    "App/Tests/RefinementLoopPolicyTests.swift",
    "App/Tests/StartupRecoverySequencingTests.swift",
    "App/Tests/StorageUsageServiceTests.swift",
    "App/Tests/ThermalPressureTests.swift",
    "Capture/Tests/CaptureStreamLifecycleTests.swift",
    "Capture/Tests/ScreenPixelConverterTests.swift",
    "Processing/Tests/FrameProcessingSourceReadinessTests.swift",
    "Storage/Tests/HEVCEncoderTests.swift",
    "Storage/Tests/StorageUsageMonitorTests.swift",
    "UI/Tests/HotkeyHoldReleasePolicyTests.swift",
    "UI/Tests/HotkeyShortcutTests.swift",
}
QUIET_BACKGROUND_SUPPORT = {
    "AGENTS.md",
    "CHANGELOG.md",
    "Capture/AGENTS.md",
    "UI/AGENTS.md",
    "docs/fixtures/release-validation/review-2612.23.3-context-outcomes.json",
    "docs/fixtures/release-validation/review-2612.23.3-context-resume.json",
    "docs/fixtures/release-validation/review-2612.23.3-cpu.json",
    "docs/fixtures/release-validation/review-2612.23.3-installation.json",
    "docs/fixtures/release-validation/review-2612.23.3-outcomes.json",
    "docs/fixtures/release-validation/review-2612.23.3-resume.json",
    "docs/fixtures/release-validation/review-2612.23.3-settled.json",
    "docs/fixtures/release-validation/review-2612.23.3-tests.json",
    "docs/transcription-handoff-20261223.md",
}
SMALLER_SCREENSHOTS_BUILD = "2612.29.1"
SMALLER_SCREENSHOTS_BASE = "c45ee47f217990b006ab0e6dca3c6de7c9f33410"
SMALLER_SCREENSHOTS_COMMIT = "d91d676548d89e7114c6350e4a5f36c21c7f580a"
# Pinned once the signed artifacts are retained. Until then receipt validation fails.
SMALLER_SCREENSHOTS_SIGNING_RECEIPT_SHA256 = "30507bc834917e22541db47f044a290690b0ccfd3dd2cd18b4981a410b7646bc"
SMALLER_SCREENSHOTS_SOURCES = {
    "App/AppCoordinator.swift",
    "Capture/ScreenCapture/CGWindowListCapture.swift",
    "Capture/ScreenCapture/ScreenPixelConverter.swift",
    "Capture/ScreenCapture/StoredPictureSize.swift",
    "Shared/Protocols/StorageProtocol.swift",
    "Storage/IncrementalSegmentWriter.swift",
    "Storage/StorageManager.swift",
    "Storage/VideoEncoder/HEVCEncoder.swift",
    "Storage/WAL/WALFramePayload.swift",
    "Storage/WAL/WALManager.swift",
    "Storage/WAL/WALRecoveryReader.swift",
}
SMALLER_SCREENSHOTS_NEW_SOURCES = {
    "Capture/ScreenCapture/StoredPictureSize.swift",
    "Storage/WAL/WALFramePayload.swift",
}
SMALLER_SCREENSHOTS_TESTS = {
    "App/Tests/LiveVideoWriterFailureTests.swift",
    "App/Tests/StartupRecoverySequencingTests.swift",
    "Capture/Tests/ScreenPixelConverterTests.swift",
    "Capture/Tests/SemanticPixelDeduplicationTests.swift",
    "Capture/Tests/StoredPictureSizeTests.swift",
    "Storage/Tests/HEVCEncoderTests.swift",
    "Storage/Tests/WALManagerCompressedPayloadTests.swift",
}
SMALLER_SCREENSHOTS_SUPPORT = {
    "AGENTS.md",
    "CHANGELOG.md",
    "Capture/AGENTS.md",
    "Storage/AGENTS.md",
    "docs/smaller-screenshots-20261229.md",
}

VERIFIED_TRANSCRIPTION_BUILD = "2701.3.6"
# This published commit has the same tree as de03915, without claiming its history.
VERIFIED_TRANSCRIPTION_BASE = "af578fee14e3a474dae009d2111536a2bd07ce45"
VERIFIED_TRANSCRIPTION_BASE_TREE = "486d504c0f96329f764c84da958a92cb6885acde"
# Pin the exact production and test bytes independently of the command-line
# commit. The release helper itself is deliberately outside its own digest.
VERIFIED_TRANSCRIPTION_SWIFT_SHA256 = "8374a559953a36a3d5a7d2271f2260852424bb504f5f41518992ea6c39750d19"
VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY = "libwhisper.1.dylib"
_REVIEWED_WHISPER_DYLIB_SHA256 = "ad9745629c9063c89af1320b2cf45cbf73df739aabcaba775b75b2d6cf8fadc6"
# Each entry pins the change status, Git mode and bytes independently of Swift.
VERIFIED_TRANSCRIPTION_WHISPER_FILES = {
    "Vendors/whisper/README.md": ("M", b"100644", "7980df053109aeef960d5da1e49a14c909ab238ea77dc18654d864b4d3cd820c"),
    "Vendors/whisper/patches/v1.8.2-reuse-review-encoder.patch": (
        "A", b"100644", "484e400a4b3de50eb5ac9ca139cf31123f52ce8cb81c7f6a1d3568da7b382fee"),
    "Vendors/whisper/tests/automatic-review-parity.cpp": (
        "A", b"100644", "f55ca94251e5f803db9f3b4ebb77d3e14d8054e6be87b6a7ed827d6d67e2d036"),
    **{f"Vendors/whisper/lib/{name}": ("M", b"100755", _REVIEWED_WHISPER_DYLIB_SHA256)
       for name in ("libwhisper.1.8.2.dylib", VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY, "libwhisper.dylib")},
}
VERIFIED_TRANSCRIPTION_WHISPER_SHA256 = {
    path: digest for path, (_, _, digest) in VERIFIED_TRANSCRIPTION_WHISPER_FILES.items()
}
VERIFIED_TRANSCRIPTION_SOURCES = {
    "App/AudioSessionOwner.swift",
    "Database/Context/AudioSessionSettingsPersistence.swift",
    "Shared/Models/AudioSessionSettings.swift",
    "Database/AudioPrivacyCleanup.swift",
    "Storage/Audio/RegisteredAACEncoder.swift",
    "UI/ViewModels/SimpleTimelineViewModel.swift",
    "UI/Views/FullscreenTimeline/TimelineTapeView.swift",
    "UI/Views/Audio/TranscriptTimelineSelection.swift",
    "Shared/Models/VoiceRecognition.swift",
    "Processing/Audio/OlderCaptionReview.swift",
    "Processing/Audio/ReviewModelLoader.swift",
    "Shared/Models/RecordedCaption.swift",
    "UI/Views/Audio/TranscriptRecordingLoader.swift",
    "UI/Views/Audio/TranscriptWindowController.swift",
    "UI/Views/Dashboard/DashboardView.swift",
    "App/AppCoordinator.swift",
    "App/AudioPrivacyManagedStores.swift",
    "App/AudioPrivacyOutput.swift",
    "App/AudioSearch.swift",
    "App/BackgroundProcessingGovernor.swift",
    "App/BackgroundTranscriptionService.swift",
    "App/Companion/CompanionAdmissionGate.swift",
    "App/Companion/CompanionController.swift",
    "App/Companion/CompanionEvidenceReader.swift",
    "App/Companion/CompanionLocalExecutor.swift",
    "App/Companion/CompanionSettingsService.swift",
    "App/Companion/CompanionSpeakerCatalog.swift",
    "App/Companion/CompanionSpeakerCorrectionStore.swift",
    "App/Companion/CompanionSpool.swift",
    "App/Companion/CompanionTranscriptSelection.swift",
    "App/Companion/CompanionTranscriptSnapshot.swift",
    "App/Companion/CompanionWire.swift",
    "App/Companion/EarlierRecordingReview.swift",
    "App/ConversationOverlapVerifier.swift",
    "App/DataAdapter.swift",
    "App/LiveAudioContextReader.swift",
    "App/LiveTranscriptionController.swift",
    "App/LiveTranscriptionInput.swift",
    "App/LocalWindowedPreviewRecognizer.swift",
    "App/LocalWordingReview.swift",
    "App/ManualAudioWorkOwner.swift",
    "App/ManualTranscriptReviews.swift",
    "App/NativeFirstPassCoverage.swift",
    "App/PreparedAudioSearch.swift",
    "App/PreparedTranscriptProjection.swift",
    "App/RecognitionEchoFilter.swift",
    "App/RecoveryAudioPlayback.swift",
    "App/RecoveryReviewReconciliation.swift",
    "App/ResourceProcessingPolicy.swift",
    "App/ResourceUsageMonitor.swift",
    "App/RetraceCommands/RetraceSpeakerCommands.swift",
    "App/RollingLiveSpeechRecognizer.swift",
    "App/ServiceContainer.swift",
    "App/TimelineMarkerService.swift",
    "App/TranscriptPreparation.swift",
    "App/VoiceMarkers/AudioPrivacyMediaRetirement.swift",
    "App/VoiceMarkers/MarkerAudioMediaService.swift",
    "App/WindowedExcerptAudio.swift",
    "App/WindowedRecordingExcerpts.swift",
    "Capture/Audio/AudioCaptureSampleClock.swift",
    "Capture/Audio/MicrophoneAudioCapture.swift",
    "Database/AudioPrivacyInterval.swift",
    "Database/AudioPrivacyMediaDelivery.swift",
    "Database/Companion/CompanionDeliveryDatabase.swift",
    "Database/Context/CompanionCandidatePersistence.swift",
    "Database/Context/ContextDatabase.swift",
    "Database/DatabaseManager.swift",
    "Database/Queries/AudioTranscriptionQueries.swift",
    "Database/Queries/ConversationAudioLineage.swift",
    "Database/RecoveryAudioPlayback.swift",
    "Database/RecoveryReviewReconciliation.swift",
    "Database/RecoveryReviewSources.swift",
    "Database/StagedBlankPrivacyCuts.swift",
    "Processing/Audio/AudioBackfillManager.swift",
    "Processing/Audio/AudioBufferManager.swift",
    "Processing/Audio/AudioContextualRefinementManager.swift",
    "Processing/Audio/AudioEnhancer.swift",
    "Processing/Audio/AudioProcessingManager.swift",
    "Processing/Audio/AudioRefinementManager.swift",
    "Processing/Audio/AudioSpeechActivityPolicy.swift",
    "Processing/Audio/AudioTranscriptQualityPolicy.swift",
    "Processing/Audio/AudioTranscriptionRetryPipeline.swift",
    "Processing/Audio/CheckedContextWords.swift",
    "Processing/Audio/ExcerptReadingAgreement.swift",
    "Processing/Audio/RecordingEndingAgreement.swift",
    "Processing/Audio/LocalWordingProposals.swift",
    "Processing/Audio/NativeStreamingSpeechService.swift",
    "Processing/Audio/TranscriptRevisionQuality.swift",
    "Processing/Audio/WhisperCppTranscriptionService.swift",
    "Shared/Models/Audio.swift",
    "Shared/Models/AudioPreparationStatus.swift",
    "Shared/Models/AudioRecoveryPath.swift",
    "Shared/Models/CompanionContext.swift",
    "Shared/Models/ConversationAudioAnchor.swift",
    "Shared/Models/ConversationOverlapEvidence.swift",
    "Shared/Models/ExactOCRRepair.swift",
    "Shared/Models/NativeFirstPass.swift",
    "Shared/Models/RecoveryRecording.swift",
    "Shared/Models/ResourceUsage.swift",
    "Shared/Models/SpokenMarker.swift",
    "Shared/Models/WindowedRecordingExcerpt.swift",
    "Shared/Protocols/BackgroundProcessingProtocol.swift",
    "Shared/Protocols/TranscriptionProtocol.swift",
    "Storage/Audio/AudioFileDecoder.swift",
    "Storage/Audio/AudioSegmentWriter.swift",
    "Storage/Audio/ExactAudioDecoder.swift",
    "Storage/Audio/RecordingPCM.swift",
    "Storage/Audio/RecoveryRecordingStore.swift",
    "Storage/Audio/VerifiedBlankAudioStore.swift",
    "UI/ViewModels/AppCoordinatorWrapper.swift",
    "UI/ViewModels/CompanionWorkspaceModel.swift",
    "UI/ViewModels/ConversationReading.swift",
    "UI/ViewModels/ConversationRecordingOverlap.swift",
    "UI/ViewModels/LiveContextWorkspaceModel.swift",
    "UI/ViewModels/LiveConversationModel.swift",
    "UI/ViewModels/LiveTranscriptProjection.swift",
    "UI/Views/Audio/CompanionTurnWindowController.swift",
    "UI/Views/Audio/TranscriptAudioPlayback.swift",
    "UI/Views/Audio/TranscriptContentView.swift",
    "UI/Views/Audio/TranscriptPublicationGuard.swift",
    "UI/Views/Dashboard/CompanionSpeakerView.swift",
    "UI/Views/Dashboard/ConversationReadingView.swift",
    "UI/Views/Dashboard/LiveContextScrollInteractionObserver.swift",
    "UI/Views/Dashboard/LiveContextWorkspaceView.swift",
}
VERIFIED_TRANSCRIPTION_TESTS = {
    "App/Tests/AudioSessionOwnerTests.swift",
    "Database/Tests/AudioSessionSettingsPersistenceTests.swift",
    "Storage/Tests/RegisteredAACEncoderTests.swift",
    "UI/Tests/TranscriptPanelViewportTests.swift",
    "UI/Tests/TranscriptCommandLifecycleTests.swift",
    "App/Tests/ContinuousSpeechRecoveryTests.swift",
    "Processing/Tests/NativeStreamingSpeechServiceTests.swift",
    "Processing/Tests/MixedStockPhraseTests.swift",
    "Processing/Tests/OlderCaptionReviewTests.swift",
    "Processing/Tests/ReviewModelLoaderTests.swift",
    "Processing/Tests/SavedFollowingConfidenceTests.swift",
    "App/Tests/AuthoredSpellingBenchmark.swift",
    "App/Tests/AutomaticReviewBacklogTests.swift",
    "App/Tests/BackgroundProcessingGovernorTests.swift",
    "App/Tests/CompanionCorrectionTests.swift",
    "App/Tests/CompanionDeliveryRecoveryTests.swift",
    "App/Tests/CompanionOfflineSpeakerPagingTests.swift",
    "App/Tests/CompanionSettingsTests.swift",
    "App/Tests/CompanionSourceProofTests.swift",
    "App/Tests/CompanionTranscriptSelectionTests.swift",
    "App/Tests/CompanionTurnPlaybackTests.swift",
    "App/Tests/CompanionWorkerReadinessTests.swift",
    "App/Tests/ConfirmedAudioBoundaryTests.swift",
    "App/Tests/ConversationOverlapVerifierTests.swift",
    "App/Tests/InstalledManualRefinementTests.swift",
    "App/Tests/LiveAudioContextReaderTests.swift",
    "App/Tests/LiveConversationStreamingTests.swift",
    "App/Tests/LivePreviewDecoderSelectionTests.swift",
    "App/Tests/LiveTranscriptionControllerTests.swift",
    "App/Tests/LiveTranscriptionNativeTests.swift",
    "App/Tests/LiveVideoWriterFailureTests.swift",
    "App/Tests/LocalQualityReplayTests.swift",
    "App/Tests/LocalWindowedPreviewAdmissionTests.swift",
    "App/Tests/MarkerAudioMediaTests.swift",
    "App/Tests/NativeFirstPassCoverageTests.swift",
    "App/Tests/ProgressiveRecallSearchTests.swift",
    "App/Tests/QualityVoiceMarkerRecoveryTests.swift",
    "App/Tests/RecognitionEchoFilterTests.swift",
    "App/Tests/RecordedAudioFixture.swift",
    "App/Tests/RecoveryReviewReconciliationTests.swift",
    "App/Tests/RefinementLoopPolicyTests.swift",
    "App/Tests/ResourceProcessingPolicyTests.swift",
    "App/Tests/ResourceUsageMonitorTests.swift",
    "App/Tests/RollingLiveSpeechRecognizerTests.swift",
    "App/Tests/SavedDraftSearchLatencyTests.swift",
    "App/Tests/SustainedLivePreviewTests.swift",
    "App/Tests/WindowedExcerptAudioTests.swift",
    "App/Tests/WindowedRecordingExcerptTests.swift",
    "Capture/Tests/MicrophoneInputRoutingTests.swift",
    "Database/Tests/AudioRepairPolicyTests.swift",
    "Database/Tests/AutomaticAudioSelectionTests.swift",
    "Database/Tests/CompanionEligibilityTests.swift",
    "Database/Tests/LocalWordingApprovalTests.swift",
    "Database/Tests/PendingAudioCommitTests.swift",
    "Database/Tests/PreviousRecoveryRecordingTests.swift",
    "Database/Tests/RecoveryRecordingCommitTests.swift",
    "Database/Tests/RecoveryReviewReconciliationTests.swift",
    "Database/Tests/SpokenMarkerPersistenceTests.swift",
    "Processing/Tests/AnchoredLocalChoiceTests.swift",
    "Processing/Tests/AudioBufferSourceRangeTests.swift",
    "Processing/Tests/AudioEnhancementPolicyTests.swift",
    "Processing/Tests/AudioProcessingFreshnessTests.swift",
    "Processing/Tests/AudioProcessingGovernorTests.swift",
    "Processing/Tests/AudioRefinementSchedulingPolicyTests.swift",
    "Processing/Tests/AudioSpeechActivityPolicyTests.swift",
    "Processing/Tests/AudioTranscriptionCompletenessPolicyTests.swift",
    "Processing/Tests/CheckedContextWordsTests.swift",
    "Processing/Tests/LocalWordingSuggestionTests.swift",
    "Processing/Tests/NativeFirstPassPersistenceTests.swift",
    "Processing/Tests/PublicTranscriptReplayTests.swift",
    "Processing/Tests/RecordingLevelTimingTests.swift",
    "Processing/Tests/RecoveryRecordingRestartTests.swift",
    "Processing/Tests/RecordingEndingAgreementTests.swift",
    "Processing/Tests/RecoverySuccessorFirstPassTests.swift",
    "Processing/Tests/RetainedDraftReviewIntegrationTests.swift",
    "Processing/Tests/TranscriptRevisionQualityTests.swift",
    "Processing/Tests/WhisperModelResidencyTests.swift",
    "Storage/Tests/AudioEncoderRecoveryTests.swift",
    "Storage/Tests/AudioMediaReplacementTests.swift",
    "Storage/Tests/ExactAudioDecoderTests.swift",
    "Storage/Tests/RecordingPCMTests.swift",
    "Storage/Tests/RecoveryRecordingStoreTests.swift",
    "Storage/Tests/VerifiedBlankPublicationTests.swift",
    "UI/Tests/CompanionWorkspaceModelTests.swift",
    "UI/Tests/ConversationReadingTests.swift",
    "UI/Tests/DashboardSavedRecordingsTests.swift",
    "UI/Tests/LiveContextNativeViewTests.swift",
    "UI/Tests/LiveContextRecordingFixture.swift",
    "UI/Tests/LiveContextScrollInteractionTests.swift",
    "UI/Tests/LiveContextWorkspaceTests.swift",
    "UI/Tests/LiveConversationTests.swift",
    "UI/Tests/LiveDraftPresentationLatencyTests.swift",
    "UI/Tests/LiveTranscriptPresentationProgressTests.swift",
    "UI/Tests/LiveTranscriptProjectionTests.swift",
    "UI/Tests/LiveTranscriptReadingViewTests.swift",
    "UI/Tests/LocalWordingReviewTests.swift",
    "UI/Tests/ManualRefinementPresentationTests.swift",
    "UI/Tests/SearchQueryPreservationTests.swift",
    "UI/Tests/TranscriptAudioPlaybackTests.swift",
    "UI/Tests/TranscriptPublicationGuardTests.swift",
    "UI/Tests/TranscriptRecordingVisibilityTests.swift",
    "UI/Tests/WindowedExcerptPlaybackTests.swift",
}
VERIFIED_TRANSCRIPTION_NEW_FILES = {
    "Storage/Audio/RegisteredAACEncoder.swift",
    "Storage/Tests/RegisteredAACEncoderTests.swift",
    "UI/Views/Audio/TranscriptTimelineSelection.swift",
    "UI/Tests/TranscriptPanelViewportTests.swift",
    "App/Tests/ContinuousSpeechRecoveryTests.swift",
    "Processing/Audio/OlderCaptionReview.swift",
    "Processing/Audio/ReviewModelLoader.swift",
    "Processing/Tests/MixedStockPhraseTests.swift",
    "Processing/Tests/OlderCaptionReviewTests.swift",
    "Processing/Tests/ReviewModelLoaderTests.swift",
    "Processing/Tests/SavedFollowingConfidenceTests.swift",
    "Shared/Models/RecordedCaption.swift",
    "App/Companion/CompanionTranscriptSelection.swift",
    "App/Companion/EarlierRecordingReview.swift",
    "App/LocalWordingReview.swift",
    "App/ManualTranscriptReviews.swift",
    "App/RecoveryAudioPlayback.swift",
    "App/RecoveryReviewReconciliation.swift",
    "App/Tests/AutomaticReviewBacklogTests.swift",
    "App/Tests/CompanionTranscriptSelectionTests.swift",
    "App/Tests/RecordedAudioFixture.swift",
    "App/Tests/RecoveryReviewReconciliationTests.swift",
    "Database/RecoveryAudioPlayback.swift",
    "Database/RecoveryReviewReconciliation.swift",
    "Database/RecoveryReviewSources.swift",
    "Database/Tests/LocalWordingApprovalTests.swift",
    "Database/Tests/PreviousRecoveryRecordingTests.swift",
    "Database/Tests/RecoveryRecordingCommitTests.swift",
    "Database/Tests/RecoveryReviewReconciliationTests.swift",
    "Processing/Audio/CheckedContextWords.swift",
    "Processing/Audio/ExcerptReadingAgreement.swift",
    "Processing/Audio/RecordingEndingAgreement.swift",
    "Processing/Audio/LocalWordingProposals.swift",
    "Processing/Tests/AnchoredLocalChoiceTests.swift",
    "Processing/Tests/CheckedContextWordsTests.swift",
    "Processing/Tests/LocalWordingSuggestionTests.swift",
    "Processing/Tests/PublicTranscriptReplayTests.swift",
    "Processing/Tests/RecoveryRecordingRestartTests.swift",
    "Processing/Tests/RecordingEndingAgreementTests.swift",
    "Processing/Tests/RecoverySuccessorFirstPassTests.swift",
    "Processing/Tests/RetainedDraftReviewIntegrationTests.swift",
    "Processing/Tests/TranscriptRevisionQualityTests.swift",
    "Shared/Models/AudioRecoveryPath.swift",
    "Shared/Models/RecoveryRecording.swift",
    "Storage/Audio/RecordingPCM.swift",
    "Storage/Audio/RecoveryRecordingStore.swift",
    "Storage/Tests/AudioEncoderRecoveryTests.swift",
    "Storage/Tests/RecordingPCMTests.swift",
    "Storage/Tests/RecoveryRecordingStoreTests.swift",
    "UI/Tests/LiveContextRecordingFixture.swift",
    "UI/Tests/LiveDraftPresentationLatencyTests.swift",
    "UI/Tests/LocalWordingReviewTests.swift",
    "UI/Tests/ManualRefinementPresentationTests.swift",
}
VERIFIED_TRANSCRIPTION_SUPPORT = {
    "AGENTS.md",
    "CHANGELOG.md",
    "docs/transcription-handoff-20261229.md",
    "scripts/product_quality/README.md",
    "scripts/product_quality/advice.py",
    "scripts/product_quality/cycle.py",
    "scripts/product_quality/health.py",
    "scripts/product_quality/replay_report.py",
    "scripts/product_quality/test_advice.py",
    "scripts/product_quality/test_cycle.py",
    "scripts/product_quality/test_health.py",
    "scripts/product_quality/test_replay_report.py",
    "scripts/release_validation/install_live_reader.py",
    "scripts/release_validation/stage_transcription.py",
    "scripts/release_validation/test_stage_transcription.py",
    "scripts/release_validation/test_install_live_reader.py",
    "scripts/release_validation/test_native_live_update.py",
    "scripts/release_validation/verify_signed_bundle.py",
    "scripts/speech_accuracy/README.md",
    "scripts/speech_accuracy/public_passes.py",
    "scripts/speech_accuracy/test_public_passes.py",
    "scripts/test_validate_noninteractive.py",
    "scripts/validate_noninteractive.py",
}


def transcript_quality_follow_up_sources(changes):
    native = set(changes) - TRANSCRIPT_QUALITY_FOLLOW_UP_SUPPORT
    require(native == TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES,
            "The transcript quality follow-up must match the exact reviewed production files")
    return sorted(native)


def audio_review_scheduling_sources(changes):
    native = set(changes) - AUDIO_REVIEW_SCHEDULING_SUPPORT
    require(native == AUDIO_REVIEW_SCHEDULING_SOURCES,
            "The audio review scheduling update must match the exact reviewed production files")
    return sorted(native)


def saved_speech_sources(changes):
    paths = set(changes)
    required = SAVED_SPEECH_SOURCES | SAVED_SPEECH_TESTS
    require(required <= paths <= required | SAVED_SPEECH_SUPPORT,
            "The saved speech update must match the exact reviewed production and test files")
    return sorted(SAVED_SPEECH_SOURCES)


def saved_speech_follow_up_sources(changes):
    paths = set(changes)
    required = SAVED_SPEECH_FOLLOW_UP_SOURCES | SAVED_SPEECH_FOLLOW_UP_TESTS
    require(required <= paths <= required | SAVED_SPEECH_FOLLOW_UP_SUPPORT,
            "The saved speech follow-up must match the exact reviewed production and test files")
    return sorted(SAVED_SPEECH_FOLLOW_UP_SOURCES)


def saved_speech_contention_sources(changes):
    paths = set(changes)
    required = SAVED_SPEECH_CONTENTION_SOURCES | SAVED_SPEECH_CONTENTION_TESTS
    require(required <= paths <= required | SAVED_SPEECH_CONTENTION_SUPPORT,
            "The saved speech contention repair must match the exact reviewed production and test files")
    return sorted(SAVED_SPEECH_CONTENTION_SOURCES)


def quiet_background_sources(changes):
    paths = set(changes)
    required = QUIET_BACKGROUND_SOURCES | QUIET_BACKGROUND_TESTS
    require(required <= paths <= required | QUIET_BACKGROUND_SUPPORT,
            "The quiet background update must match the exact reviewed production and test files")
    return sorted(QUIET_BACKGROUND_SOURCES)


def smaller_screenshots_sources(changes):
    paths = set(changes)
    required = SMALLER_SCREENSHOTS_SOURCES | SMALLER_SCREENSHOTS_TESTS
    require(required <= paths <= required | SMALLER_SCREENSHOTS_SUPPORT,
            "The smaller screenshots update must match the exact reviewed production and test files")
    return sorted(SMALLER_SCREENSHOTS_SOURCES)


def check_transcript_quality_follow_up_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT, baseline=TRANSCRIPT_QUALITY_FOLLOW_UP_BASE,
        predecessor_build=TRANSCRIPT_QUALITY_BUILD, predecessor_commit=TRANSCRIPT_QUALITY_COMMIT,
        receipt_name="quality-2612.21.2-signing.json", receipt_sha=TRANSCRIPT_QUALITY_SIGNING_RECEIPT_SHA256,
        check_sources=transcript_quality_follow_up_sources, base_field="transcriptQualityFollowUpBaseSource",
        update="transcript quality follow-up",
    )


def check_audio_review_scheduling_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=AUDIO_REVIEW_SCHEDULING_COMMIT, baseline=AUDIO_REVIEW_SCHEDULING_BASE,
        predecessor_build=TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, predecessor_commit=TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT,
        receipt_name="review-2612.22.1-signing.json", receipt_sha=TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPT_SHA256,
        check_sources=audio_review_scheduling_sources, base_field="audioReviewSchedulingBaseSource",
        update="audio review scheduling update",
    )


def check_saved_speech_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=SAVED_SPEECH_COMMIT, baseline=SAVED_SPEECH_BASE,
        predecessor_build=AUDIO_REVIEW_SCHEDULING_BUILD, predecessor_commit=AUDIO_REVIEW_SCHEDULING_COMMIT,
        receipt_name="review-2612.22.2-signing.json",
        receipt_sha="8330e2f32d5b4abad43c619eb15542fde0b15ff9e94fd9f2f6ed719ae8037470",
        check_sources=saved_speech_sources, base_field="savedSpeechBaseSource",
        update="saved speech update",
    )


def check_saved_speech_follow_up_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=SAVED_SPEECH_FOLLOW_UP_COMMIT, baseline=SAVED_SPEECH_FOLLOW_UP_BASE,
        predecessor_build=SAVED_SPEECH_BUILD, predecessor_commit=SAVED_SPEECH_COMMIT,
        receipt_name="review-2612.23.1-signing.json", receipt_sha=SAVED_SPEECH_SIGNING_RECEIPT_SHA256,
        check_sources=saved_speech_follow_up_sources, base_field="savedSpeechFollowUpBaseSource",
        update="saved speech follow-up",
    )


def check_saved_speech_contention_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=SAVED_SPEECH_CONTENTION_COMMIT, baseline=SAVED_SPEECH_CONTENTION_BASE,
        predecessor_build=SAVED_SPEECH_FOLLOW_UP_BUILD, predecessor_commit=SAVED_SPEECH_FOLLOW_UP_COMMIT,
        receipt_name="review-2612.23.2-signing.json", receipt_sha=SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPT_SHA256,
        check_sources=saved_speech_contention_sources, base_field="savedSpeechContentionBaseSource",
        update="saved speech contention repair",
    )


def check_quiet_background_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=QUIET_BACKGROUND_COMMIT, baseline=QUIET_BACKGROUND_BASE,
        predecessor_build=SAVED_SPEECH_CONTENTION_BUILD, predecessor_commit=SAVED_SPEECH_CONTENTION_COMMIT,
        receipt_name="review-2612.23.3-signing.json", receipt_sha=SAVED_SPEECH_CONTENTION_SIGNING_RECEIPT_SHA256,
        check_sources=quiet_background_sources, base_field="quietBackgroundBaseSource",
        update="quiet background update", new_sources=QUIET_BACKGROUND_NEW_SOURCES,
    )


def verified_transcription_sources(changes):
    swift = VERIFIED_TRANSCRIPTION_SOURCES | VERIFIED_TRANSCRIPTION_TESTS
    required = swift | VERIFIED_TRANSCRIPTION_WHISPER_FILES.keys()
    names = set(changes)
    require(required <= names <= required | VERIFIED_TRANSCRIPTION_SUPPORT,
            "The transcription update must match the exact reviewed production, test and support scope")
    require(all(changes[path] == ("A" if path in VERIFIED_TRANSCRIPTION_NEW_FILES else "M") for path in swift)
            and all(changes[path] == status for path, (status, _, _) in VERIFIED_TRANSCRIPTION_WHISPER_FILES.items())
            and all(changes[path] in {"A", "M"} for path in names - required),
            "The transcription update must preserve the reviewed file additions and modifications")
    return sorted(VERIFIED_TRANSCRIPTION_SOURCES)


def verified_transcription_source(repo, commit):
    require(re.fullmatch(r"[a-f0-9]{40}", commit), "Expected the frozen transcription commit")
    require(run("/usr/bin/git", "-C", repo, "rev-parse", VERIFIED_TRANSCRIPTION_BASE + "^{tree}")
            == VERIFIED_TRANSCRIPTION_BASE_TREE, "The transcription baseline differs from the reviewed tree")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", VERIFIED_TRANSCRIPTION_BASE, commit)
    raw = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-status", "-z",
              VERIFIED_TRANSCRIPTION_BASE, commit, raw=True)
    fields = [os.fsdecode(field) for field in raw.split(b"\0")[:-1]]
    changes = dict(zip(fields[1::2], fields[::2], strict=True))
    native = verified_transcription_sources(changes)
    raw_tree = run("/usr/bin/git", "-C", repo, "ls-tree", "-r", "-z", commit, "--",
                   *sorted(changes), raw=True)
    entries = [entry.split(b"\t", 1) for entry in raw_tree.split(b"\0") if entry]
    modes = {os.fsdecode(path): metadata.split()[0] for metadata, path in entries if metadata.split()[1] == b"blob"}
    require(modes.keys() == changes.keys() and all(
        modes[path] == mode for path, (_, mode, _) in VERIFIED_TRANSCRIPTION_WHISPER_FILES.items())
        and all(mode == b"100644" or (path in VERIFIED_TRANSCRIPTION_SUPPORT and mode == b"100755")
                for path, mode in modes.items() if path not in VERIFIED_TRANSCRIPTION_WHISPER_FILES),
        "Reviewed transcription files must be regular tracked files with their reviewed modes")
    hashes = {path: digest(tracked(repo, commit, path)) for path in sorted(
        VERIFIED_TRANSCRIPTION_SOURCES | VERIFIED_TRANSCRIPTION_TESTS)}
    require(manifest_hash(hashes) == VERIFIED_TRANSCRIPTION_SWIFT_SHA256,
            "The transcription update differs from the reviewed Swift source or tests")
    vendor_hashes = {path: digest(tracked(repo, commit, path)) for path in VERIFIED_TRANSCRIPTION_WHISPER_FILES}
    require(vendor_hashes == VERIFIED_TRANSCRIPTION_WHISPER_SHA256,
            "The transcription update differs from the reviewed Whisper vendor bytes")
    return {
        "verifiedTranscriptionBaseSource": VERIFIED_TRANSCRIPTION_BASE,
        "verifiedTranscriptionBaseTree": VERIFIED_TRANSCRIPTION_BASE_TREE,
        "changedProductionSources": native,
        "changedProductionSourceSHA256": {path: hashes[path] for path in native},
        "changedWhisperVendorSHA256": vendor_hashes,
    }


def check_verified_transcription_predecessor(repo, commit, installed, binary_and_plist):
    prior_bytes = tracked_bytes(repo, VERIFIED_TRANSCRIPTION_BASE,
                                "docs/fixtures/release-validation/review-2612.29.1-signing.json")
    require(sha(prior_bytes) == SMALLER_SCREENSHOTS_SIGNING_RECEIPT_SHA256,
            "The 2612.29.1 signing receipt differs from its pin")
    receipt = json.loads(prior_bytes)
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == SMALLER_SCREENSHOTS_BUILD
            and receipt["sourceCommit"] == info["RetraceSourceCommit"]
            == info["RetraceBuildGitRevision"] == SMALLER_SCREENSHOTS_COMMIT
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The transcription update requires the exact signed 2612.29.1 app")
    return {**verified_transcription_source(repo, commit),
            "compatiblePredecessorBuild": SMALLER_SCREENSHOTS_BUILD,
            "signedPredecessorSourceCommit": SMALLER_SCREENSHOTS_COMMIT,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def check_smaller_screenshots_predecessor(repo, commit, installed, binary_and_plist):
    return check_pinned_review_predecessor(
        repo, commit, installed, binary_and_plist,
        expected_commit=SMALLER_SCREENSHOTS_COMMIT, baseline=SMALLER_SCREENSHOTS_BASE,
        predecessor_build=QUIET_BACKGROUND_BUILD, predecessor_commit=QUIET_BACKGROUND_COMMIT,
        receipt_name="review-2612.28.3-signing.json", receipt_sha=QUIET_BACKGROUND_SIGNING_RECEIPT_SHA256,
        check_sources=smaller_screenshots_sources, base_field="smallerScreenshotsBaseSource",
        update="smaller screenshots update", new_sources=SMALLER_SCREENSHOTS_NEW_SOURCES,
    )


def check_pinned_review_predecessor(repo, commit, installed, binary_and_plist, *, expected_commit, baseline,
                                    predecessor_build, predecessor_commit, receipt_name, receipt_sha, check_sources,
                                    base_field, update, new_sources=frozenset()):
    require(re.fullmatch(r"[a-f0-9]{40}", commit) and commit == expected_commit, f"Expected the frozen {update}")
    prior_bytes = tracked_bytes(repo, baseline, f"docs/fixtures/release-validation/{receipt_name}")
    require(sha(prior_bytes) == receipt_sha, f"The {predecessor_build} signing receipt differs from its pin")
    receipt = json.loads(prior_bytes)
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == predecessor_build
            and receipt["sourceCommit"] == info["RetraceSourceCommit"]
            == info["RetraceBuildGitRevision"] == predecessor_commit
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            f"The {update} requires the exact signed {predecessor_build} app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", baseline, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", baseline, commit, raw=True)
    native = check_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    hashes = {path: digest(tracked(repo, commit, path)) for path in native}
    if new_sources:
        require(set(native) - set(checked_sources(repo, predecessor_commit, native)) == new_sources,
                "Files new in this build must be exactly the reviewed ones")
    require(all(hashes[path] != sha(tracked_bytes(repo, predecessor_commit, path)) for path in native
                if path not in new_sources),
            "All reviewed production sources must differ from the previous build")
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], base_field: predecessor_commit,
            "changedProductionSources": native, "changedProductionSourceSHA256": hashes,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def audio_refinement_update_sources(changes):
    native = set(changes) - AUDIO_REFINEMENT_SUPPORT
    require(native == AUDIO_REFINEMENT_SOURCES,
            "The audio refinement update must match the exact reviewed production files")
    return sorted(native)


def check_audio_refinement_predecessor(repo, commit, installed, binary_and_plist):
    require(re.fullmatch(r"[a-f0-9]{40}", commit) and commit == AUDIO_REFINEMENT_COMMIT,
            "Expected the frozen audio refinement update")
    prior_bytes = tracked_bytes(repo, STORAGE_RELEASE_RECORD,
                                "docs/fixtures/release-validation/storage-2612.16.1-signing.json")
    require(sha(prior_bytes) == STORAGE_SIGNING_RECEIPT_SHA256, "The 2612.16.1 signing receipt differs from its pin")
    receipt = json.loads(prior_bytes)
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == STORAGE_BUILD
            and receipt["sourceCommit"] == info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == STORAGE_COMMIT
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The audio refinement update requires the exact signed 2612.16.1 app")
    # Compare with the immutable release record to protect the predecessor's existing receipts and support files.
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", STORAGE_RELEASE_RECORD, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                STORAGE_RELEASE_RECORD, commit, raw=True)
    native = audio_refinement_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    hashes = {path: digest(tracked(repo, commit, path)) for path in native}
    require(all(hashes[path] != sha(tracked_bytes(repo, STORAGE_COMMIT, path)) for path in native),
            "All reviewed audio refinement sources must differ from the previous build")
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "audioRefinementBaseSource": STORAGE_COMMIT,
            "changedProductionSources": native, "changedProductionSourceSHA256": hashes,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def storage_update_sources(changes):
    native = set(changes) - STORAGE_SUPPORT
    require(native == STORAGE_SOURCES, "The storage update must match the reviewed capture and video writers")
    return sorted(native)


def check_storage_predecessor(repo, commit, installed, binary_and_plist):
    require(commit == STORAGE_COMMIT, "Expected the frozen storage update")
    receipt = json.loads(tracked_bytes(repo, STORAGE_BASE,
                                       "docs/fixtures/release-validation/metadata-2612.15.1-signing.json"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == METADATA_BUILD
            and receipt["sourceCommit"] == info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"]
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The storage update requires the exact signed 2612.15.1 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", STORAGE_BASE, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                STORAGE_BASE, commit, raw=True)
    native = storage_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    hashes = {path: digest(tracked(repo, commit, path)) for path in native}
    require(all(hashes[path] != sha(tracked_bytes(repo, STORAGE_BASE, path)) for path in native),
            "All reviewed storage sources must differ from the previous build")
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "storageBaseSource": STORAGE_BASE,
            "changedProductionSources": native, "changedProductionSourceSHA256": hashes,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def metadata_update_sources(changes):
    native = set(changes) - METADATA_SUPPORT
    require(native == METADATA_SOURCES,
            "The capture metadata repair must change exactly the reviewed production files")
    return sorted(native)


def check_metadata_predecessor(repo, commit, installed, binary_and_plist):
    receipt = json.loads(tracked_bytes(repo, METADATA_BASE,
                                       "docs/fixtures/release-validation/conversation-freeze-2612.14.4-signing.json"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == READER_SCROLL_FOLLOW_UP_BUILD
            and receipt["sourceCommit"] == info["RetraceSourceCommit"]
            == info["RetraceBuildGitRevision"] == METADATA_PREDECESSOR_SOURCE
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The capture metadata repair requires the exact signed 2612.14.4 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", METADATA_BASE, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                METADATA_BASE, commit, raw=True)
    native = metadata_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    hashes = {path: digest(tracked(repo, commit, path)) for path in native}
    require(all(hashes[path] != sha(tracked_bytes(repo, METADATA_BASE, path)) for path in native),
            "The capture metadata repair must change the contents of every reviewed production file")
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "metadataBaseSource": METADATA_BASE,
            "changedProductionSources": native, "changedProductionSourceSHA256": hashes,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def conversation_overlap_update_sources(changes):
    supporting = ("docs/", "Database/Tests/", "UI/Tests/", "App/Tests/",
                  "scripts/release_validation/", "scripts/live_preview_benchmark/")
    native = sorted(path for path in set(changes) - {"README.md", "CHANGELOG.md", "AGENTS.md"}
                    if not path.startswith(supporting))
    require(set(native) == CONVERSATION_OVERLAP_SOURCES,
            "The Conversation overlap repair changes a file outside the verified reader scope")
    return native


def check_conversation_overlap_predecessor(repo, commit, installed, binary_and_plist):
    receipt = json.loads(tracked_bytes(repo, "3f46961027037ad03ca17ad44fce105a02efebc2",
                                       "docs/fixtures/release-validation/live-repair-2612.10.1-signing.json"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    source = receipt["sourceCommit"]
    require(info["CFBundleVersion"] == LIVE_REPAIR_BUILD
            and info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == source
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The Conversation overlap repair requires the exact signed 2612.10.1 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", source, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", source, commit, raw=True)
    native = conversation_overlap_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "changedProductionSources": native,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def live_recovery_update_sources(changes):
    supporting_files = {"README.md", "CHANGELOG.md", "AGENTS.md", "Capture/Tests/MicrophoneInputRoutingTests.swift"}
    native = set(changes) - supporting_files
    native = sorted(path for path in native if not path.startswith(LIVE_RECOVERY_SUPPORT))
    require(set(native) == LIVE_RECOVERY_SOURCES,
            "The Live recovery changes a file outside the exact reviewed app scope")
    return native


def live_recovery_source_hashes(repo, commit, predecessor):
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", LIVE_RECOVERY_BASE, commit)
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", predecessor, LIVE_RECOVERY_BASE)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", predecessor, commit, raw=True)
    native = live_recovery_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    return {path: digest(tracked(repo, commit, path)) for path in native}


def check_live_recovery_predecessor(repo, commit, installed, binary_and_plist):
    receipt = json.loads(tracked_bytes(repo, LIVE_RECOVERY_BASE,
                                       "docs/fixtures/release-validation/conversation-overlap-2612.10.2-signing.json"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    source = receipt["sourceCommit"]
    require(info["CFBundleVersion"] == CONVERSATION_OVERLAP_BUILD
            and info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == source
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The Live recovery requires the exact signed 2612.10.2 app")
    source_hashes = live_recovery_source_hashes(repo, commit, source)
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "changedProductionSources": sorted(source_hashes),
            "changedProductionSourceSHA256": source_hashes,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def check_live_recovery_follow_up_predecessor(repo, commit, installed, binary_and_plist):
    validated = check_live_recovery_predecessor(repo, commit, installed, binary_and_plist)
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", LIVE_RECOVERY_FIRST_RELEASE_SOURCE, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                LIVE_RECOVERY_FIRST_RELEASE_SOURCE, commit, "--", *validated["changedProductionSources"], raw=True)
    require(paths, "The follow-up build must change production source from 2612.14.1")
    validated["followUpBaseSource"] = LIVE_RECOVERY_FIRST_RELEASE_SOURCE
    validated["followUpChangedProductionSources"] = sorted(os.fsdecode(path) for path in paths.split(b"\0") if path)
    return validated


def reader_scroll_update_sources(changes, sources=READER_SCROLL_SOURCES):
    supporting = ("docs/", "App/Tests/", "Database/Tests/", "UI/Tests/", "scripts/release_validation/")
    native = sorted(path for path in set(changes) - {"README.md", "CHANGELOG.md", "AGENTS.md"}
                    if not path.startswith(supporting))
    require(set(native) == sources,
            "The Conversation scrolling repair changes files outside the exact reviewed reader scope")
    return native


def check_reader_scroll_predecessor(repo, commit, installed, binary_and_plist):
    return check_reader_scroll_release(repo, commit, installed, binary_and_plist,
                                       READER_SCROLL_BASE, LIVE_RECOVERY_FOLLOW_UP_BUILD,
                                       "live-audio-2612.14.2-signing.json",
                                       READER_SCROLL_SOURCES)


def check_reader_scroll_follow_up_predecessor(repo, commit, installed, binary_and_plist):
    return check_reader_scroll_release(repo, commit, installed, binary_and_plist,
                                       READER_SCROLL_FOLLOW_UP_BASE, READER_SCROLL_BUILD,
                                       "conversation-scroll-2612.14.3-signing.json",
                                       READER_SCROLL_FOLLOW_UP_SOURCES)


def check_reader_scroll_release(repo, commit, installed, binary_and_plist, base, prior_build, receipt_name, sources):
    receipt = json.loads(tracked_bytes(repo, base, f"docs/fixtures/release-validation/{receipt_name}"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    source = receipt["sourceCommit"]
    require(receipt["localBuildVersion"] == info["CFBundleVersion"] == prior_build
            and info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == source
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            f"The Conversation scrolling repair requires the exact signed {prior_build} app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", base, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", source, commit, raw=True)
    native = reader_scroll_update_sources((os.fsdecode(path) for path in paths.split(b"\0") if path), sources)
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "changedProductionSources": native,
            "changedProductionSourceSHA256": {path: digest(tracked(repo, commit, path)) for path in native},
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def check_live_recovery_build(build, source_hashes, package_lock):
    require(build.get("exit") == 0 and build.get("firstPartyArtifactsReused") is False
            and build.get("automaticDependencyResolutionEnabled") is False
            and build.get("packageLockSHA256") == package_lock
            and build.get("changedProductionSourceSHA256") == source_hashes,
            "The Live recovery requires a clean first-party build, exact source hashes and the frozen package lock")


def live_repair_update_sources(changes):
    supporting = ("docs/", "App/Tests/", "UI/Tests/", "Database/Tests/", "Processing/Tests/",
                  "scripts/release_validation/", "scripts/live_preview_benchmark/")
    native = sorted(set(changes) - {"README.md", "CHANGELOG.md", "AGENTS.md"})
    native = [path for path in native if not path.startswith(supporting)]
    require(LIVE_REPAIR_REQUIRED <= set(native) <= LIVE_REPAIR_SOURCES,
            "The Live repair changes a file outside the verified recording preview scope")
    return native


def check_live_repair_predecessor(repo, commit, installed, binary_and_plist):
    receipt = json.loads(tracked_bytes(repo, "ed065f89133020f3de400b02ca94cdfc7944f437",
                                       "docs/fixtures/release-validation/speech-coverage-2612.9.1-signing.json"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    source = receipt["sourceCommit"]
    require(info["CFBundleVersion"] == "2612.9.1" and info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == source
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The Live repair requires the exact signed 2612.9.1 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", source, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", source, commit, raw=True)
    native = live_repair_update_sources(os.fsdecode(path) for path in paths.split(b"\0") if path)
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "changedProductionSources": native,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def check_live_repair_build(build, commit, binary, log, sources):
    require(build.get("sourceCommit") == commit and build.get("cleanNativeBuild") is True
            and build.get("rawReleaseBinarySHA256") == binary and build.get("releaseBuildLogSHA256") == log
            and build.get("changedProductionSources") == sources and build.get("sourceStillFrozen") is True,
            "The Live repair requires the verified clean build of the selected source and exact product")


def clean_transcription_scratch(repo, mode):
    return repo / ".build-validation" / mode


def clean_transcription_command(repo, mode):
    command = ["/usr/bin/nice", "-n", "15", "/usr/bin/swift"]
    command += ["test"] if mode == "debug" else [
        "build", "-c", "release", "--product", "Retrace", "--verbose",
        "-Xswiftc", "-num-threads", "-Xswiftc", "2",
    ]
    return command + ["--jobs", "2", "--arch", "arm64", "--disable-automatic-resolution",
                      "--scratch-path", str(clean_transcription_scratch(repo, mode))]


def clean_transcription_snapshot(repo, commit, changed):
    require(run("/usr/bin/git", "-C", repo, "rev-parse", "HEAD") == commit,
            "The transcription worktree is no longer at the frozen commit")
    status = run("/usr/bin/git", "-C", repo, "-c", "core.fsmonitor=false", "status", "--porcelain=v1",
                 "--untracked-files=normal", "--ignored=matching", "-z", raw=True)
    require(status in {b"", b"!! .build-validation/\0"}
            and not (repo / ".build-validation").is_symlink(),
            "The transcription worktree has local changes or unexpected ignored inputs")
    flags = run("/usr/bin/git", "-C", repo, "ls-files", "-v", "-z", raw=True)
    require(all(item.startswith(b"H ") for item in flags.split(b"\0") if item),
            "The transcription worktree contains hidden or skipped tracked inputs")
    return {"sourceCommit": commit,
            "sourceTree": run("/usr/bin/git", "-C", repo, "rev-parse", commit + "^{tree}"),
            "sourceStillFrozen": True,
            "packageLockSHA256": digest(tracked(repo, commit, "Package.resolved")),
            "changedProductionSources": changed["changedProductionSources"],
            "changedProductionSourceSHA256": changed["changedProductionSourceSHA256"],
            "changedWhisperVendorSHA256": changed["changedWhisperVendorSHA256"]}


def clean_transcription_host():
    require(platform.system() == "Darwin" and platform.machine() == "arm64",
            "Transcription evidence requires a native arm64 macOS process")
    inventory = run("/usr/sbin/ioreg", "-rd1", "-c", "IOPlatformExpertDevice")
    matches = re.findall(r'"IOPlatformUUID"\s*=\s*"([0-9a-fA-F-]{36})"', inventory)
    require(len(matches) == 1, "Cannot verify the native transcription build host")
    return sha(matches[0].lower().encode())


def clean_transcription_dependencies(repo, scratch):
    checkout_root = scratch / "checkouts"
    pins = json.loads((repo / "Package.resolved").read_bytes())["pins"]
    expected = {pin["identity"]: pin["state"]["revision"] for pin in pins}
    require(checkout_root.resolve(strict=True) == checkout_root,
            "Expected dependency checkouts in the isolated SwiftPM scratch directory")
    resolved = {}
    for checkout in checkout_root.iterdir():
        name = checkout.name.lower()
        require(name in expected and name not in resolved and checkout.is_dir() and not checkout.is_symlink(),
                "Unexpected SwiftPM dependency checkout")
        require(not run("/usr/bin/git", "-C", checkout, "status", "--porcelain", "--untracked-files=all",
                        "--ignored=matching"), "SwiftPM dependency checkout contains local changes")
        resolved[name] = run("/usr/bin/git", "-C", checkout, "rev-parse", "HEAD")
    require(resolved == expected, "SwiftPM dependency checkouts differ from the frozen package lock")
    return resolved


def transcription_full_suite(logs):
    results = re.findall(
        rb"^Test Suite 'All tests' passed [^\r\n]+\r?\n[ \t]*Executed (\d+) tests?, with "
        rb"(?:(\d+) tests? skipped and )?(\d+) failures? \((\d+) unexpected\) in [^\r\n]+ seconds[ \t]*\r?$",
        logs, re.M,
    )
    require(len(results) == 1 and not re.search(rb"^Test (?:Suite|Case) .* failed(?: |\.)", logs, re.M)
            and not re.search(rb"^Test Suite 'Selected tests'", logs, re.M),
            "Expected a complete, passing unfiltered XCTest suite in the SwiftPM transcript")
    tests, skipped, failed, unexpected = (int(count or b"0") for count in results[0])
    require(tests >= 2202 and tests - skipped >= 2160 and failed == unexpected == 0,
            "The full SwiftPM test suite must run with zero failures and cover at least the predecessor suite")
    return {"tests": tests, "passed": tests - skipped, "skipped": skipped, "failedTests": failed}


def transcription_release_log(logs):
    module_commands = [line.split() for line in logs.splitlines() if b"-module-name Retrace " in line]
    require(re.search(rb"Build of product 'Retrace' complete! \([\d.]+s\)\s*$", logs)
            and any(b"-O" in args and any(arg.startswith(b"arm64-apple-macos") for arg in args)
                    and any(arg.endswith((b"/swiftc", b"/swift-frontend")) for arg in args)
                    for args in module_commands),
            "Expected a completed optimised arm64 SwiftPM Retrace compiler transcript")


def clean_transcription_receipt(repo, mode, frozen, logs, host, dependencies, binary=None):
    details = {"schemaVersion": 1, "mode": mode, "exit": 0, "architecture": "arm64",
               "buildHostFingerprintSHA256": host, "firstPartyArtifactsReused": False,
               "automaticDependencyResolutionEnabled": False, "resolvedDependencyRevisions": dependencies,
               "command": clean_transcription_command(repo, mode),
               **frozen}
    if mode == "release":
        transcription_release_log(logs)
        details.update(cleanNativeBuild=True, rawReleaseBinarySHA256=binary, releaseBuildLogSHA256=sha(logs))
    else:
        details.update(fullSuite=transcription_full_suite(logs), fullTestLogSHA256=sha(logs))
    return details


def check_verified_transcription_evidence(repo, scratch, commit, changed, binary, logs, build, test_logs, tests):
    require(scratch == clean_transcription_scratch(repo, "release"),
            "Provide the isolated release scratch directory from the frozen transcription worktree")
    frozen = clean_transcription_snapshot(repo, commit, changed)
    host = clean_transcription_host()
    for mode, receipt, transcript in (("release", build, logs), ("debug", tests, test_logs)):
        dependencies = clean_transcription_dependencies(repo, clean_transcription_scratch(repo, mode))
        expected = clean_transcription_receipt(repo, mode, frozen, transcript, host, dependencies, binary)
        require(json.dumps(receipt, sort_keys=True) == json.dumps(expected, sort_keys=True),
                f"The {mode} receipt differs from the frozen source, local host, command or transcript")
    return {"fullTestLogSHA256": sha(test_logs), "fullTestSummary": tests["fullSuite"]}


def coverage_update_sources(changes):
    validation = ("docs/", "App/Tests/", "UI/Tests/", "Database/Tests/", "Processing/Tests/",
                  "scripts/release_validation/", "scripts/live_preview_benchmark/")
    supporting_files = {"README.md", "CHANGELOG.md", "scripts/validate_noninteractive.py", "scripts/test_validate_noninteractive.py"}
    native = sorted(path for path in changes if not path.startswith(validation) and path not in supporting_files)
    require(COVERAGE_DECODING <= set(native) <= COVERAGE_SOURCES,
            "The change set differs from the verified conversation coverage repair")
    return native


def check_coverage_predecessor(repo, commit, installed, binary_and_plist):
    receipt = json.loads(tracked_bytes(repo, "09f90028df6ae62e26f6f9b2d88d19c4a62e1082",
                                       "docs/fixtures/release-validation/live-latency-2612.8.2-signing.json"))
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    source = receipt["sourceCommit"]
    require(info["CFBundleVersion"] == "2612.8.2" and info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == source
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The conversation coverage repair requires the exact signed 2612.8.2 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", source, commit)
    paths = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", source, commit, raw=True)
    native = coverage_update_sources([os.fsdecode(path) for path in paths.split(b"\0") if path])
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "changedProductionSources": native,
            "predecessorWorkerManifestSHA256": receipt["worker"]["manifestSHA256"]}


def latency_update_sources(changes):
    allowed_native = {"App/Audio/WhisperConfigLoader.swift", "App/ResourceProcessingPolicy.swift", "App/LiveTranscriptionController.swift",
                      "App/BackgroundProcessingGovernor.swift", "App/LocalWindowedPreviewRecognizer.swift",
                      "Shared/Protocols/BackgroundProcessingProtocol.swift", "Shared/Logging.swift",
                      "UI/ViewModels/LiveContextWorkspaceModel.swift", "UI/Views/Dashboard/ConversationReadingView.swift",
                      "UI/Views/Dashboard/LiveContextScrollInteractionObserver.swift",
                      "UI/Views/Settings/LivePreviewDecoderSettingsView.swift"} | OVERLAP_READERS | MANIFEST_READERS
    validation = ("docs/", "App/Tests/", "UI/Tests/", "Database/Tests/", "scripts/release_validation/", "scripts/live_preview_benchmark/")
    documentation = {"README.md", "CHANGELOG.md", "UI/AGENTS.md", "Vendors/whisper/README.md"}
    native = sorted(path for path in changes if not path.startswith(validation) and path not in documentation)
    require(set(native) <= allowed_native and {"App/Audio/WhisperConfigLoader.swift", "App/ResourceProcessingPolicy.swift"} <= set(native),
            "A source outside the verified Live preview and presentation changes differs from 2612.8.1")
    return native


def combined_reader_changes(names):
    changes = sorted(OVERLAP_READERS.intersection(names))
    require(changes, "The speed-only source has no saved-conversation overlap reader update")
    return changes


def check_latency_predecessor(repo, commit, installed, binary_and_plist):
    receipt = json.loads(tracked_bytes(repo, "996434defcc8d3b7577e9ff86a2b95f965dce226",
                                       "docs/fixtures/release-validation/worker-overlay-2612.8.1-signing.json"))
    source = receipt["sourceCommit"]
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    require(info["CFBundleVersion"] == "2612.8.1" and info["RetraceSourceCommit"] == info["RetraceBuildGitRevision"] == source
            and binary_and_plist == (receipt["packagedBinarySHA256"], receipt["candidateInfoPlistSHA256"]),
            "The Live latency release requires the exact signed 2612.8.1 app")
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", source, commit)
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", LIVE_SCHEDULER_SOURCE, commit)
    names = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", source, commit, raw=True)
    reader = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z", LIVE_SCHEDULER_SOURCE, commit,
                 "--", *sorted(OVERLAP_READERS), raw=True)
    native = latency_update_sources(names.decode().split("\0")[:-1])
    overlap = combined_reader_changes(reader.decode().split("\0")[:-1])
    require(MANIFEST_READERS.issubset(native), "The combined reader is missing original recording manifest lookups")
    return {"compatiblePredecessorBuild": info["CFBundleVersion"], "changedProductionSources": native,
            "changedOverlapReaderSources": overlap,
            "manifestReaderSourceSHA256": {path: sha(tracked_bytes(repo, commit, path)) for path in sorted(MANIFEST_READERS)},
            "liveSchedulerSource": LIVE_SCHEDULER_SOURCE}


def tracked(repo, commit, name):
    path = repo / name
    require(path.is_file() and not path.is_symlink() and digest(path) == sha(tracked_bytes(repo, commit, name)),
            f"File differs from frozen source: {name}")
    return path


def checked_sources(repo, commit, folders):
    paths = run("/usr/bin/git", "-C", repo, "ls-tree", "-r", "-z", "--name-only", commit, "--", *folders, raw=True)
    return [os.fsdecode(name) for name in paths.split(b"\0") if name]


def signature(path):
    summary = run(SIGN, "-d", "--verbose=4", path)
    def field(key):
        return next((line.split("=", 1)[1] for line in summary.splitlines() if line.startswith(key + "=")), None)
    return field("Identifier"), field("TeamIdentifier"), field("Authority"), "(runtime)" in summary


def designated_requirement(path):
    return next(line for line in run(SIGN, "-d", "-r-", path).splitlines() if line.startswith("designated => "))


def entitlements(path):
    body = run(SIGN, "-d", "--entitlements", ":-", path, raw=True)
    return plistlib.loads(body) if body else {}


def paths(exe):
    commands = run("/usr/bin/otool", "-arch", "arm64", "-l", exe)
    return re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset", commands)


def text_hash(exe):
    commands = run("/usr/bin/otool", "-arch", "arm64", "-l", exe)
    section = re.search(r"sectname __text\s+segname __TEXT\s+addr \S+\s+size (0x[0-9a-fA-F]+)\s+offset (\d+)", commands)
    require(section, "Missing arm64 executable code")
    size, offset = int(section[1], 16), int(section[2])
    with exe.open("rb") as fh:
        fh.seek(offset)
        data = fh.read(size)
    require(len(data) == size > 0, "Incomplete arm64 code section")
    return sha(data)


def checked_sparkle(repo, commit, scratch, products, override):
    locked = json.loads(tracked_bytes(repo, commit, "Package.resolved"))
    pin = next(x for x in locked["pins"] if x["identity"] == "sparkle")["state"]
    state = json.loads((scratch / "workspace-state.json").read_text())["object"]["artifacts"]
    artifact = next(x for x in state if x["packageRef"]["identity"] == "sparkle" and x["targetName"] == "Sparkle")
    checkout = scratch / "checkouts/Sparkle"
    require(run("/usr/bin/git", "-C", checkout, "rev-parse", "HEAD") == pin["revision"], "Sparkle revision mismatch")
    package = tracked_bytes(checkout, pin["revision"], "Package.swift").decode()
    checksum = re.search(r'let checksum = "([0-9a-f]{64})"', package)[1]
    require(artifact["source"]["checksum"] == checksum, "SwiftPM Sparkle checksum differs from pinned manifest")
    cache = Path.home() / "Library/Caches/org.swift.swiftpm/artifacts"
    candidates = [override] if override else [x for x in cache.iterdir() if x.is_file() and "sparkle" in x.name.lower()]
    archive = next((x for x in candidates if x and x.is_file() and digest(x) == checksum), None)
    require(archive, "Provide the existing, checksum-pinned SwiftPM Sparkle archive with --sparkle-archive")
    xc = Path(artifact["path"]).resolve()
    require(xc.is_relative_to(scratch.resolve()), "Unexpected SwiftPM artifact path")
    info = plistlib.loads((xc / "Info.plist").read_bytes())
    platform = next(x for x in info["AvailableLibraries"] if x["SupportedPlatform"] == "macos" and
                    "arm64" in x["SupportedArchitectures"])
    suffix = platform["LibraryIdentifier"] + "/" + platform["LibraryPath"]
    prefix = xc.name + "/" + suffix + "/"
    archived = {}
    with zipfile.ZipFile(archive) as z:
        for entry in z.infolist():
            if entry.filename.startswith(prefix) and not entry.is_dir():
                name = entry.filename[len(prefix):]
                data = z.read(entry)
                archived[name] = "link:" + data.decode() if stat.S_ISLNK(entry.external_attr >> 16) else sha(data)
    actual = tree(products / "Sparkle.framework")
    require(archived and actual == tree(xc / suffix) == archived, "Sparkle payload differs from pinned archive")
    return {"version": pin["version"], "revision": pin["revision"], "archiveSHA256": checksum,
            "treeSHA256": manifest_hash(archived)}


def package_workers(repo, commit, app):
    script = tracked(repo, commit, "scripts/package_audio_worker_runtime.py")
    run(sys.executable, "-B", script, app)
    output = app / "Contents/Resources/AudioWorker"
    expected = {}
    for name in checked_sources(repo, commit, ["scripts/audio_worker", "scripts/retrace_companion"]):
        label = Path(name).relative_to("scripts")
        if len(label.parts) == 2 and (label.suffix in (".py", ".json") or str(label) == "audio_worker/readiness.wav"):
            expected[str(label)] = sha(tracked_bytes(repo, commit, name))
    produced = tree(output)
    metadata = output / "manifest.json"
    require(produced.pop("manifest.json") == digest(metadata) and produced == expected == json.loads(metadata.read_text()),
            "Worker package contains missing, modified or untracked files")
    lock = json.loads((output / "audio_worker/runtime-lock.json").read_text())
    require(expected["audio_worker/" + lock["fixture"]["file"]] == lock["fixture"]["sha256"] and
            expected["audio_worker/runtime-pins.json"] == lock["modelPinsSHA256"] and
            expected["retrace_companion/runtime-pins.json"] == lock["contextPinsSHA256"], "Worker pins or fixture mismatch")
    return {"verifiedFiles": len(expected), "manifestSHA256": manifest_hash(expected),
            "runtimeLockSHA256": expected["audio_worker/runtime-lock.json"], "workerExecuted": False}


def sign(path, identity, signing_id, permissions, tmp):
    args = [SIGN, "--force", "--timestamp=none", "--options", "runtime", "--sign", identity, "--identifier", signing_id]
    if permissions:
        spec = tmp / "nested-entitlements.plist"
        spec.write_bytes(plistlib.dumps(permissions))
        args.extend(["--entitlements", spec])
    run(*args, path)
    require(entitlements(path) == permissions, "Signed entitlements changed unexpectedly")


def verify_loading(executables, contents):
    count = 0
    for path in executables:
        deps = [line.strip().split(" (")[0] for line in run("/usr/bin/otool", "-arch", "arm64", "-L", path).splitlines()[1:]]
        require(not set(paths(path)) - ALLOWED_RPATHS, f"Unexpected non-portable runpath in {path.name}")
        for dep in deps:
            if dep.startswith(SYSTEM_PATHS):
                continue
            require(dep.startswith("@rpath/"), f"Unexpected external library for {path.name}")
            name = dep[len("@rpath/"):]
            require(not Path(name).is_absolute() and ".." not in Path(name).parts and any(
                (folder / name).is_file() and (folder / name).resolve().is_relative_to(contents)
                for folder in (contents / "Frameworks", contents / "lib", path.parent)), "Unresolved packaged library")
            count += 1
    return count


def rename_exclusive(source, destination):
    """Publish an entire directory atomically, including when a second packager races us."""
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(os.fsencode(source), os.fsencode(destination), 4) != 0:  # Darwin RENAME_EXCL
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), destination)


LOCAL_BUILD_PREDECESSOR_CHECKS = {
    "2612.8.2": check_latency_predecessor,
    "2612.9.1": check_coverage_predecessor,
    LIVE_REPAIR_BUILD: check_live_repair_predecessor,
    CONVERSATION_OVERLAP_BUILD: check_conversation_overlap_predecessor,
    LIVE_RECOVERY_BUILD: check_live_recovery_predecessor,
    LIVE_RECOVERY_FOLLOW_UP_BUILD: check_live_recovery_follow_up_predecessor,
    READER_SCROLL_BUILD: check_reader_scroll_predecessor,
    READER_SCROLL_FOLLOW_UP_BUILD: check_reader_scroll_follow_up_predecessor,
    METADATA_BUILD: check_metadata_predecessor,
    STORAGE_BUILD: check_storage_predecessor,
    AUDIO_REFINEMENT_BUILD: check_audio_refinement_predecessor,
    TRANSCRIPT_QUALITY_BUILD: check_transcript_quality_predecessor,
    TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD: check_transcript_quality_follow_up_predecessor,
    AUDIO_REVIEW_SCHEDULING_BUILD: check_audio_review_scheduling_predecessor,
    SAVED_SPEECH_BUILD: check_saved_speech_predecessor,
    SAVED_SPEECH_FOLLOW_UP_BUILD: check_saved_speech_follow_up_predecessor,
    SAVED_SPEECH_CONTENTION_BUILD: check_saved_speech_contention_predecessor,
    QUIET_BACKGROUND_BUILD: check_quiet_background_predecessor,
    SMALLER_SCREENSHOTS_BUILD: check_smaller_screenshots_predecessor,
    VERIFIED_TRANSCRIPTION_BUILD: check_verified_transcription_predecessor,
}
LEGACY_STAGING_BUILDS = frozenset({"2612.7.1", "2612.7.2", "2612.7.3", "2612.8.1"})


def candidate_directory(requested, build, installed, repo):
    require(bool(requested) == bool(build), "--stage-directory and --local-build-version must be supplied together")
    if requested is None:
        return None
    version = r"[1-9][0-9]{0,3}\.(?:[1-9][0-9]?|0)\.(?:[1-9][0-9]?|0)"
    require(re.fullmatch(version, build), "Expected a local build version such as 2612.7.1")
    prior = plistlib.loads((installed / "Contents/Info.plist").read_bytes())["CFBundleVersion"]
    require(re.fullmatch(version, prior) and tuple(map(int, build.split("."))) > tuple(map(int, prior.split("."))),
            "Local build version must advance the installed local build")
    require(build in LOCAL_BUILD_PREDECESSOR_CHECKS or build in LEGACY_STAGING_BUILDS,
            "No signing workflow is defined for this local build version")
    directory = requested.resolve(strict=True)
    require(directory.is_dir() and directory.stat().st_uid == os.geteuid() and directory.stat().st_mode & 0o077 == 0,
            "Provide a private staging directory owned by the current user")
    protected = (Path("/Applications"), installed.resolve(), repo,
                 (Path.home() / "Library/Application Support/Retrace").resolve())
    require(not any(directory.is_relative_to(path) for path in protected), "Unsafe candidate staging directory")
    require(not os.path.lexists(directory / "Retrace.app"), "A staged candidate already exists")
    return directory


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--source", required=True, type=Path, help="Clean frozen worktree containing the release build")
    p.add_argument("--scratch", type=Path, default=Path(".build-validation/release"))
    p.add_argument("--commit", required=True, help="Full independently recorded Git SHA")
    p.add_argument("--binary-sha256", required=True, help="Independently recorded raw clean-build product hash")
    p.add_argument("--release-log", required=True, type=Path)
    p.add_argument("--clean-build-receipt", type=Path, help="Verified clean SwiftPM build for the selected repair")
    p.add_argument("--full-test-receipt", type=Path, help=f"Clean, unfiltered SwiftPM test receipt for {VERIFIED_TRANSCRIPTION_BUILD}")
    p.add_argument("--full-test-log", type=Path, help=f"Raw SwiftPM test transcript for {VERIFIED_TRANSCRIPTION_BUILD}")
    p.add_argument("--installed", type=Path, default=Path("/Applications/Retrace.app"))
    p.add_argument("--sparkle-archive", type=Path)
    p.add_argument("--preview-model", type=Path, help="Existing, checksum-pinned tiny model for the optional local preview")
    p.add_argument("--output", type=Path, required=True, help="A new receipt file, outside the frozen worktree")
    p.add_argument("--stage-directory", type=Path, help="Also retain the verified app in this existing private directory")
    p.add_argument("--local-build-version", help="New CFBundleVersion for a staged local update")
    a = p.parse_args()
    repo, expected = a.source.resolve(strict=True), a.commit
    output = a.output.resolve()
    require(not output.exists() and not output.is_relative_to(repo) and not output.is_relative_to(Path("/Applications")),
            "Receipt must be new and outside the frozen worktree and Applications")
    require(re.fullmatch(r"[a-f0-9]{40}", expected) and re.fullmatch(r"[a-f0-9]{64}", a.binary_sha256),
            "Expected the full commit and input SHA256")
    stage = candidate_directory(a.stage_directory, a.local_build_version, a.installed, repo)
    require(not stage or not output.is_relative_to(stage / "Retrace.app"), "Keep the receipt outside the signed candidate")
    transcription = a.local_build_version == VERIFIED_TRANSCRIPTION_BUILD
    require((bool(a.full_test_receipt) and bool(a.full_test_log)) if transcription
            else not (a.full_test_receipt or a.full_test_log),
            f"The {VERIFIED_TRANSCRIPTION_BUILD} signing workflow requires both the full test receipt and the raw transcript")
    def check_freeze():
        require(run("/usr/bin/git", "-C", repo, "rev-parse", "HEAD") == expected and not
                run("/usr/bin/git", "-C", repo, "status", "--porcelain", "--untracked-files=normal"),
                "Worktree does not match the frozen clean commit")
    check_freeze()
    scratch = (repo / a.scratch).resolve(strict=True)
    products = (scratch / "release").resolve(strict=True)
    require(products.is_relative_to(scratch) and products.name == "release", "Expected optimised SwiftPM products")
    logs = a.release_log.read_bytes()
    require(re.search(rb"Build(?: of product '[^']+')? complete! \([\d.]+s\)\s*$", logs), "Release build did not finish")
    raw = products / "Retrace"
    require(digest(raw) == a.binary_sha256 and run("/usr/bin/lipo", "-archs", raw) == "arm64", "Unexpected release executable")
    raw_code = text_hash(raw)
    run(SIGN, "--verify", "--deep", "--strict", a.installed)
    signing_id, team, identity, hardened = signature(a.installed)
    require(signing_id == "io.retrace.app" and team and identity and identity.startswith("Developer ID Application: ") and hardened,
            "Installed identity is not a hardened Retrace Developer ID")
    installed_proof = designated_requirement(a.installed)
    installed_before = (digest(a.installed / "Contents/MacOS/Retrace"), digest(a.installed / "Contents/Info.plist"))
    native_updates = None
    if a.local_build_version in LOCAL_BUILD_PREDECESSOR_CHECKS:
        require(a.preview_model, "This Live preview release requires its included model")
        check_prior = LOCAL_BUILD_PREDECESSOR_CHECKS[a.local_build_version]
        native_updates = check_prior(repo, expected, a.installed, installed_before)
    build_receipt_bytes = None
    if transcription:
        require(a.clean_build_receipt, "Provide the exact clean build receipt for this transcription update")
        build_receipt_bytes = a.clean_build_receipt.read_bytes()
        test_receipt_bytes = a.full_test_receipt.read_bytes()
        native_updates.update(check_verified_transcription_evidence(
            repo, scratch, expected, native_updates, a.binary_sha256, logs, json.loads(build_receipt_bytes),
            a.full_test_log.read_bytes(), json.loads(test_receipt_bytes),
        ), fullTestReceiptSHA256=sha(test_receipt_bytes))
    elif a.local_build_version in (LIVE_REPAIR_BUILD, CONVERSATION_OVERLAP_BUILD, *LIVE_RECOVERY_BUILDS, *READER_SCROLL_BUILDS,
                                 METADATA_BUILD, STORAGE_BUILD, AUDIO_REFINEMENT_BUILD, TRANSCRIPT_QUALITY_BUILD,
                                 TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, AUDIO_REVIEW_SCHEDULING_BUILD,
                                 SAVED_SPEECH_BUILD, SAVED_SPEECH_FOLLOW_UP_BUILD, SAVED_SPEECH_CONTENTION_BUILD,
                                 QUIET_BACKGROUND_BUILD, SMALLER_SCREENSHOTS_BUILD):
        require(a.clean_build_receipt, "Provide the exact clean build receipt for this repair")
        build_receipt_bytes = a.clean_build_receipt.read_bytes()
        build = json.loads(build_receipt_bytes)
        check_live_repair_build(build, expected, a.binary_sha256, sha(logs), native_updates["changedProductionSources"])
        if a.local_build_version == CONVERSATION_OVERLAP_BUILD:
            require(build.get("exit") == 0 and build.get("firstPartyArtifactsReused") is False
                    and build.get("packageLockSHA256") == sha(tracked_bytes(repo, expected, "Package.resolved")),
                    "The Conversation overlap repair requires a clean first-party build and the frozen package lock")
        if a.local_build_version in (*LIVE_RECOVERY_BUILDS, *READER_SCROLL_BUILDS, METADATA_BUILD, STORAGE_BUILD,
                                     AUDIO_REFINEMENT_BUILD, TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD,
                                     AUDIO_REVIEW_SCHEDULING_BUILD, SAVED_SPEECH_BUILD, SAVED_SPEECH_FOLLOW_UP_BUILD,
                                     SAVED_SPEECH_CONTENTION_BUILD, QUIET_BACKGROUND_BUILD, SMALLER_SCREENSHOTS_BUILD):
            check_live_recovery_build(build, native_updates["changedProductionSourceSHA256"],
                                      sha(tracked_bytes(repo, expected, "Package.resolved")))
    info = plistlib.loads(tracked_bytes(repo, expected, "UI/Info.plist"))
    perms = plistlib.loads(tracked_bytes(repo, expected, "UI/Retrace.entitlements"))
    require(all(isinstance(info.get(key), str) and info[key].strip() for key in USAGE) and
            all(perms.get(k) is True for k in ("com.apple.security.device.audio-input", "com.apple.security.device.screen-recording")),
            "Missing checked-in capture descriptions or entitlements")
    require(info["CFBundleIdentifier"] == signing_id and info["CFBundleExecutable"] == "Retrace" and
            info["CFBundlePackageType"] == "APPL", "Unexpected product configuration")
    config = tracked_bytes(repo, expected, "project.yml").decode()
    for field, setting in (("CFBundleVersion", "CURRENT_PROJECT_VERSION"), ("CFBundleShortVersionString", "MARKETING_VERSION")):
        version = re.search(rf'^\s*{setting}:\s*"([0-9.]+)"\s*$', config, re.M)
        require(version, f"Missing source version: {setting}")
        info[field] = version[1]
    version_from_source = [info["CFBundleShortVersionString"], info["CFBundleVersion"]]
    info.update(RetraceSourceCommit=expected, RetraceBuildGitRevision=expected)
    if stage:
        info.update(CFBundleVersion=a.local_build_version, RetraceLocalBuild=True, RetraceBuildSourceState="clean")
    sparkle = checked_sparkle(repo, expected, scratch, products, a.sparkle_archive)
    assets = {Path(n).relative_to("UI").as_posix(): sha(tracked_bytes(repo, expected, n))
              for n in checked_sources(repo, expected, ["UI/Assets.xcassets"])}
    # SwiftPM copies this individual file into the root of the sealed resource bundle.
    # Old reader-only commits legitimately have no naming policy.
    calibration_path = "UI/Resources/SpeakerNamingCalibration.json"
    if checked_sources(repo, expected, [calibration_path]):
        assets["SpeakerNamingCalibration.json"] = sha(tracked_bytes(repo, expected, calibration_path))
    require(assets and assets == tree(products / "Retrace_Retrace.bundle"), "SwiftPM app resource differs from Git")
    with tempfile.TemporaryDirectory(prefix="retrace-static-release-", dir=stage) as temporary:
        tmp = Path(temporary).resolve()
        app = tmp / "Retrace.app"
        contents = app / "Contents"
        mac, resources, frameworks, libs = [contents / n for n in ("MacOS", "Resources", "Frameworks", "lib")]
        for folder in (mac, resources, frameworks, libs):
            folder.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        (contents / "PkgInfo").write_bytes(b"APPL????")
        shutil.copy2(tracked(repo, expected, "AppIcon.icns"), resources / "AppIcon.icns")
        shutil.copy2(tracked(repo, expected, "Vendors/whisper/LICENSE"), resources / "whisper-LICENSE.txt")
        if a.preview_model:
            require(a.preview_model.is_file() and a.preview_model.stat().st_size == PREVIEW_MODEL_BYTES
                    and digest(a.preview_model) == PREVIEW_MODEL_SHA256, "Unexpected local preview model")
            preview_dir = resources / "LivePreview"
            preview_dir.mkdir()
            shutil.copyfile(a.preview_model, preview_dir / "ggml-tiny.bin")
            shutil.copyfile(tracked(repo, expected, "Vendors/whisper/OPENAI-MODEL-LICENSE"), preview_dir / "LICENSE")
        shutil.copytree(products / "Retrace_Retrace.bundle", resources / "Retrace_Retrace.bundle")
        require(tree(resources / "Retrace_Retrace.bundle") == assets, "Resource copy mismatch")
        workers = package_workers(repo, expected, app)
        staged = mac / "Retrace"
        shutil.copy2(raw, staged)
        require(digest(staged) == a.binary_sha256, "Executable copy changed")
        edits = []
        for item in paths(staged):
            if item not in ALLOWED_RPATHS:
                require(item == str(repo / "Vendors/whisper/lib") or
                        (item.startswith("/Applications/Xcode") and ".xctoolchain/usr/lib/swift" in item), "Unknown build runpath")
                edits.extend(["-delete_rpath", item])
        if "@executable_path/../Frameworks" not in paths(staged):
            edits.extend(["-add_rpath", "@executable_path/../Frameworks"])
        if edits:
            run("/usr/bin/install_name_tool", *edits, staged)
        require(set(paths(staged)) == ALLOWED_RPATHS, "Expected self-contained executable runpaths")
        native = {}
        scrubbed = {}
        for name in LIBRARIES:
            inp, dest = tracked(repo, expected, "Vendors/whisper/lib/" + name), libs / name
            shutil.copy2(inp, dest)
            require(digest(dest) == digest(inp), "Whisper copy mismatch")
            require(run("/usr/bin/lipo", "-archs", inp) == "arm64", "Unexpected vendored architecture")
            original_paths = paths(dest)
            stale = [item for item in original_paths if item not in ALLOWED_RPATHS]
            if stale:
                require(all(item.startswith("/tmp/whisper.cpp/build/") for item in stale),
                        "Unexpected vendored library build path")
                changes = [arg for item in stale for arg in ("-delete_rpath", item)]
                if "@loader_path" not in original_paths:
                    changes.extend(["-add_rpath", "@loader_path"])
                run("/usr/bin/install_name_tool", *changes, dest)
                scrubbed[name] = len(stale)
            sign(dest, identity, signature(inp)[0] or name, {}, tmp)
            require(text_hash(dest) == text_hash(inp), "Native machine code changed")
            require(signature(dest)[1] == team, "Whisper library team mismatch")
            native[name] = digest(inp)
        framework = frameworks / "Sparkle.framework"
        shutil.copytree(products / "Sparkle.framework", framework, symlinks=True)
        require(manifest_hash(tree(framework)) == sparkle["treeSHA256"], "Staged Sparkle differs from artifact")
        version = (framework / "Versions/Current").resolve(strict=True)
        nested = [version / "Autoupdate", *(version / "XPCServices").glob("*.xpc"), version / "Updater.app", framework]
        for item in nested:
            signer_id = signature(item)[0]
            require(signer_id, "Unsigned nested Sparkle identity")
            sign(item, identity, signer_id, entitlements(item), tmp)
            require(signature(item)[1] == team, "Unexpected nested Developer ID team")
        sign(app, identity, signing_id, perms, tmp)
        run(SIGN, "--verify", "--deep", "--strict", "--all-architectures", app)
        require(signature(app) == (signing_id, team, identity, True) and
                designated_requirement(app) == installed_proof,
                "Staged and installed designated requirements differ")
        require(text_hash(staged) == raw_code and digest(raw) == a.binary_sha256, "Optimised machine code changed")
        require(tree(resources / "Retrace_Retrace.bundle") == assets, "Signed resource changed")
        nested_code = [version / "Autoupdate", version / "Sparkle", *version.glob("**/Contents/MacOS/*")]
        links = verify_loading([staged, *(libs / n for n in LIBRARIES), *nested_code], contents)
        receipt = {"schemaVersion": 1, "observedUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
            "sourceCommit": expected, "rawReleaseBinarySHA256": a.binary_sha256, "releaseBuildLogSHA256": sha(logs),
            "packagedBinarySHA256": digest(staged), "arm64TextSectionSHA256": raw_code, "sameMachineCodeAfterPackaging": True,
            "bundleIdentifier": signing_id, "developerIDTeam": team, "hardenedRuntime": True, "deepStrictAllArchitectures": True,
            "matchesInstalledDesignatedRequirement": True, "signedEntitlementsMatchSource": True,
            "entitlementKeys": sorted(perms), "usageDescriptionKeys": list(USAGE), "legacySpeechUsageKey": "NSSpeechRecognitionUsageDescription" in info,
            "sourcePlistSHA256": sha(tracked_bytes(repo, expected, "UI/Info.plist")), "sourceEntitlementsSHA256": sha(tracked_bytes(repo, expected, "UI/Retrace.entitlements")),
            "versionFromSource": version_from_source, "storeBuildVersionAssigned": False,
            "permittedRunpaths": sorted(paths(staged)), "nonSystemLoadCommandsResolved": links,
            "packageResources": {"count": len(assets), "manifestSHA256": manifest_hash(assets),
                "iconSHA256": digest(resources / "AppIcon.icns"), "whisperLicenseSHA256": digest(resources / "whisper-LICENSE.txt")},
            "whisperInputSHA256": native, "removedVendorBuildRunpathCounts": scrubbed, "sparkle": sparkle, "worker": workers,
            "scope": "Static packaging and signing of the real SwiftPM app. TCC grants, notarisation, UI and live device behaviour were not exercised.",
            "candidateLaunched": False, "installed": False, "runtimePermissionsQueried": False}
        if a.preview_model:
            require(digest(resources / "LivePreview/ggml-tiny.bin") == PREVIEW_MODEL_SHA256,
                    "Signed preview model differs from the validated decoder")
            receipt["optionalLivePreview"] = {"modelSHA256": PREVIEW_MODEL_SHA256, "modelBytes": PREVIEW_MODEL_BYTES,
                "licenseSHA256": digest(resources / "LivePreview/LICENSE"),
                **preview_decoder_defaults(repo, expected, resources / "LivePreview/ggml-tiny.bin", tmp)}
        if native_updates is not None:
            require(receipt["optionalLivePreview"]["defaultEnabled"], "The frozen Live fallback did not select the included model")
            if "predecessorWorkerManifestSHA256" in native_updates:
                require(workers["manifestSHA256"] == native_updates["predecessorWorkerManifestSHA256"],
                        "The coverage repair changes the companion worker")
            receipt.update(packagingMethod="clean_optimised_swiftpm_build", **native_updates)
            if build_receipt_bytes is not None:
                receipt["cleanBuildReceiptSHA256"] = sha(build_receipt_bytes)
        if transcription:
            name = VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY
            require(native[name] == VERIFIED_TRANSCRIPTION_WHISPER_SHA256[f"Vendors/whisper/lib/{name}"],
                    "The packaged Whisper input differs from the reviewed library")
            receipt["packagedWhisperLibrarySHA256"] = digest(libs / name)
        check_freeze()
        if transcription:
            clean_transcription_snapshot(repo, expected, native_updates)
        require(installed_before == (digest(a.installed / "Contents/MacOS/Retrace"), digest(a.installed / "Contents/Info.plist")),
                "Installed executable or plist changed concurrently")
        receipt["installedExecutableAndPlistUnchanged"] = True
        if stage:
            prior_info = plistlib.loads((a.installed / "Contents/Info.plist").read_bytes())
            receipt.update(localBuildVersion=a.local_build_version, retainedCandidate=True,
                           installedBuildAtPreparation=prior_info["CFBundleVersion"],
                           installedSourceAtPreparation=prior_info.get("RetraceSourceCommit"),
                           installedExecutableAtPreparationSHA256=installed_before[0], installedInfoPlistAtPreparationSHA256=installed_before[1],
                           candidateInfoPlistSHA256=digest(contents / "Info.plist"))
            rename_exclusive(app, stage / "Retrace.app")
    receipt["disposableBundleRemoved"] = stage is None and not app.exists()
    with output.open("x") as fh:
        json.dump(receipt, fh, indent=2, sort_keys=True)
        fh.write("\n")
    print(f"Verified {'and retained the local update' if stage else 'and removed the static bundle'}. Receipt: {output}")


if __name__ == "__main__":
    main()
