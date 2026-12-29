"""Prepare one signed transcription candidate on the recording Mac. Never stop or replace Retrace."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

# Importing the verifier must not create untracked inputs in the frozen checkout.
_previous = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    import verify_signed_bundle as bundle
finally:
    sys.dont_write_bytecode = _previous


APP = Path("/Applications/Retrace.app")
MODEL = APP / "Contents/Resources/LivePreview/ggml-tiny.bin"
BASE = Path.home() / "Library/Application Support/Retrace Candidates"
SPARKLE_CACHE = Path.home() / "Library/Caches/org.swift.swiftpm/artifacts"
# The reviewed predecessor uses the same locked Swift package revision.
SPARKLE_DIGEST = "995f913935fe903d50b3be5344fc52a638f56b39ef7984bf7a44244786d28638"


def matches_identity(listing, authority):
    pattern = re.compile(r'\s*\d+\)\s+[a-fA-F0-9]{40}\s+"' + re.escape(authority) + r'"\s*')
    return sum(bool(pattern.fullmatch(line)) for line in listing.splitlines()) == 1


def sparkle_archive(override):
    candidates = ([override] if override is not None else
                  (p for p in SPARKLE_CACHE.iterdir() if "sparkle" in p.name.lower()))
    for path in candidates:
        if path.is_absolute() and path.is_file() and bundle.digest(path) == SPARKLE_DIGEST:
            return path.resolve(strict=True)
    raise ValueError("Provide an absolute path to the pinned Sparkle archive using --sparkle-archive")


def preflight(repo, commit, *, fresh=True):
    """Reject the wrong checkout, predecessor or signer before starting either build."""
    require = bundle.require
    require(re.fullmatch("[0-9a-f]{40}", commit), "Provide the full, reviewed source commit")
    changed = bundle.verified_transcription_source(repo, commit)
    bundle.clean_transcription_snapshot(repo, commit, changed)
    if fresh:
        for mode in ("debug", "release"):
            require(not os.path.lexists(bundle.clean_transcription_scratch(repo, mode)),
                    "Use a new detached checkout so earlier build receipts remain intact")
    require(APP.resolve(strict=True) == APP, "The installed app must be in its original location")
    installed = tuple(bundle.digest(APP / "Contents" / name) for name in ("MacOS/Retrace", "Info.plist"))
    bundle.check_verified_transcription_predecessor(repo, commit, APP, installed)
    require(MODEL.is_file() and MODEL.resolve() == MODEL and MODEL.stat().st_size == bundle.PREVIEW_MODEL_BYTES
            and bundle.digest(MODEL) == bundle.PREVIEW_MODEL_SHA256, "The installed preview model differs")
    bundle.run(bundle.SIGN, "--verify", "--deep", "--strict", APP)
    identifier, team, authority, hardened = bundle.signature(APP)
    require(identifier == "io.retrace.app" and team and hardened and authority
            and authority.startswith("Developer ID Application: "), "Unexpected installed signing identity")
    listing = bundle.run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning")
    require(matches_identity(listing, authority), "The installed Developer ID must be available exactly once")
    require(BASE.resolve() == BASE and BASE.is_dir() and BASE.stat().st_uid == os.geteuid(),
            "The local candidate directory must be owned by the current user")
    require(repo.stat().st_dev == BASE.stat().st_dev, "Keep both work areas on the local recording volume")
    for location in (repo, BASE):
        reserve = (28 if fresh else 21) * 1024 ** 3
        require(shutil.disk_usage(location).free >= reserve, "Insufficient free space to preserve recording headroom")


def build_and_stage(repo, commit, directory, archive):
    environment = {k: os.environ[k] for k in ("HOME", "TMPDIR", "USER", "LOGNAME") if k in os.environ}
    environment.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer")

    def run(name, args):
        with (directory / (name + ".log")).open("xb") as log:
            subprocess.run([sys.executable, "-B", *args], cwd=repo, env=environment, stdin=subprocess.DEVNULL,
                           stdout=log, stderr=subprocess.STDOUT, check=True)

    for mode in ("debug", "release"):
        print("Running the full headless test suite…" if mode == "debug" else "Building optimised Retrace…", flush=True)
        run(mode, [repo / "scripts/validate_noninteractive.py", mode, "--clean-receipt", directory / (mode + ".json")])
    preflight(repo, commit, fresh=False)
    raw = json.loads((directory / "release.json").read_bytes())["rawReleaseBinarySHA256"]
    print("Verifying both builds and signing the separate candidate…", flush=True)
    run("signing", [repo / "scripts/release_validation/verify_signed_bundle.py", "--source", repo,
                    "--commit", commit, "--binary-sha256", raw, "--local-build-version", bundle.VERIFIED_TRANSCRIPTION_BUILD,
                    "--full-test-log", directory / "debug.log", "--full-test-receipt", directory / "debug.json",
                    "--release-log", directory / "release.log", "--clean-build-receipt", directory / "release.json",
                    "--sparkle-archive", archive, "--preview-model", MODEL, "--stage-directory", directory,
                    "--output", directory / "signing.json"])


def stage(repo, commit, override=None, *, check_only=False):
    preflight(repo, commit)
    archive = sparkle_archive(override)
    if check_only:
        print("Preflight passed. No build or signing was requested.")
        return
    folder = Path(tempfile.mkdtemp(prefix="transcription-" + bundle.VERIFIED_TRANSCRIPTION_BUILD + "-", dir=BASE))
    print(f"Private build logs and receipts in {folder}", flush=True)
    build_and_stage(repo, commit, folder, archive)
    print("Signed candidate staged for separate verification and rollback rehearsal. Retrace is unchanged.")


if __name__ == "__main__":
    os.umask(0o077)
    if sys.version_info < (3, 11):
        sys.exit("Use Python 3.11 or newer for signed build verification. The installed app is unchanged.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--sparkle-archive", type=Path, help="Existing checksum-pinned Sparkle archive")
    parser.add_argument("--check-only", action="store_true", help="Check prerequisites without building or signing")
    args = parser.parse_args()
    source = Path(__file__).resolve().parents[2]
    try:
        stage(source, args.commit, args.sparkle_archive, check_only=args.check_only)
    except subprocess.CalledProcessError:
        sys.exit("Candidate preparation stopped. See the private logs above. The installed app is unchanged.")
    except (OSError, RuntimeError, ValueError, KeyError) as error:
        sys.exit(f"Preflight stopped. The installed app is unchanged. {error}")
