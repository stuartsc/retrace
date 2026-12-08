"""Package the December speaker-timing fix using the exact signed native .3 application."""

import datetime
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import tempfile

from install_live_reader import (
    INSTALLED, INTEGRATED_RELEASES, RECOVERY_ROOT, RESERVE, read_receipt, verify_bundle,
)
from verify_signed_bundle import (
    PREVIEW_MODEL_BYTES, PREVIEW_MODEL_SHA256, SIGN, designated_requirement, digest, entitlements,
    manifest_hash, package_workers, rename_exclusive, require, run, sha, sign, signature, text_hash,
    tracked_bytes, tree,
)


BASE_BUILD = "2612.7.3"
BUILD = "2612.8.1"
SOURCE = "0e3f67699b14a1057de0a61bd4ff389f111fcd78"
RECEIPT_COMMIT = "4b00d6c2bfeb655498b9ed9290f87008edf3fa1b"
RECEIPT_PATH = "docs/fixtures/release-validation/integrated-live-2612.7.3-signing.json"
PREDECESSOR = RECOVERY_ROOT / "2026-12-07-integrated-live-2612.7.3"
DESTINATION = RECOVERY_ROOT / "2026-12-08-diarizer-padding-2612.8.1"
MODULE = "audio_worker/outlook_backend.py"
WORKER = "Contents/Resources/AudioWorker/"
PLIST = "Contents/Info.plist"
EXECUTABLE = "Contents/MacOS/Retrace"
SEAL = "Contents/_CodeSignature/CodeResources"


def check_source_changes(names):
    """Everything outside the single worker module and the named unshipped material fails closed."""
    allowed = {
        "scripts/" + MODULE, "scripts/audio_worker/tests/test_backend_contract.py",
        "scripts/release_validation/install_live_reader.py", "scripts/release_validation/stage_companion.py",
        "scripts/release_validation/test_companion_release.py", "scripts/release_validation/test_install_live_reader.py",
        "CHANGELOG.md", "README.md", "scripts/speech_accuracy/public_speaker_check.md",
    }
    require("scripts/" + MODULE in names and all(
        path in allowed or re.fullmatch(r"docs/[\w-]+\.md|docs/fixtures/release-validation/[\w.-]+\.json", path)
        for path in names), "The source change set contains another product or build input")


def check_payload_changes(before, after):
    changed = sorted(name for name in before.keys() | after.keys() if before.get(name) != after.get(name))
    require(before.keys() == after.keys() and set(changed) == {
        EXECUTABLE, PLIST, SEAL, WORKER + "manifest.json", WORKER + MODULE,
    }, "Unexpected signed bundle payload change")
    return changed


def unsigned_hash(executable, scratch, name):
    copy = scratch / name
    shutil.copy2(executable, copy)
    run(SIGN, "--remove-signature", copy)
    return digest(copy)


def package():
    repo = Path(__file__).resolve().parents[2]
    source_before, old_binary, old_plist = INTEGRATED_RELEASES[BASE_BUILD]
    run("/usr/bin/git", "-C", repo, "merge-base", "--is-ancestor", source_before, SOURCE)
    names = run("/usr/bin/git", "-C", repo, "diff", "--no-renames", "--name-only", "-z",
                source_before, SOURCE, raw=True).decode().rstrip("\0").split("\0")
    check_source_changes(names)
    frozen = tracked_bytes(repo, RECEIPT_COMMIT, RECEIPT_PATH)
    receipt_path = PREDECESSOR / "signing.json"
    require(receipt_path.read_bytes() == frozen, "The retained November-to-December signing receipt changed")
    previous = read_receipt(receipt_path)
    baseline = PREDECESSOR / "Retrace.app"
    require(previous["localBuildVersion"] == BASE_BUILD and previous["sourceCommit"] == source_before,
            "Unexpected signed source app")
    original_id = verify_bundle(INSTALLED, previous, True)
    verify_bundle(baseline, previous, True)
    before = tree(baseline)
    require(before == tree(INSTALLED), "The retained and installed apps differ")
    require(DESTINATION.parent.resolve(strict=True) == DESTINATION.parent and not os.path.lexists(DESTINATION),
            "The private stage already exists or the destination ancestry changed")
    require(shutil.disk_usage(DESTINATION.parent).free >= RESERVE + sum(p.lstat().st_size for p in baseline.rglob("*")),
            "Packaging would use the recording reserve")
    with tempfile.TemporaryDirectory(prefix=".retrace-worker-package-", dir=DESTINATION.parent) as tmp:
        scratch = Path(tmp)
        stage = scratch / "publish"
        stage.mkdir(mode=0o700)
        app = stage / "Retrace.app"
        run("/usr/bin/ditto", baseline, app)
        details = plistlib.loads((app / PLIST).read_bytes())
        details.update(CFBundleVersion=BUILD, RetraceBuildGitRevision=SOURCE, RetraceSourceCommit=SOURCE)
        (app / PLIST).write_bytes(plistlib.dumps(details, sort_keys=False))
        worker_dir = app / WORKER
        old_manifest = json.loads((worker_dir / "manifest.json").read_bytes())
        require(manifest_hash(old_manifest) == previous["worker"]["manifestSHA256"] and
                old_manifest[MODULE] == sha(tracked_bytes(repo, source_before, "scripts/" + MODULE)),
                "The base worker differs from its signing receipt")
        worker_dir.rename(scratch / "previous-worker")
        worker_receipt = package_workers(repo, SOURCE, app)
        workers = json.loads((worker_dir / "manifest.json").read_bytes())
        require(workers.keys() == old_manifest.keys() and
                [name for name in workers if workers[name] != old_manifest[name]] == [MODULE],
                "Expected exactly one updated worker source")
        identifier, team, identity, hardened = signature(baseline)
        permissions = plistlib.loads(tracked_bytes(repo, SOURCE, "UI/Retrace.entitlements"))
        require(permissions == entitlements(baseline) and hardened, "Baseline entitlements differ from source")
        sign(app, identity, identifier, permissions, scratch)
        run(SIGN, "--verify", "--deep", "--strict", "--all-architectures", app)
        require(signature(app) == signature(baseline) and designated_requirement(app) == designated_requirement(baseline),
                "Signed identity changed")
        require(run("/usr/bin/lipo", "-archs", app / EXECUTABLE) == "arm64", "Unexpected native architecture")
        native = unsigned_hash(app / EXECUTABLE, scratch, "new-mach-o")
        require(native == unsigned_hash(baseline / EXECUTABLE, scratch, "old-mach-o"),
                "The complete unsigned Mach-O differs from the installed .3 executable")
        text = text_hash(app / EXECUTABLE)
        require(text == previous["arm64TextSectionSHA256"] == text_hash(baseline / EXECUTABLE), "Native code changed")
        after = tree(app)
        changed = check_payload_changes(before, after)
        same = {k: v for k, v in before.items() if k not in changed}
        model = app / "Contents/Resources/LivePreview"
        require((model / "ggml-tiny.bin").stat().st_size == PREVIEW_MODEL_BYTES and
                digest(model / "ggml-tiny.bin") == previous["optionalLivePreview"]["modelSHA256"] == PREVIEW_MODEL_SHA256 and
                digest(model / "LICENSE") == previous["optionalLivePreview"]["licenseSHA256"], "Sealed preview model changed")
        require(verify_bundle(INSTALLED, previous, True) == original_id, "The installed source app changed during packaging")
        release = {
            "schemaVersion": 1, "observedUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
            "localBuildVersion": BUILD, "sourceCommit": SOURCE, "nativeSourceCommit": source_before,
            "packagingMethod": "worker_resource_update_from_signed_application", "nativeRebuilt": False,
            "installedBuildAtPreparation": BASE_BUILD, "installedSourceAtPreparation": source_before,
            "installedInfoPlistAtPreparationSHA256": old_plist, "installedExecutableAtPreparationSHA256": old_binary,
            "packagedBinarySHA256": after[EXECUTABLE], "candidateInfoPlistSHA256": after[PLIST],
            "bundleIdentifier": identifier, "developerIDTeam": team, "sameMachineCodeAfterPackaging": True,
            "completeUnsignedMachOMatches": True, "unsignedMachOSHA256": native, "arm64TextSectionSHA256": text,
            "deepStrictAllArchitectures": True, "hardenedRuntime": True, "signedEntitlementsMatchSource": True,
            "matchesInstalledDesignatedRequirement": True, "sourceEntitlementsSHA256": sha(tracked_bytes(repo, SOURCE, "UI/Retrace.entitlements")),
            "sourceChangesCompared": sorted(names), "changedPayloads": changed, "unchangedPayloads": len(same),
            "unchangedPayloadsSHA256": manifest_hash(same), "packagedTreeSHA256": manifest_hash(after),
            "predecessorSigningReceiptSHA256": sha(frozen), "worker": worker_receipt,
            "workerModuleSHA256": workers[MODULE], "optionalLivePreview": previous["optionalLivePreview"],
            "retainedCandidate": True, "installed": False, "candidateLaunched": False,
            "installedExecutableAndPlistUnchanged": True,
        }
        (stage / "signing.json").write_text(json.dumps(release, indent=2, sort_keys=True) + "\n")
        rename_exclusive(stage, DESTINATION)
    return release


if __name__ == "__main__":
    result = package()
    print(json.dumps({k: result[k] for k in ("localBuildVersion", "sourceCommit", "packagedBinarySHA256", "candidateInfoPlistSHA256")}))
