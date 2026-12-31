"""Stage a pinned local Retrace release and protect privacy state before a November rollback."""

import argparse
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import stat
import subprocess
import tempfile
from contextlib import closing

from verify_signed_bundle import (
    AUDIO_REFINEMENT_BUILD, AUDIO_REFINEMENT_COMMIT, AUDIO_REFINEMENT_SIGNING_RECEIPT_SHA256, AUDIO_REFINEMENT_SOURCES,
    AUDIO_REVIEW_SCHEDULING_BUILD, AUDIO_REVIEW_SCHEDULING_COMMIT, AUDIO_REVIEW_SCHEDULING_SOURCES,
    CONVERSATION_OVERLAP_BUILD, CONVERSATION_OVERLAP_SOURCES,
    COVERAGE_DECODING, COVERAGE_SOURCES, LIVE_SCHEDULER_SOURCE, OVERLAP_READERS,
    LIVE_RECOVERY_BUILDS, LIVE_RECOVERY_FIRST_RELEASE_SOURCE, LIVE_RECOVERY_FOLLOW_UP_BUILD, LIVE_RECOVERY_SOURCES,
    LIVE_REPAIR_BUILD, LIVE_REPAIR_PACKAGING, LIVE_REPAIR_REQUIRED, LIVE_REPAIR_SOURCES,
    METADATA_BASE, METADATA_BUILD, METADATA_SOURCES,
    QUIET_BACKGROUND_BUILD, QUIET_BACKGROUND_COMMIT, QUIET_BACKGROUND_SIGNING_RECEIPT_SHA256, QUIET_BACKGROUND_SOURCES,
    READER_SCROLL_BUILD, READER_SCROLL_BUILDS, READER_SCROLL_SOURCES,
    READER_SCROLL_FOLLOW_UP_BUILD, READER_SCROLL_FOLLOW_UP_SOURCES,
    SAVED_SPEECH_BUILD, SAVED_SPEECH_COMMIT, SAVED_SPEECH_SIGNING_RECEIPT_SHA256, SAVED_SPEECH_SOURCES,
    SAVED_SPEECH_CONTENTION_BUILD, SAVED_SPEECH_CONTENTION_COMMIT, SAVED_SPEECH_CONTENTION_SIGNING_RECEIPT_SHA256,
    SAVED_SPEECH_CONTENTION_SOURCES, SAVED_SPEECH_FOLLOW_UP_BUILD, SAVED_SPEECH_FOLLOW_UP_COMMIT,
    SMALLER_SCREENSHOTS_BUILD, SMALLER_SCREENSHOTS_COMMIT, SMALLER_SCREENSHOTS_SIGNING_RECEIPT_SHA256,
    SMALLER_SCREENSHOTS_SOURCES,
    SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPT_SHA256, SAVED_SPEECH_FOLLOW_UP_SOURCES,
    STORAGE_BASE, STORAGE_BUILD, STORAGE_COMMIT, STORAGE_SIGNING_RECEIPT_SHA256, STORAGE_SOURCES,
    TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_COMMIT, TRANSCRIPT_QUALITY_SIGNING_RECEIPT_SHA256,
    TRANSCRIPT_QUALITY_SOURCES, TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT,
    TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPT_SHA256, TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES,
    VERIFIED_TRANSCRIPTION_BASE, VERIFIED_TRANSCRIPTION_BASE_TREE, VERIFIED_TRANSCRIPTION_BUILD,
    VERIFIED_TRANSCRIPTION_SOURCES, VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY, VERIFIED_TRANSCRIPTION_WHISPER_SHA256,
    designated_requirement, digest, rename_exclusive, require, run, sha, signature,
)


BASELINE = "b495d4a8904fb221053e02369f80557cd4ca9538"
READER = "5b2083c1000ffd249ed9f9a6076fab45a105b96f"
# Each entry pins the full source commit, packaged executable digest and Info.plist digest.
INTEGRATED_RELEASES = {
    "2612.7.2": ("1b4343f87685caeb635072b7c22c8e805d6bcf27",
                 "20617df97b98e3854a5d34a89af697d895bb0911867397c4f9e5d24a3591c1f3",
                 "83a0a6270af88238a8cc9a48d21e0f220d46a3c95fe4372810dcdbb30b8c2559"),
    "2612.7.3": ("dcf51c81ab0909f9a4324fd7b08d2f5bc26f0a43",
                 "953ec5a2b43a98a852f320ac484d20cd11b18e93986ce3d42af6b046c05f2f65",
                 "bceffcc11828f48a67ac9394c4d209de7b275215294d33c12f904d8a25b5cd0c"),
}
# Worker-only releases require the exact integrated predecessor as well as the signed successor.
WORKER_RELEASES = {
    "2612.8.1": ("0e3f67699b14a1057de0a61bd4ff389f111fcd78",
                 "058b633b858ec429dc3e752db14ee85b2e49e94fa02c260599d4fbcbbcd68b4b",
                 "b0496e6b79e62c4408b8bdc7a7a4cadda0abbfad9870a66b8038d3e77b3dc167"),
}
# The combined scheduler and saved-conversation reader, from the verified clean native build.
LATENCY_RELEASES = {
    "2612.8.2": ("5ed880a573e41be7e3704952c71b6a3975be1be2",
                 "0940969e58e45efb79dd6d83e9ee128f250147cebc8230fe3eba1884a63d88e4",
                 "8be6e1daaeae16ffff8da9b5f08e58670d2a0e3923bb9551027d8d3bac1b9b60"),
}
COVERAGE_RELEASES = {
    "2612.9.1": ("22b79d0deb1af4e24cbdfb74e23c9c592d6a5e63",
                 "a68fe8977b3d5348823ade151730160abe11bf2a3b554e417d6c005be5f57b26",
                 "c74fd32c841781f5c51a958e84f021d42fa437a0839cdd649a39dfac8a7cce27"),
}
LIVE_REPAIR_RELEASES = {
    "2612.10.1": ("8c4b7a09453a599e81ceed7a33182a4f7a8b2ac6",
                  "6475152df5bb7594b3d8fe5c1f1e426997bc5bac73fd48e9b799f6923bb5161c",
                  "ac22125a0324751b6750bd9a930e9299dc9220ad9048abe96b814612bb18f640"),
}
CONVERSATION_OVERLAP_RELEASES = {
    "2612.10.2": ("749a9628007a22ac03dd8fe4968d17f93c7cff54",
                  "9cd2536684963e229c0cdabcc4344c7fa2f5089238d4cbdfb1f973e75bc747d4",
                  "2d868752e32415eb8ee08c9a24d6a277291c8ae02ad1ae3830a879fd01f02e2d"),
}
LIVE_RECOVERY_RELEASES = {
    "2612.14.1": ("7cf3a4896c71878c40dd0a2b9ed4abc630e5e588",
                  "eb54a54ec7a4718ac1dddb8ba4eee2cf9c498dec9b63de4d66d8193b3f6f01be",
                  "a707b3a5dcc95e6273a662bd1e74b829dd2542877c4b4d3d598a1feaa762cc45"),
    "2612.14.2": ("8eaa251bab74ebfad20198e84778c968004fd14f",
                  "0698568c95c402d827c094c140b614c932e54d592bcc8b9b7b06c6ae815ae22a",
                  "a6ead94a9f952b86defd8125274172677816c963c9768bf2abecf57b0f4e02da"),
}
LIVE_RECOVERY_SIGNING_RECEIPTS = {
    "2612.14.1": "b39098e54fb14577c1f34c5edbf83d759418f31ba5e97d105ed30fc94b299535",
    "2612.14.2": "2b4ea5837fb5a0210d70174d406acca0a45c362db0fcea24f1f6b16b31e044ed",
}
READER_SCROLL_RELEASES = {
    "2612.14.3": ("a539802093633a1b2c5335b2ffe7dbad67471701",
                  "d1a0ae07fdba274c7e3fa41f87478525268d6db9ed31c1df378e7806ef8199c2",
                  "f42d9245333cfc77f6dd7f15f9c078285089bc3fc82052dad6593b5ce29811d3"),
    "2612.14.4": ("e4e491732ce12ba12f00d2976aa259c25c282f59",
                  "f440b3d18667efbddd9876c5dd98861c89d77ef885721095af728564ffc98bb8",
                  "954824eab85b3a4bc165f3aab2cf7848fddd170fbd267a0e7ccafb0b9baa2fe6"),
}
READER_SCROLL_SIGNING_RECEIPTS = {
    "2612.14.3": "2d63afe3c757502e2784cd613ec42c51554115e1f57e75153aea686ebc9b7879",
    "2612.14.4": "ecf85a7b798586fa7d2d2c598bf5a7db9ace07c29a25c4aff6bfbea78fdc5871",
}
# Source, signed executable, Info.plist and receipt for the app-only metadata repair.
METADATA_RELEASES = {
    "2612.15.1": ("49eb87b8188aff282bf1da761301f35cfe1f8747",
                  "94f095abcb9caaef1626becde110c5983e143936882f36493f0c46a745c39582",
                  "990e29e0e9f5698713e8b00fa058447e02e66ba2e5f3807c721cf9c12c2f3e2e"),
}
METADATA_SIGNING_RECEIPTS = {
    "2612.15.1": "5e0b861cf171a5b33d1a45098dead7c97ce89374f96549375ec179b9f1cd01b4",
}
STORAGE_RELEASES = {
    STORAGE_BUILD: (STORAGE_COMMIT,
                    "8c67d4e533e2909f9615857ff942f410882524a64f33fa6844b4932336f2ddbf",
                    "1b0dbba2b7829200e43709af9eaf278531dc2d195a5ad61be409df97482787b3"),
}
STORAGE_SIGNING_RECEIPTS = {
    STORAGE_BUILD: STORAGE_SIGNING_RECEIPT_SHA256,
}
AUDIO_REFINEMENT_RELEASES = {
    AUDIO_REFINEMENT_BUILD: (AUDIO_REFINEMENT_COMMIT,
                             "83694a890318738692fa84e5df579d3500c00dd122d961f485d9efa6cbc31e40",
                             "1c29b7056767a9b1a7c3c4aa2f78934d1e864ef221d7da2142961b14339c81a7"),
}
AUDIO_REFINEMENT_SIGNING_RECEIPTS = {
    AUDIO_REFINEMENT_BUILD: AUDIO_REFINEMENT_SIGNING_RECEIPT_SHA256,
}
TRANSCRIPT_QUALITY_RELEASES = {
    TRANSCRIPT_QUALITY_BUILD: (TRANSCRIPT_QUALITY_COMMIT,
                               "1e9f3cf53f1a596df8b91d1cfd5a3d25cce0271298fab21f0469bd861b4fdc50",
                               "0fed69b37e80046417d3aee0060e70041053a8f8abaaab67e9a825537e3c5e4a"),
}
TRANSCRIPT_QUALITY_SIGNING_RECEIPTS = {
    TRANSCRIPT_QUALITY_BUILD: TRANSCRIPT_QUALITY_SIGNING_RECEIPT_SHA256,
}
TRANSCRIPT_QUALITY_FOLLOW_UP_RELEASES = {
    TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD: (
        TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT,
        "2b0f4988a20e09c45c9e1a425717f7bd90ab63fbbf728f3a9224c0dfadc8893c",
        "3e3d77a7c455ebca9a52e6725f093c3ffa21901d8130db37336461b58fac61cc",
    ),
}
TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPTS = {
    TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD: TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPT_SHA256,
}
# Set after verifying the retained signed app and its receipt.
AUDIO_REVIEW_SCHEDULING_RELEASES = {
    AUDIO_REVIEW_SCHEDULING_BUILD: (
        AUDIO_REVIEW_SCHEDULING_COMMIT,
        "d0f959ba57f66a6dc1a3ecec9a9698b766bfc489916340cdb55c08c88eb569ae",
        "3d01a4dbd10cd6c927bb8cfc80c8ef11466ba6b4a5a82793afc57f44f67a4eed",
    ),
}
AUDIO_REVIEW_SCHEDULING_SIGNING_RECEIPTS = {
    AUDIO_REVIEW_SCHEDULING_BUILD: "8330e2f32d5b4abad43c619eb15542fde0b15ff9e94fd9f2f6ed719ae8037470",
}
SAVED_SPEECH_RELEASES = {
    SAVED_SPEECH_BUILD: (
        SAVED_SPEECH_COMMIT,
        "005019fd47872d2b4a8b1201a5ea813e230b82d2ffbcf3560f591c4b21c58744",
        "a7a52b50f13702fc637fe682f331d554ffaeeb52283b63d91980a39a751fd1bc",
    ),
}
SAVED_SPEECH_SIGNING_RECEIPTS = {
    SAVED_SPEECH_BUILD: SAVED_SPEECH_SIGNING_RECEIPT_SHA256,
}
SAVED_SPEECH_FOLLOW_UP_RELEASES = {
    SAVED_SPEECH_FOLLOW_UP_BUILD: (
        SAVED_SPEECH_FOLLOW_UP_COMMIT,
        "5325b4766a6aaf2cfc0ade9405b5b28abebdd02d011dc53afc8d51397f040f86",
        "25289c4f2520a55a38b53fd27d25c578943e3c41fb7aa411728256179831d779",
    ),
}
SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPTS = {
    SAVED_SPEECH_FOLLOW_UP_BUILD: SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPT_SHA256,
}
# These pins deliberately fail receipt validation until the signed artifacts are retained.
SAVED_SPEECH_CONTENTION_RELEASES = {
    SAVED_SPEECH_CONTENTION_BUILD: (
        SAVED_SPEECH_CONTENTION_COMMIT,
        "93099e2583637e461a4f9889fe13ec92b46784fc124326131d11dd322714170f",
        "c2b92a2ddc47101503e65ffaa3fb501ba8f34cf920c4a8547b400fab7c204c7a",
    ),
}
SAVED_SPEECH_CONTENTION_SIGNING_RECEIPTS = {
    SAVED_SPEECH_CONTENTION_BUILD: SAVED_SPEECH_CONTENTION_SIGNING_RECEIPT_SHA256,
}
QUIET_BACKGROUND_RELEASES = {
    QUIET_BACKGROUND_BUILD: (
        QUIET_BACKGROUND_COMMIT,
        "9d5b9995fb33b08abd249ccea5bebe8f68cf300395283c8b5afb31eef1d3a30d",
        "d495e6b58ae527dc63a9283ff71eb8be27791a42121c508472d0b2e58082dc98",
    ),
}
QUIET_BACKGROUND_SIGNING_RECEIPTS = {
    QUIET_BACKGROUND_BUILD: QUIET_BACKGROUND_SIGNING_RECEIPT_SHA256,
}
SMALLER_SCREENSHOTS_RELEASES = {
    SMALLER_SCREENSHOTS_BUILD: (
        SMALLER_SCREENSHOTS_COMMIT,
        "faa08dc4f6875ce44fb83974533e41b3c0adc34a48075b672cce918df65487a3",
        "aa6874232cce824310324088da800bbace5e04d0b91b89bedd78e97ff10d64f4",
    ),
}
SMALLER_SCREENSHOTS_SIGNING_RECEIPTS = {
    SMALLER_SCREENSHOTS_BUILD: SMALLER_SCREENSHOTS_SIGNING_RECEIPT_SHA256,
}
# Set both pins only after independently verifying the retained Developer ID app and its exact signing receipt.
VERIFIED_TRANSCRIPTION_RELEASES = {}
VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS = {}
PREDECESSOR_WORKER_MANIFEST_SHA256 = "0ebd0b2fac1457afd40de7de3ea2a8ad304b2d42c2cb11f4be82b9cd8b9ecfcb"
TEAM = "CC88WZ5SQ7"
RESERVE = 20 * 1024**3
SUPPORT = Path.home() / "Library/Application Support"
INSTALLED = Path("/Applications/Retrace.app")
LIBRARY = SUPPORT / "Retrace"
RECOVERY_ROOT = SUPPORT / "Retrace Candidates"
DATABASE_FILES = ("retrace.db", "retrace.db-wal", "retrace.db-journal")


def read_receipt(path):
    return verify_receipt(path.read_bytes())


def transcription_test_summary(summary):
    if not isinstance(summary, dict) or summary.keys() != {"tests", "passed", "skipped", "failedTests"}:
        return False
    if any(type(count) is not int for count in summary.values()):
        return False
    # Match the predecessor coverage floor enforced by the signing verifier.
    return (summary["tests"] >= 2202 and summary["passed"] >= 2160 and summary["skipped"] >= 0
            and summary["passed"] + summary["skipped"] == summary["tests"] and summary["failedTests"] == 0)


def verified_transcription_pair(receipt, receipt_bytes, candidate, predecessor):
    version = VERIFIED_TRANSCRIPTION_BUILD
    require(candidate == VERIFIED_TRANSCRIPTION_RELEASES.get(version)
            and sha(receipt_bytes) == VERIFIED_TRANSCRIPTION_SIGNING_RECEIPTS.get(version),
            "This installer requires a verified, pinned Retrace transcription package and signing receipt")
    require(receipt.get("installedBuildAtPreparation") == receipt.get("compatiblePredecessorBuild")
            == SMALLER_SCREENSHOTS_BUILD and predecessor == SMALLER_SCREENSHOTS_RELEASES[SMALLER_SCREENSHOTS_BUILD]
            and predecessor[0] == receipt.get("signedPredecessorSourceCommit") == SMALLER_SCREENSHOTS_COMMIT,
            "This installer requires the exact verified 2612.29.1 predecessor")
    require(receipt.get("verifiedTranscriptionBaseSource") == VERIFIED_TRANSCRIPTION_BASE
            and receipt.get("verifiedTranscriptionBaseTree") == VERIFIED_TRANSCRIPTION_BASE_TREE,
            "The verified transcription baseline changed")
    hashes = receipt.get("changedProductionSourceSHA256")
    require(receipt.get("changedProductionSources") == sorted(VERIFIED_TRANSCRIPTION_SOURCES)
            and isinstance(hashes, dict) and hashes.keys() == VERIFIED_TRANSCRIPTION_SOURCES
            and all(isinstance(value, str) and re.fullmatch(r"[a-f0-9]{64}", value) for value in hashes.values()),
            "The verified transcription production scope changed")
    name = VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY
    inputs = receipt.get("whisperInputSHA256")
    packaged = receipt.get("packagedWhisperLibrarySHA256")
    require(receipt.get("changedWhisperVendorSHA256") == VERIFIED_TRANSCRIPTION_WHISPER_SHA256
            and isinstance(inputs, dict) and inputs.get(name) == VERIFIED_TRANSCRIPTION_WHISPER_SHA256[f"Vendors/whisper/lib/{name}"]
            and isinstance(packaged, str) and re.fullmatch(r"[a-f0-9]{64}", packaged),
            "The verified transcription Whisper vendor evidence changed")
    worker = receipt.get("worker")
    preview = receipt.get("optionalLivePreview")
    require(isinstance(worker, dict) and worker.get("manifestSHA256") == PREDECESSOR_WORKER_MANIFEST_SHA256
            == receipt.get("predecessorWorkerManifestSHA256") and worker.get("workerExecuted") is False
            and isinstance(preview, dict) and preview.get("defaultEnabled") is True
            and preview.get("explicitCPUChoicePreserved") is True,
            "The verified transcription update must preserve the worker and preview configuration")
    require(receipt.get("packagingMethod") == LIVE_REPAIR_PACKAGING
            and isinstance(candidate[0], str) and re.fullmatch(r"[a-f0-9]{40}", candidate[0])
            and all(isinstance(value, str) and re.fullmatch(r"[a-f0-9]{64}", value)
                    for value in (*candidate[1:], receipt.get("cleanBuildReceiptSHA256"),
                                  receipt.get("rawReleaseBinarySHA256"), receipt.get("releaseBuildLogSHA256"),
                                  receipt.get("fullTestReceiptSHA256"), receipt.get("fullTestLogSHA256")))
            and transcription_test_summary(receipt.get("fullTestSummary")),
            "The verified transcription update requires a clean build and a passing full test suite")
    require(receipt.get("bundleIdentifier") == "io.retrace.app" and receipt.get("deepStrictAllArchitectures") is True
            and receipt.get("hardenedRuntime") is True and receipt.get("candidateLaunched") is False
            and receipt.get("runtimePermissionsQueried") is False
            and receipt.get("installedExecutableAndPlistUnchanged") is True,
            "The verified transcription signing receipt has inconsistent bundle or installation evidence")
    return True


def verify_receipt(receipt_bytes):
    receipt = json.loads(receipt_bytes)
    require(isinstance(receipt, dict), "Missing verified release receipt")
    version = receipt.get("localBuildVersion")
    require(isinstance(version, str), "Missing verified release version")
    candidate = (receipt.get("sourceCommit"), receipt.get("packagedBinarySHA256"), receipt.get("candidateInfoPlistSHA256"))
    older = receipt.get("installedBuildAtPreparation")
    predecessor = (receipt.get("installedSourceAtPreparation"), receipt.get("installedExecutableAtPreparationSHA256"),
                   receipt.get("installedInfoPlistAtPreparationSHA256"))
    if version == VERIFIED_TRANSCRIPTION_BUILD:
        pinned = verified_transcription_pair(receipt, receipt_bytes, candidate, predecessor)
    elif version in (LIVE_REPAIR_BUILD, CONVERSATION_OVERLAP_BUILD, *LIVE_RECOVERY_BUILDS, *READER_SCROLL_BUILDS,
                   METADATA_BUILD, STORAGE_BUILD, AUDIO_REFINEMENT_BUILD, TRANSCRIPT_QUALITY_BUILD,
                   TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, AUDIO_REVIEW_SCHEDULING_BUILD,
                   SAVED_SPEECH_BUILD, SAVED_SPEECH_FOLLOW_UP_BUILD, SAVED_SPEECH_CONTENTION_BUILD,
                   QUIET_BACKGROUND_BUILD, SMALLER_SCREENSHOTS_BUILD):
        sources = receipt.get("changedProductionSources")
        preview = receipt.get("optionalLivePreview")
        worker = receipt.get("worker")
        if version == SMALLER_SCREENSHOTS_BUILD:
            old_version, old_pins = QUIET_BACKGROUND_BUILD, QUIET_BACKGROUND_RELEASES
            new_pins = SMALLER_SCREENSHOTS_RELEASES
            required = allowed = SMALLER_SCREENSHOTS_SOURCES
        elif version == QUIET_BACKGROUND_BUILD:
            old_version, old_pins = SAVED_SPEECH_CONTENTION_BUILD, SAVED_SPEECH_CONTENTION_RELEASES
            new_pins = QUIET_BACKGROUND_RELEASES
            required = allowed = QUIET_BACKGROUND_SOURCES
        elif version == SAVED_SPEECH_CONTENTION_BUILD:
            old_version, old_pins = SAVED_SPEECH_FOLLOW_UP_BUILD, SAVED_SPEECH_FOLLOW_UP_RELEASES
            new_pins = SAVED_SPEECH_CONTENTION_RELEASES
            required = allowed = SAVED_SPEECH_CONTENTION_SOURCES
        elif version == SAVED_SPEECH_FOLLOW_UP_BUILD:
            old_version, old_pins = SAVED_SPEECH_BUILD, SAVED_SPEECH_RELEASES
            new_pins = SAVED_SPEECH_FOLLOW_UP_RELEASES
            required = allowed = SAVED_SPEECH_FOLLOW_UP_SOURCES
        elif version == SAVED_SPEECH_BUILD:
            old_version, old_pins = AUDIO_REVIEW_SCHEDULING_BUILD, AUDIO_REVIEW_SCHEDULING_RELEASES
            new_pins = SAVED_SPEECH_RELEASES
            required = allowed = SAVED_SPEECH_SOURCES
        elif version == AUDIO_REVIEW_SCHEDULING_BUILD:
            old_version, old_pins = TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_RELEASES
            new_pins = AUDIO_REVIEW_SCHEDULING_RELEASES
            required = allowed = AUDIO_REVIEW_SCHEDULING_SOURCES
        elif version == TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD:
            old_version, old_pins = TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_RELEASES
            new_pins = TRANSCRIPT_QUALITY_FOLLOW_UP_RELEASES
            required = allowed = TRANSCRIPT_QUALITY_FOLLOW_UP_SOURCES
        elif version == TRANSCRIPT_QUALITY_BUILD:
            old_version, old_pins, new_pins = AUDIO_REFINEMENT_BUILD, AUDIO_REFINEMENT_RELEASES, TRANSCRIPT_QUALITY_RELEASES
            required = allowed = TRANSCRIPT_QUALITY_SOURCES
        elif version == AUDIO_REFINEMENT_BUILD:
            old_version, old_pins, new_pins = STORAGE_BUILD, STORAGE_RELEASES, AUDIO_REFINEMENT_RELEASES
            required = allowed = AUDIO_REFINEMENT_SOURCES
        elif version == STORAGE_BUILD:
            old_version, old_pins, new_pins = METADATA_BUILD, METADATA_RELEASES, STORAGE_RELEASES
            required = allowed = STORAGE_SOURCES
        elif version == METADATA_BUILD:
            old_version, old_pins, new_pins = READER_SCROLL_FOLLOW_UP_BUILD, READER_SCROLL_RELEASES, METADATA_RELEASES
            required = allowed = METADATA_SOURCES
        elif version == READER_SCROLL_FOLLOW_UP_BUILD:
            old_version, old_pins, new_pins = READER_SCROLL_BUILD, READER_SCROLL_RELEASES, READER_SCROLL_RELEASES
            required = allowed = READER_SCROLL_FOLLOW_UP_SOURCES
        elif version == READER_SCROLL_BUILD:
            old_version, old_pins, new_pins = LIVE_RECOVERY_FOLLOW_UP_BUILD, LIVE_RECOVERY_RELEASES, READER_SCROLL_RELEASES
            required = allowed = READER_SCROLL_SOURCES
        elif version in LIVE_RECOVERY_BUILDS:
            old_version, old_pins, new_pins = CONVERSATION_OVERLAP_BUILD, CONVERSATION_OVERLAP_RELEASES, LIVE_RECOVERY_RELEASES
            required = allowed = LIVE_RECOVERY_SOURCES
        elif version == CONVERSATION_OVERLAP_BUILD:
            old_version, old_pins, new_pins = LIVE_REPAIR_BUILD, LIVE_REPAIR_RELEASES, CONVERSATION_OVERLAP_RELEASES
            required = allowed = CONVERSATION_OVERLAP_SOURCES
        else:
            old_version, old_pins, new_pins = "2612.9.1", COVERAGE_RELEASES, LIVE_REPAIR_RELEASES
            required, allowed = LIVE_REPAIR_REQUIRED, LIVE_REPAIR_SOURCES
        pinned = (older == old_version and predecessor == old_pins[older] and candidate == new_pins.get(version)
                  and receipt.get("compatiblePredecessorBuild") == older
                  and receipt.get("packagingMethod") == LIVE_REPAIR_PACKAGING
                  and re.fullmatch(r"[a-f0-9]{64}", str(receipt.get("cleanBuildReceiptSHA256")))
                  and isinstance(sources, list) and all(isinstance(path, str) for path in sources)
                  and sources == sorted(set(sources)) and required <= set(sources) <= allowed
                  and isinstance(worker, dict) and receipt.get("predecessorWorkerManifestSHA256")
                  == worker.get("manifestSHA256") == "0ebd0b2fac1457afd40de7de3ea2a8ad304b2d42c2cb11f4be82b9cd8b9ecfcb"
                  and isinstance(preview, dict) and preview.get("defaultEnabled") is True
                  and preview.get("explicitCPUChoicePreserved") is True)
        if version in (*LIVE_RECOVERY_BUILDS, *READER_SCROLL_BUILDS, METADATA_BUILD, STORAGE_BUILD,
                       AUDIO_REFINEMENT_BUILD, TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD,
                       AUDIO_REVIEW_SCHEDULING_BUILD, SAVED_SPEECH_BUILD, SAVED_SPEECH_FOLLOW_UP_BUILD,
                       SAVED_SPEECH_CONTENTION_BUILD, QUIET_BACKGROUND_BUILD,
                       SMALLER_SCREENSHOTS_BUILD):
            hashes = receipt.get("changedProductionSourceSHA256")
            if version == SMALLER_SCREENSHOTS_BUILD:
                signing_pins = SMALLER_SCREENSHOTS_SIGNING_RECEIPTS
            elif version == QUIET_BACKGROUND_BUILD:
                signing_pins = QUIET_BACKGROUND_SIGNING_RECEIPTS
            elif version == SAVED_SPEECH_CONTENTION_BUILD:
                signing_pins = SAVED_SPEECH_CONTENTION_SIGNING_RECEIPTS
            elif version == SAVED_SPEECH_FOLLOW_UP_BUILD:
                signing_pins = SAVED_SPEECH_FOLLOW_UP_SIGNING_RECEIPTS
            elif version == SAVED_SPEECH_BUILD:
                signing_pins = SAVED_SPEECH_SIGNING_RECEIPTS
            elif version == AUDIO_REVIEW_SCHEDULING_BUILD:
                signing_pins = AUDIO_REVIEW_SCHEDULING_SIGNING_RECEIPTS
            elif version == TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD:
                signing_pins = TRANSCRIPT_QUALITY_FOLLOW_UP_SIGNING_RECEIPTS
            elif version == TRANSCRIPT_QUALITY_BUILD:
                signing_pins = TRANSCRIPT_QUALITY_SIGNING_RECEIPTS
            elif version == AUDIO_REFINEMENT_BUILD:
                signing_pins = AUDIO_REFINEMENT_SIGNING_RECEIPTS
            elif version == STORAGE_BUILD:
                signing_pins = STORAGE_SIGNING_RECEIPTS
            elif version == METADATA_BUILD:
                signing_pins = METADATA_SIGNING_RECEIPTS
            elif version in READER_SCROLL_BUILDS:
                signing_pins = READER_SCROLL_SIGNING_RECEIPTS
            else:
                signing_pins = LIVE_RECOVERY_SIGNING_RECEIPTS
            pinned = (pinned and sha(receipt_bytes) == signing_pins.get(version)
                      and isinstance(hashes, dict) and set(hashes) == required
                      and all(isinstance(h, str) and re.fullmatch(r"[a-f0-9]{64}", h) for h in hashes.values()))
        if version in (AUDIO_REFINEMENT_BUILD, TRANSCRIPT_QUALITY_BUILD, TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD,
                       AUDIO_REVIEW_SCHEDULING_BUILD, SAVED_SPEECH_BUILD, SAVED_SPEECH_FOLLOW_UP_BUILD,
                       SAVED_SPEECH_CONTENTION_BUILD, QUIET_BACKGROUND_BUILD,
                       SMALLER_SCREENSHOTS_BUILD):
            if version == SMALLER_SCREENSHOTS_BUILD:
                base_field, base_source = "smallerScreenshotsBaseSource", QUIET_BACKGROUND_COMMIT
            elif version == QUIET_BACKGROUND_BUILD:
                base_field, base_source = "quietBackgroundBaseSource", SAVED_SPEECH_CONTENTION_COMMIT
            elif version == SAVED_SPEECH_CONTENTION_BUILD:
                base_field, base_source = "savedSpeechContentionBaseSource", SAVED_SPEECH_FOLLOW_UP_COMMIT
            elif version == SAVED_SPEECH_FOLLOW_UP_BUILD:
                base_field, base_source = "savedSpeechFollowUpBaseSource", SAVED_SPEECH_COMMIT
            elif version == SAVED_SPEECH_BUILD:
                base_field, base_source = "savedSpeechBaseSource", AUDIO_REVIEW_SCHEDULING_COMMIT
            elif version == AUDIO_REVIEW_SCHEDULING_BUILD:
                base_field, base_source = "audioReviewSchedulingBaseSource", TRANSCRIPT_QUALITY_FOLLOW_UP_COMMIT
            elif version == TRANSCRIPT_QUALITY_FOLLOW_UP_BUILD:
                base_field, base_source = "transcriptQualityFollowUpBaseSource", TRANSCRIPT_QUALITY_COMMIT
            elif version == TRANSCRIPT_QUALITY_BUILD:
                base_field, base_source = "transcriptQualityBaseSource", AUDIO_REFINEMENT_COMMIT
            else:
                base_field, base_source = "audioRefinementBaseSource", STORAGE_COMMIT
            pinned = (pinned and receipt.get(base_field) == base_source
                      and isinstance(candidate[0], str) and re.fullmatch(r"[a-f0-9]{40}", candidate[0])
                      and all(isinstance(h, str) and re.fullmatch(r"[a-f0-9]{64}", h) for h in candidate[1:]))
        elif version == STORAGE_BUILD:
            pinned = (pinned and receipt.get("storageBaseSource") == STORAGE_BASE
                      and all(isinstance(h, str) and re.fullmatch(r"[a-f0-9]{64}", h) for h in candidate[1:]))
        elif version == METADATA_BUILD:
            pinned = pinned and receipt.get("metadataBaseSource") == METADATA_BASE
        if version == LIVE_RECOVERY_FOLLOW_UP_BUILD:
            follow_up_sources = receipt.get("followUpChangedProductionSources")
            pinned = (pinned and receipt.get("followUpBaseSource") == LIVE_RECOVERY_FIRST_RELEASE_SOURCE
                      and isinstance(follow_up_sources, list) and follow_up_sources
                      and all(isinstance(path, str) and path in LIVE_RECOVERY_SOURCES for path in follow_up_sources)
                      and follow_up_sources == sorted(set(follow_up_sources)))
    elif version in COVERAGE_RELEASES:
        sources = receipt.get("changedProductionSources")
        preview = receipt.get("optionalLivePreview")
        worker = receipt.get("worker")
        pinned = (older == "2612.8.2" and predecessor == LATENCY_RELEASES[older] and candidate == COVERAGE_RELEASES[version]
                  and receipt.get("compatiblePredecessorBuild") == older
                  and receipt.get("packagingMethod") == "clean_optimised_swiftpm_build"
                  and isinstance(sources, list) and all(isinstance(path, str) for path in sources)
                  and sources == sorted(set(sources)) and COVERAGE_DECODING <= set(sources) <= COVERAGE_SOURCES
                  and isinstance(worker, dict) and receipt.get("predecessorWorkerManifestSHA256")
                  == worker.get("manifestSHA256") == "0ebd0b2fac1457afd40de7de3ea2a8ad304b2d42c2cb11f4be82b9cd8b9ecfcb"
                  and isinstance(preview, dict) and preview.get("defaultEnabled") is True
                  and preview.get("explicitCPUChoicePreserved") is True)
    elif version in LATENCY_RELEASES:
        preview = receipt.get("optionalLivePreview")
        readers = receipt.get("changedOverlapReaderSources")
        pinned = (older == "2612.8.1" and predecessor == WORKER_RELEASES[older] and candidate == LATENCY_RELEASES[version]
                  and receipt.get("compatiblePredecessorBuild") == older
                  and receipt.get("packagingMethod") == "clean_optimised_swiftpm_build"
                  and receipt.get("liveSchedulerSource") == LIVE_SCHEDULER_SOURCE
                  and isinstance(readers, list) and bool(readers) and all(
                      isinstance(path, str) and path in OVERLAP_READERS for path in readers)
                  and isinstance(preview, dict) and preview.get("defaultEnabled") is True
                  and preview.get("explicitCPUChoicePreserved") is True)
    elif version in WORKER_RELEASES:
        pinned = (older == "2612.7.3" and candidate == WORKER_RELEASES[version] and
                  predecessor == INTEGRATED_RELEASES[older] and
                  receipt.get("completeUnsignedMachOMatches") is True and
                  receipt.get("packagingMethod") == "worker_resource_update_from_signed_application")
    else:
        pinned = (older == "2611.13.2" and ((version == "2612.7.1" and candidate[0] == READER)
                                            or candidate == INTEGRATED_RELEASES.get(version)))
    require(receipt.get("retainedCandidate") is True and receipt.get("installed") is False
            and pinned
            and receipt.get("developerIDTeam") == TEAM and receipt.get("matchesInstalledDesignatedRequirement") is True
            and receipt.get("signedEntitlementsMatchSource") is True and receipt.get("sameMachineCodeAfterPackaging") is True,
            "This installer requires a verified, pinned Retrace release pair")
    return receipt


def verify_bundle(app, receipt, candidate):
    info_file = app / "Contents/Info.plist"
    executable = app / "Contents/MacOS/Retrace"
    require(app.is_dir() and app.resolve(strict=True) == app and info_file.resolve(strict=True) == info_file
            and executable.resolve(strict=True) == executable, "Unexpected application bundle path")
    info = plistlib.loads(info_file.read_bytes())
    if candidate:
        expected = (receipt["localBuildVersion"], receipt["sourceCommit"],
                    receipt["candidateInfoPlistSHA256"], receipt["packagedBinarySHA256"])
    else:
        source = BASELINE if receipt["installedBuildAtPreparation"] == "2611.13.2" else receipt["installedSourceAtPreparation"]
        expected = (receipt["installedBuildAtPreparation"], source,
                    receipt["installedInfoPlistAtPreparationSHA256"], receipt["installedExecutableAtPreparationSHA256"])
    require(info.get("CFBundleIdentifier") == "io.retrace.app" and info.get("CFBundleVersion") == expected[0]
            and info.get("RetraceSourceCommit") == info.get("RetraceBuildGitRevision") == expected[1]
            and digest(info_file) == expected[2] and digest(executable) == expected[3], "Application differs from the signed release")
    if candidate and expected[0] == VERIFIED_TRANSCRIPTION_BUILD:
        library = app / "Contents/lib" / VERIFIED_TRANSCRIPTION_WHISPER_LIBRARY
        require(library.is_file() and library.resolve() == library
                and digest(library) == receipt["packagedWhisperLibrarySHA256"],
                "The packaged Whisper library differs from the verified transcription signing receipt")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", app)
    identifier, team, authority, hardened = signature(app)
    require(identifier == "io.retrace.app" and team == TEAM and hardened and authority
            and authority.startswith("Developer ID Application: "), "Unexpected application signature")
    st = app.stat()
    return st.st_dev, st.st_ino


def prepare(installed, candidate, receipt_file, recovery, free_bytes=lambda path: shutil.disk_usage(path).free):
    receipt_bytes = receipt_file.read_bytes()
    receipt = verify_receipt(receipt_bytes)
    verify_bundle(installed, receipt, False)
    verify_bundle(candidate, receipt, True)
    require(designated_requirement(installed) == designated_requirement(candidate), "Signing requirements differ")
    require(not os.path.lexists(recovery), "Recovery directory exists; use status to inspect it")
    require(installed.stat().st_dev == recovery.parent.stat().st_dev, "Recovery must be on the installed application's volume")
    size = sum(p.lstat().st_size for p in candidate.rglob("*"))
    require(free_bytes(recovery.parent) >= RESERVE + size, "Preparing this update would use the 20 GiB recording reserve")
    with tempfile.TemporaryDirectory(prefix=".retrace-update-", dir=recovery.parent) as tmp:
        stage = Path(tmp)
        check_exchange_support(stage)
        alternate = stage / "Alternate.app"
        run("/usr/bin/ditto", candidate, alternate)
        verify_bundle(alternate, receipt, True)
        with (stage / "receipt.json").open("xb") as fh:
            fh.write(receipt_bytes)
            fh.flush()
            os.fsync(fh.fileno())
        require(free_bytes(recovery.parent) >= RESERVE, "Recording reserve changed during preparation")
        rename_exclusive(stage, recovery)


def check_writer_inventory(inventory, library):
    root = str(library) + "/"
    descriptor = access = None
    for line in inventory.splitlines():
        if line.startswith("f"):
            descriptor, access = line[1:], None
        elif line.startswith("a"):
            access = line[1:]
        elif line.startswith("n"):
            name = line[1:]
            if descriptor != "cwd" and name != root + "retrace.db-shm" and (name == str(library) or name.startswith(root)):
                require(access == "r", "Another process still has a writable recording-library handle")


def quiescent(library):
    processes = subprocess.run(["/usr/bin/pgrep", "-x", "Retrace"], capture_output=True, timeout=10)
    require(processes.returncode == 1, "Quit Retrace normally before the app swap")
    handles = subprocess.run(["/usr/sbin/lsof", "-nP", "-F", "pfan"], capture_output=True, timeout=20)
    require(handles.returncode == 0, "Could not check recording-library writers")
    check_writer_inventory(handles.stdout.decode(errors="replace"), library)


def database_metadata(library):
    require(library.is_dir() and library.resolve(strict=True) == library, "Unexpected recording library path")
    data = {}
    for name in DATABASE_FILES:
        try:
            st = (library / name).lstat()
        except FileNotFoundError:
            continue
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1, "Unexpected database file type")
        data[name] = (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
    require("retrace.db" in data, "The recording library is absent")
    return data


def database_privacy_check(path, companion=False):
    """Read only categorical prerequisites. An immutable SQLite handle ignores any WAL."""
    require(path.resolve(strict=True) == path, "Unexpected privacy database path")
    for suffix in ("", "-wal", "-shm", "-journal"):
        sidecar = Path(str(path) + suffix)
        if os.path.lexists(sidecar):
            info = sidecar.lstat()
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "Unexpected privacy database sidecar")
    wal, journal = Path(str(path) + "-wal"), Path(str(path) + "-journal")
    require(path.stat().st_size >= 100, "The rollback database does not contain a complete SQLite header")
    pending_wal = wal.exists() and wal.stat().st_size > 0
    pending_journal = journal.exists() and journal.stat().st_size > 0
    # With an existing WAL, read its current committed snapshot. Without its shared-memory index
    # SQLite could create one in the user's library. Leave that case to the current app to close.
    require(not pending_wal or Path(str(path) + "-shm").is_file(),
            "The database WAL has no shared-memory index. Let the current Retrace finish recovery before rollback")
    opts = "mode=ro" if pending_wal or pending_journal else "mode=ro&immutable=1"
    try:
        with closing(sqlite3.connect(path.as_uri() + "?" + opts, uri=True, timeout=2)) as db:
            db.execute("PRAGMA query_only=ON")
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("BEGIN")

            def table(name):
                row = db.execute("SELECT type FROM sqlite_master WHERE name=?", (name,)).fetchone()
                require(row is None or row == ("table",), "Unexpected privacy metadata schema")
                return row is not None

            if companion:
                require(table("jobs"), "The companion queue cannot be verified for rollback")
                incompatible = db.execute("""
                    SELECT 1 FROM jobs WHERE active=1 AND kind='speaker' AND (
                        COALESCE(json_extract(CAST(request AS TEXT),'$.processingStage'),'quality') != 'quality'
                        OR COALESCE(json_extract(CAST(request AS TEXT),'$.speaker.source'),'microphone') != 'microphone'
                    ) LIMIT 1
                """).fetchone()
                require(incompatible is None, "The current Retrace must finish its new-format companion jobs before rollback")
            else:
                if table("retrace_audio_privacy_interval"):
                    protected = db.execute("""
                        SELECT 1 FROM retrace_audio_privacy_interval WHERE state IS NOT 'cancelled' LIMIT 1
                    """).fetchone()
                    require(protected is None, "The November app cannot honour this saved audio privacy hold or erasure")
                if table("retrace_verified_blank"):
                    pending = db.execute("SELECT 1 FROM retrace_verified_blank WHERE staging_allocated IS NULL LIMIT 1").fetchone()
                    require(pending is None, "The current Retrace must finish publishing verified blank audio before rollback")
    except sqlite3.Error as exc:
        raise ValueError("Could not verify rollback metadata read-only. Keep the current Retrace installed") from exc


def verify_november_rollback(library):
    database_privacy_check(library / "retrace.db")
    catalog = library / "context/companion/delivery/delivery.db"
    require(catalog.resolve() == catalog, "Unexpected companion catalogue path")
    if os.path.lexists(catalog):
        database_privacy_check(catalog, companion=True)
    for relative in (".retrace-blank-staging", "context/companion/execution-routing/assignments"):
        folder = library / relative
        require(folder.resolve() == folder, "Unexpected rollback work directory")
        if folder.exists():
            require(folder.is_dir(), "Unexpected rollback work directory")
            with os.scandir(folder) as entries:
                require(next(entries, None) is None,
                        "The current Retrace has unfinished audio storage or companion execution work")


def installed_candidate(installed, alternate, receipt):
    info_hash = digest(installed / "Contents/Info.plist")
    require(info_hash in (receipt["candidateInfoPlistSHA256"], receipt["installedInfoPlistAtPreparationSHA256"]),
            "Installed app has changed; refusing to replace it")
    candidate = info_hash == receipt["candidateInfoPlistSHA256"]
    current = verify_bundle(installed, receipt, candidate)
    other = verify_bundle(alternate, receipt, not candidate)
    require(designated_requirement(installed) == designated_requirement(alternate), "Signing requirements differ")
    return candidate, current, other


def exchange(installed, alternate):
    swap = ctypes.CDLL(None, use_errno=True).renamex_np
    swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    swap.restype = ctypes.c_int
    if swap(os.fsencode(installed), os.fsencode(alternate), 2) != 0:  # Darwin RENAME_SWAP
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def check_exchange_support(directory):
    with tempfile.TemporaryDirectory(dir=directory) as scratch:
        left, right = Path(scratch) / "left", Path(scratch) / "right"
        left.mkdir()
        right.mkdir()
        old_inode = left.stat().st_ino
        try:
            exchange(left, right)
        except OSError as error:
            if error.errno == errno.ENOTSUP:
                raise ValueError("The recovery volume does not support atomic app exchange") from error
            raise
        require(right.stat().st_ino == old_inode, "The recovery volume could not exchange directories atomically")


def change(mode, installed, recovery, library, guard=quiescent):
    require(not recovery.is_symlink() and recovery.is_dir() and recovery.stat().st_uid == os.geteuid()
            and recovery.stat().st_mode & 0o077 == 0, "Invalid private recovery directory")
    alternate = recovery / "Alternate.app"
    # Also serialises repeated invocations after a crash. The signed pair is the authoritative state.
    fd = os.open(recovery, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        receipt = read_receipt(recovery / "receipt.json")
        current, before_app, before_other = installed_candidate(installed, alternate, receipt)
        wanted = mode == "install"
        if mode == "status" or current == wanted:
            return {"readerInstalled": current, "changed": False}
        guard(library)
        before_db = database_metadata(library)
        check_legacy = not wanted and receipt["installedBuildAtPreparation"] == "2611.13.2"
        if not wanted:
            if check_legacy:
                verify_november_rollback(library)
            guard(library)
            require(database_metadata(library) == before_db, "Recording-library state changed during rollback checks")
        require((installed.stat().st_dev, installed.stat().st_ino) == before_app
                and (alternate.stat().st_dev, alternate.stat().st_ino) == before_other, "An app was replaced during preflight")
        exchange(installed, alternate)
        # A crash here leaves the full previous app at Alternate.app. A retry first verifies both bundles.
        try:
            actual, after_app, after_other = installed_candidate(installed, alternate, receipt)
            require(actual == wanted and (after_app, after_other) == (before_other, before_app), "Inspect both applications after swap")
            require(database_metadata(library) == before_db, "Database changed during app swap; verify writer ownership before launch")
            if not wanted:
                if check_legacy:
                    verify_november_rollback(library)
                guard(library)
        except Exception:
            # Rollback failures must leave the privacy-aware reader in place.
            # Restore a failed install only while stopped and with an unchanged
            # library. Otherwise leave the signed pair for explicit inspection.
            if wanted:
                if receipt["localBuildVersion"] not in (SAVED_SPEECH_BUILD, SAVED_SPEECH_FOLLOW_UP_BUILD,
                                                        SAVED_SPEECH_CONTENTION_BUILD, QUIET_BACKGROUND_BUILD,
                                                        SMALLER_SCREENSHOTS_BUILD, VERIFIED_TRANSCRIPTION_BUILD):
                    raise
                require(verify_bundle(alternate, receipt, False) == before_app, "Recovery application changed")
                guard(library)
                require(database_metadata(library) == before_db, "Library changed. Inspect both apps before recovery")
            if (installed.stat().st_dev, installed.stat().st_ino) == before_other and (
                    alternate.stat().st_dev, alternate.stat().st_ino) == before_app:
                exchange(installed, alternate)
            raise
        return {"readerInstalled": actual, "changed": True, "originalAtAlternate": actual, "databaseMetadataUnchanged": True}
    finally:
        os.close(fd)


def rehearse(installed, candidate, receipt_file, parent, free_bytes=lambda path: shutil.disk_usage(path).free):
    """Exercise the exact signed app pair on authored history on APFS, without launching either."""
    receipt = read_receipt(receipt_file)
    original = verify_bundle(installed, receipt, False)
    parent = parent.resolve(strict=True)
    device = run("/bin/df", "-P", parent).splitlines()[-1].split()[0]
    fs = plistlib.loads(run("/usr/sbin/diskutil", "info", "-plist", device, raw=True))
    require(fs.get("FilesystemType") == "apfs", "The signed rollback rehearsal requires an APFS fixture")
    required_bytes = sum(p.lstat().st_size for p in installed.rglob("*")) + sum(p.lstat().st_size for p in candidate.rglob("*"))
    require(free_bytes(parent) >= RESERVE + required_bytes, "The rehearsal would use the recording reserve")
    with tempfile.TemporaryDirectory(prefix="retrace-signed-rehearsal-", dir=parent) as scratch:
        root = Path(scratch)
        app, recovery, library = root / "Retrace.app", root / "Recovery", root / "Authored Library"
        library.mkdir(mode=0o700)
        run("/usr/bin/ditto", installed, app)
        fixture_old = verify_bundle(app, receipt, False)
        db = library / "retrace.db"
        def sql(statement):
            with closing(sqlite3.connect(db)) as connection:
                with connection:
                    return connection.execute(statement).fetchall()
        sql("CREATE TABLE authored_recordings(id INTEGER PRIMARY KEY)")
        sql("INSERT INTO authored_recordings VALUES(37)")
        sql("CREATE TABLE retrace_audio_privacy_interval(state TEXT)")
        def fixture_scope(path):
            require(path == library and path.resolve(strict=True).parent == root, "Unexpected fixture process scope")
        def checked_swap(mode):
            before = database_metadata(library)
            try:
                return change(mode, app, recovery, library, fixture_scope)
            finally:
                require(before == database_metadata(library), "The app swap changed the authored store")
        prepare(app, candidate, receipt_file, recovery, free_bytes)
        require(checked_swap("install")["changed"], "The rehearsal did not install the candidate")
        require(not checked_swap("install")["changed"], "A repeated install changed the candidate")
        def require_privacy_refusal():
            try:
                checked_swap("rollback")
            except ValueError as error:
                if "cannot honour" not in str(error):
                    raise
            else:
                raise ValueError("A private recording interval was exposed during rehearsal")
            require(checked_swap("status")["readerInstalled"], "A refused rollback replaced the candidate")
        legacy = receipt["installedBuildAtPreparation"] == "2611.13.2"
        if legacy:
            sql("INSERT INTO retrace_audio_privacy_interval VALUES('held')")
            require_privacy_refusal()
            sql("UPDATE retrace_audio_privacy_interval SET state='cancelled'")
            require(checked_swap("rollback")["changed"] and verify_bundle(app, receipt, False) == fixture_old,
                    "The exact November app was not restored")
            require(checked_swap("install")["changed"], "The signed candidate did not reinstall")
            sql("INSERT INTO retrace_audio_privacy_interval VALUES('deleted_interval')")
            require_privacy_refusal()
            privacy = {"heldAndErasedIntervalsPreventedRollback": True, "cancelledHoldAllowedRollback": True}
        else:
            for state in ("held", "deleted_interval"):
                with closing(sqlite3.connect(db)) as handle:
                    with handle:
                        handle.execute("INSERT INTO retrace_audio_privacy_interval VALUES(?)", (state,))
                states = sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid")
                require(checked_swap("rollback")["changed"] and verify_bundle(app, receipt, False) == fixture_old,
                        "The original signed privacy-aware app was not restored")
                require(sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid") == states,
                        "The compatible rollback changed a private interval")
                require(checked_swap("install")["changed"] and
                        sql("SELECT state FROM retrace_audio_privacy_interval ORDER BY rowid") == states,
                        "Reinstalling the compatible update changed a private interval")
            privacy = {"heldAndErasedIntervalsPreservedThroughCompatibleRollback": True}
        require(sql("SELECT id FROM authored_recordings") == [(37,)], "The neighbouring fixture history changed")
    require(verify_bundle(installed, receipt, False) == original, "The installed source app changed during rehearsal")
    return {"localBuildVersion": receipt["localBuildVersion"], "sourceCommit": receipt["sourceCommit"],
            "packagedBinarySHA256": receipt["packagedBinarySHA256"], "fixtureFilesystem": "APFS",
            "privateSignedSwapAndRollback": True, **privacy, "authoredHistoryPreserved": True,
            "actualAppStoppedOrInstalled": False, "actualRecordingLibraryOpened": False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["rehearse", "prepare", "status", "install", "rollback"])
    parser.add_argument("--recovery", type=Path, help="A direct child of Retrace Candidates on this Mac")
    parser.add_argument("--candidate", type=Path, help="Verified staged Retrace.app for rehearsal or preparation")
    parser.add_argument("--receipt", type=Path, help="Local candidate signing receipt for rehearsal or preparation")
    args = parser.parse_args()
    if args.mode == "rehearse":
        require(args.recovery is None and args.candidate is not None and args.receipt is not None,
                "Supply the signed candidate and its receipt for a private rehearsal")
        print(json.dumps(rehearse(INSTALLED, args.candidate.resolve(strict=True), args.receipt, Path("/private/tmp"))))
        return
    require(args.recovery is not None, "Supply the recovery directory")
    recovery = args.recovery.absolute()
    require(recovery.parent == RECOVERY_ROOT.resolve(strict=True) and recovery.name not in (".", "..")
            and not recovery.is_symlink(), "Unexpected recovery destination")
    if args.mode == "prepare":
        require(args.candidate is not None and args.receipt is not None, "Supply the staged app and its verification receipt")
        prepare(INSTALLED, args.candidate.resolve(strict=True), args.receipt, recovery)
        print(json.dumps({"prepared": True, "readerInstalled": False}))
    else:
        require(not args.candidate and not args.receipt, "Use candidate inputs only during preparation")
        if args.mode != "status":
            prefs = plistlib.loads(run("/usr/bin/defaults", "export", "io.retrace.app", "-", raw=True))
            require(Path(prefs.get("customRetraceDBLocation", str(LIBRARY))).expanduser().resolve() == LIBRARY,
                    "The configured recording library has changed")
        print(json.dumps(change(args.mode, INSTALLED, recovery, LIBRARY)))


if __name__ == "__main__":
    main()
