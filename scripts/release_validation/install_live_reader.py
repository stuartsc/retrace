"""Stage and swap the two V23-compatible local Retrace builds without opening their recording store."""

import argparse
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile

from verify_signed_bundle import designated_requirement, digest, rename_exclusive, require, run, signature


BASELINE = "b495d4a8904fb221053e02369f80557cd4ca9538"
READER = "5b2083c1000ffd249ed9f9a6076fab45a105b96f"
TEAM = "CC88WZ5SQ7"
RESERVE = 20 * 1024**3
SUPPORT = Path.home() / "Library/Application Support"
INSTALLED = Path("/Applications/Retrace.app")
LIBRARY = SUPPORT / "Retrace"
RECOVERY_ROOT = SUPPORT / "Retrace Candidates"
DATABASE_FILES = ("retrace.db", "retrace.db-wal", "retrace.db-journal")


def read_receipt(path):
    receipt = json.loads(path.read_bytes())
    require(receipt.get("retainedCandidate") is True and receipt.get("installed") is False
            and receipt.get("sourceCommit") == READER and receipt.get("installedBuildAtPreparation") == "2611.13.2"
            and receipt.get("developerIDTeam") == TEAM and receipt.get("matchesInstalledDesignatedRequirement") is True
            and receipt.get("signedEntitlementsMatchSource") is True and receipt.get("sameMachineCodeAfterPackaging") is True,
            "This installer requires the verified November-to-December Live reader update")
    return receipt


def verify_bundle(app, receipt, candidate):
    info_file = app / "Contents/Info.plist"
    executable = app / "Contents/MacOS/Retrace"
    require(app.is_dir() and app.resolve(strict=True) == app and info_file.resolve(strict=True) == info_file
            and executable.resolve(strict=True) == executable, "Unexpected application bundle path")
    info = plistlib.loads(info_file.read_bytes())
    expected = (receipt["localBuildVersion"], READER, receipt["candidateInfoPlistSHA256"], receipt["packagedBinarySHA256"]) if candidate else (
        receipt["installedBuildAtPreparation"], BASELINE, receipt["installedInfoPlistAtPreparationSHA256"],
        receipt["installedExecutableAtPreparationSHA256"])
    require(info.get("CFBundleIdentifier") == "io.retrace.app" and info.get("CFBundleVersion") == expected[0]
            and info.get("RetraceSourceCommit") == info.get("RetraceBuildGitRevision") == expected[1]
            and digest(info_file) == expected[2] and digest(executable) == expected[3], "Application differs from the signed release")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", app)
    identifier, team, authority, hardened = signature(app)
    require(identifier == "io.retrace.app" and team == TEAM and hardened and authority
            and authority.startswith("Developer ID Application: "), "Unexpected application signature")
    st = app.stat()
    return st.st_dev, st.st_ino


def prepare(installed, candidate, receipt_file, recovery, free_bytes=lambda path: shutil.disk_usage(path).free):
    receipt = read_receipt(receipt_file)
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
        with (stage / "receipt.json").open("x") as fh:
            json.dump(receipt, fh, indent=2, sort_keys=True)
            fh.write("\n")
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
        require((installed.stat().st_dev, installed.stat().st_ino) == before_app
                and (alternate.stat().st_dev, alternate.stat().st_ino) == before_other, "An app was replaced during preflight")
        exchange(installed, alternate)
        # A crash here leaves the full previous app at Alternate.app. A retry first verifies both bundles.
        actual, after_app, after_other = installed_candidate(installed, alternate, receipt)
        require(actual == wanted and (after_app, after_other) == (before_other, before_app), "Inspect both applications after swap")
        require(database_metadata(library) == before_db, "Database changed during app swap; verify writer ownership before launch")
        return {"readerInstalled": actual, "changed": True, "originalAtAlternate": actual, "databaseMetadataUnchanged": True}
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["prepare", "status", "install", "rollback"])
    parser.add_argument("--recovery", required=True, type=Path, help="A direct child of Retrace Candidates on this Mac")
    parser.add_argument("--candidate", type=Path, help="Verified staged Retrace.app (prepare only)")
    parser.add_argument("--receipt", type=Path, help="Local candidate signing receipt (prepare only)")
    args = parser.parse_args()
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
