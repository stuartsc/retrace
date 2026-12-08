"""Build a content-addressed companion release or prepare its two launch agents without starting them."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile

from verify_signed_bundle import rename_exclusive


OLD_RELEASE = "5ce1cec12d98f8a96c4bd375cd46618fc6406983d9a6dd295446c0c937eb0688"
OLD_LAUNCHER = "ef91abf691dd34d008bc75f69da33344e9207ab1091dd30e12e80606b5a8e703"
AGENTS = {
    "receiver": (
        "serve",
        "06293cce599cb2e25e0c5827658b9cf0704dbccc5a0efa677ac70d7823393ecf",
    ),
    "worker": (
        "worker",
        "2cb7f21de8593dd8e1d310e02c8fbb11c858fd771a799b424f17d59149761a00",
    ),
}
WORKERS = ("audio_worker", "retrace_companion")
RESERVE = 20 * 1024**3


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encoded(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def private(directory):
    info = directory.lstat()
    require(
        directory.resolve(strict=True) == directory
        and stat.S_ISDIR(info.st_mode)
        and info.st_uid == os.getuid()
        and info.st_mode & 0o077 == 0,
        "Expected a user-owned private directory",
    )
    return directory


def package_file(path):
    return (
        len(path.parts) == 3
        and path.parts[0] == "scripts"
        and path.parts[1] in WORKERS
        and re.fullmatch(r"[a-zA-Z0-9_-]+\.(?:py|json)", path.name) is not None
        or path.as_posix() == "scripts/audio_worker/readiness.wav"
    )


def stage(repo, output, commit, working=False):
    private(output)
    if working:
        require(
            commit is None,
            "Choose a frozen release or an explicitly provisional rehearsal",
        )
        head = subprocess.check_output(
            ["git", "-C", repo, "rev-parse", "HEAD"], text=True
        ).strip()
        files = {
            str(path.relative_to(repo)): path.read_bytes()
            for folder in WORKERS
            for path in (repo / "scripts" / folder).iterdir()
            if not path.is_symlink()
            and path.is_file()
            and package_file(path.relative_to(repo))
        }
    else:
        require(
            commit is not None and re.fullmatch(r"[a-f0-9]{40}", commit),
            "Supply the full frozen Git commit",
        )
        head = subprocess.check_output(
            ["git", "-C", repo, "rev-parse", f"{commit}^{{commit}}"], text=True
        ).strip()
        require(head == commit, "Unexpected revision")
        paths = subprocess.check_output(
            [
                "git",
                "-C",
                repo,
                "ls-tree",
                "-r",
                "-z",
                "--name-only",
                head,
                "--",
                *(f"scripts/{folder}" for folder in WORKERS),
            ]
        )
        names = [
            os.fsdecode(name)
            for name in paths.split(b"\0")
            if name and package_file(Path(os.fsdecode(name)))
        ]
        files = {
            name: subprocess.check_output(["git", "-C", repo, "show", f"{head}:{name}"])
            for name in names
        }
    require(
        "scripts/retrace_companion/worker_health.py" in files
        and "scripts/audio_worker/readiness.wav" in files,
        "The receiver or readiness fixture is missing",
    )
    manifest = {
        "version": 1,
        "commit": head,
        "provisional": working,
        "originalLauncherSHA256": OLD_LAUNCHER,
        "files": {name: sha(value) for name, value in files.items()},
    }
    payload = encoded(manifest)
    target = output / sha(payload)
    if target.exists():
        validate(target, allow_working=working)
        return target
    with tempfile.TemporaryDirectory(prefix=".companion-release-", dir=output) as tmp:
        scratch = Path(tmp)
        for name, value in files.items():
            dst = scratch / name
            dst.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            dst.write_bytes(value)
            dst.chmod(0o600)
        (scratch / "scripts").chmod(0o700)
        (scratch / "manifest.json").write_bytes(payload)
        rename_exclusive(scratch, target)
    validate(target, allow_working=working)
    return target


def validate(capsule, *, allow_working=False):
    private(capsule)
    manifest_file = capsule / "manifest.json"
    require(
        manifest_file.is_file() and not manifest_file.is_symlink(),
        "Missing release manifest",
    )
    raw = manifest_file.read_bytes()
    require(
        sha(raw) == capsule.name, "Staged directory does not match its manifest hash"
    )
    manifest = json.loads(raw)
    require(
        manifest["version"] == 1
        and type(manifest["provisional"]) is bool
        and (allow_working or not manifest["provisional"])
        and re.fullmatch(r"[0-9a-f]{40}", manifest["commit"])
        and manifest["originalLauncherSHA256"] == OLD_LAUNCHER,
        "Only a frozen, recorded release can be prepared on the companion",
    )
    declared = manifest["files"]
    require(
        1 <= len(declared) <= 100
        and all(
            package_file(Path(n)) and re.fullmatch(r"[a-f0-9]{64}", h)
            for n, h in declared.items()
        ),
        "Invalid release file list",
    )
    actual = {}
    for path in capsule.rglob("*"):
        st = path.lstat()
        if stat.S_ISDIR(st.st_mode) or path == manifest_file:
            continue
        require(
            stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_size <= 2 * 1024**2,
            "Invalid staged release entry",
        )
        actual[path.relative_to(capsule).as_posix()] = sha(path.read_bytes())
    require(actual == declared, "Staged scripts differ from their manifest")
    return manifest


def configuration_identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def installed_configuration(target, service, *, managed_release=OLD_RELEASE):
    original = target.lstat()
    source = target
    if stat.S_ISLNK(original.st_mode):
        require(re.fullmatch(r"[a-f0-9]{64}", managed_release), "Invalid managed release")
        managed = private(private(service / "launchd") / managed_release) / target.name
        require(
            original.st_uid == os.getuid() and original.st_nlink == 1
            and target.readlink() == managed
            and managed.resolve(strict=True) == managed,
            "Unexpected launch agent link",
        )
        source = managed
    info = source.lstat()
    limit = 64 * 1024
    require(
        stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
        and info.st_nlink == 1 and not (info.st_mode & 0o022)
        and 0 < info.st_size <= limit,
        "Unexpected launch agent file",
    )
    identity = configuration_identity(info)
    descriptor = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as reader:
        require(configuration_identity(os.fstat(reader.fileno())) == identity,
                "Launch agent changed before reading")
        data = reader.read(limit + 1)
        require(len(data) == info.st_size
                and configuration_identity(os.fstat(reader.fileno())) == identity
                and configuration_identity(source.lstat()) == identity
                and source.resolve(strict=True) == source
                and configuration_identity(target.lstat()) == configuration_identity(original)
                and (source == target or target.readlink() == source),
                "Launch agent changed while reading")
    return data


def prepare_on_host(capsule, expected, user, minimum_free=RESERVE):
    """Create a new release and save original/proposed service settings. Never touch the running service."""
    require(
        capsule.name == expected and re.fullmatch(r"[a-f0-9]{64}", expected),
        "Expected capsule digest required",
    )
    manifest = validate(capsule)
    service = private(user / "retrace-services/companion")
    releases, receipts = private(service / "releases"), private(service / "receipts")
    require(
        shutil.disk_usage(service).free >= minimum_free + 2 * 1024**2,
        "Companion recording reserve is low",
    )
    old = private(releases / OLD_RELEASE)
    launcher = old / "launcher.py"
    require(
        launcher.parent == launcher.resolve(strict=True).parent
        and not launcher.is_symlink()
        and sha(launcher.read_bytes()) == OLD_LAUNCHER,
        "The deployed service launcher changed",
    )
    wheel_lock = manifest["files"]["scripts/audio_worker/runtime-lock.json"]
    runtime = user / "Library/Application Support/Retrace Workers/runtimes" / wheel_lock
    require(
        (runtime / ".retrace-ready").is_file()
        and not (runtime / ".retrace-ready").is_symlink()
        and os.access(runtime / "bin/python", os.X_OK),
        "Prepare the isolated, locked runtime first",
    )
    identities = {}
    for suffix, (mode, checksum) in AGENTS.items():
        label = "com.retrace.companion-" + suffix
        target = user / "Library/LaunchAgents" / (label + ".plist")
        original = installed_configuration(target, service)
        require(
            sha(original) == checksum,
            "Launch agent changed since the read-only inventory",
        )
        configuration = plistlib.loads(original)
        require(
            configuration.get("Label") == label
            and not configuration.get("EnvironmentVariables")
            and configuration.get("ProgramArguments")
            == [str(user / "outlook/.venv/bin/python"), "-I", str(launcher), mode],
            "Unexpected managed service configuration",
        )
        configuration["ProgramArguments"] = [
            str(runtime / "bin/python"),
            "-I",
            str(releases / expected / "launcher.py"),
            mode,
        ]
        identities[target.name] = (original, plistlib.dumps(configuration))
    release = releases / expected
    # A retry verifies previous bytes. Existing directories are never overwritten.
    if not release.exists():
        with tempfile.TemporaryDirectory(
            prefix=".companion-code-", dir=releases
        ) as directory:
            tmp = Path(directory)
            shutil.copytree(capsule / "scripts", tmp / "scripts")
            for subdir in (tmp / "scripts", *(tmp / "scripts" / w for w in WORKERS)):
                subdir.chmod(0o700)
            shutil.copyfile(launcher, tmp / "launcher.py")
            (tmp / "launcher.py").chmod(0o600)
            shutil.copyfile(capsule / "manifest.json", tmp / "manifest.json")
            rename_exclusive(tmp, release)
    private(release)
    require(
        sha((release / "manifest.json").read_bytes()) == expected
        and not (release / "launcher.py").is_symlink()
        and sha((release / "launcher.py").read_bytes()) == OLD_LAUNCHER,
        "Existing release controls differ",
    )
    for relative, checksum in manifest["files"].items():
        path = release / relative
        require(
            path.is_file()
            and path.resolve() == path
            and sha(path.read_bytes()) == checksum,
            "Prepared code differs",
        )
    require(
        {
            p.relative_to(release).as_posix()
            for p in release.rglob("*")
            if not p.is_dir()
        }
        == set(manifest["files"]) | {"manifest.json", "launcher.py"},
        "Unexpected files in prepared release",
    )
    recovery = receipts / ("upgrade-" + expected)
    if not recovery.exists():
        with tempfile.TemporaryDirectory(
            prefix=".companion-config-", dir=receipts
        ) as directory:
            tmp = Path(directory)
            for group in ("original", "proposed"):
                (tmp / group).mkdir(mode=0o700)
            for name, (original, proposed) in identities.items():
                (tmp / "original" / name).write_bytes(original)
                (tmp / "proposed" / name).write_bytes(proposed)
            rename_exclusive(tmp, recovery)
    private(recovery)
    for name, pair in identities.items():
        for group, data in zip(("original", "proposed"), pair):
            path = recovery / group / name
            require(
                path.resolve() == path and path.read_bytes() == data,
                "Unexpected saved launch configuration",
            )
    return recovery


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    build = commands.add_parser("build")
    build.add_argument("--output", type=Path, required=True)
    choice = build.add_mutually_exclusive_group(required=True)
    choice.add_argument("--commit")
    choice.add_argument("--working-fixture", action="store_true")
    prepare = commands.add_parser("prepare")
    prepare.add_argument("--capsule", type=Path, required=True)
    prepare.add_argument("--expect", required=True)
    options = parser.parse_args()
    if options.action == "build":
        print(
            stage(
                Path(__file__).resolve().parents[2],
                options.output.absolute(),
                options.commit,
                options.working_fixture,
            )
        )
    else:
        print(prepare_on_host(options.capsule.absolute(), options.expect, Path.home()))


if __name__ == "__main__":
    main()
