"""Build a content-addressed companion release or prepare its two launch agents without starting them."""

import argparse
from contextlib import closing, contextmanager
import fcntl
import hashlib
import importlib.util
import json
import marshal
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import stat
import struct
import subprocess
import tempfile

from verify_signed_bundle import rename_exclusive


OLD_RELEASE = "5ce1cec12d98f8a96c4bd375cd46618fc6406983d9a6dd295446c0c937eb0688"
OLD_LAUNCHER = "ef91abf691dd34d008bc75f69da33344e9207ab1091dd30e12e80606b5a8e703"
MANAGED_PREDECESSOR = "d2880287102262eb796b3d01fba9d9b87cd5895ef8a0ae78622731fa7984c09a"
MANAGED_WORKER_PREDECESSOR = "889337dfe8aef8e6f5837b5016f132818254b4b45046389d6e291d3327160b63"
MANAGED_WORKER_PLIST_SHA256 = "5cac7b295fc4cf0c5a2b280c8f3bfd960aafa9973a25fdac1df3adfa8a7bfd86"
MANAGED_TAIL_RECOVERY_PREDECESSOR = "c7414786fe0ab65ed48e49540970bd559e9da14e66d9d5a4dd04cfde0c63ea95"
MANAGED_WORKER_PRIORITY_PREDECESSOR = "1c1727981f9aae659601cf1ac9f9964b0a7aaa4cf0867a4c3181673468e5d66e"
WORKER_PRIORITY_COMMIT = "ab591ec2dbd442f0455010c65f9124805fa1f33d"
WORKER_PRIORITY_RELEASE = "ae173a1eb8ff13298279488ad93986e25dc81791f8f6a891be0fdb8723453ab5"
WORKER_PRIORITY_PLIST_SHA256 = "9f0fa5ed05a82b502734002bdfd8986c0318936e900246e3e80cb124227f7f34"
WORKER_PRIORITY_ARGUMENTS = ("/usr/sbin/taskpolicy", "-c", "utility", "-d", "throttle")
WORKER_REPAIR_SCORING_COMMIT = "1e9cd51dbcb887134d851d6ccc7eed5a10530209"
WORKER_REPAIR_SCORING_RELEASE = "2474312a0aeee27d3f27290b0d74548c87832454841d8ce813fc7a037a51ba74"
WORKER_REPAIR_SCORING_FILES = {"scripts/retrace_companion/worker.py"}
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
MANAGED_AGENTS = {
    "receiver": (
        "serve",
        "ed3a8409b0ece98843f2813047c2d2e5744f292ea8ac81cb566b2789a8a5e45d",
    ),
    "worker": (
        "worker",
        "b0deed36f63aa934c8224225e3250d5c8356c61a6711bd77c8e22c7d832a9dcf",
    ),
}
MANAGED_TAIL_RECOVERY_AGENTS = {
    "receiver": (
        "serve",
        "5e5d54018d90bfdeb2d9e2577bbab20d8289c1e2539954bdb9305d7cc6edc388",
    ),
    "worker": (
        "worker",
        "063fdc8169a5f64c6ff7f6c2322759c06d9340d375c3a18e3099dafa2eb0e10e",
    ),
}
MANAGED_WORKER_PRIORITY_AGENTS = {
    "receiver": (
        "serve",
        "177cf56eeff9537a71ed4194b50a6a73939a075b6dd26b79a56602e63432bf9c",
    ),
    "worker": (
        "worker",
        "bbca28bc49d6608663b9e97defab081cddc87e8171584893526ce0a2fdde7d53",
    ),
}
WORKER_UPGRADE_FILES = {
    "scripts/audio_worker/outlook_backend.py",
    "scripts/retrace_companion/worker.py",
    "scripts/retrace_companion/repair.py",
}
TAIL_RECOVERY_CONTRACTS = {
    "scripts/audio_worker/contract.py",
    "scripts/retrace_companion/contract.py",
}
TAIL_RECOVERY_FILES = TAIL_RECOVERY_CONTRACTS | {
    "scripts/retrace_companion/repair.py",
    "scripts/retrace_companion/worker.py",
}
REMOTE_SPEECH_RETRY_FILES = {
    "scripts/audio_worker/outlook_backend.py",
    "scripts/audio_worker/readiness.py",
    "scripts/retrace_companion/local_job.py",
    "scripts/retrace_companion/execution.py",
    "scripts/retrace_companion/lease_watchdog.py",
    "scripts/retrace_companion/worker.py",
    "scripts/retrace_companion/queue.py",
}
WORKERS = ("audio_worker", "retrace_companion")
RUNTIME_LOCK = "scripts/audio_worker/runtime-lock.json"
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


@contextmanager
def drained_service(service, *, rollback=False):
    """After closing admission and stopping both agents, hold this through link changes."""
    data = private(private(service) / "data")
    lock, ledger = data / ".inference.lock", data / "delivery.sqlite"
    for path in (lock, ledger):
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1
                and info.st_uid == os.getuid() and not info.st_mode & 0o077,
                "Unexpected companion ledger or lock")
    fd = os.open(lock, os.O_RDWR | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(os.path.samestat(os.fstat(fd), lock.lstat()), "Worker lock replaced")
        identity = ledger.lstat()
        with closing(sqlite3.connect(ledger.as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            require(db.execute("PRAGMA application_id").fetchone() == (1381253968,)
                    and db.execute("PRAGMA user_version").fetchone() == (2,),
                    "Unexpected companion ledger")
            present = db.execute(
                "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='execution_owner'"
            ).fetchone()
            require(present or not rollback, "Missing execution owner ledger")
            require(not present or not db.execute("SELECT 1 FROM execution_owner LIMIT 1").fetchone(),
                    "Outstanding execution owner")
            require(not db.execute("SELECT 1 FROM jobs WHERE state IS NOT 'acknowledged' LIMIT 1").fetchone()
                    and not db.execute("SELECT 1 FROM execution_grants LIMIT 1").fetchone(),
                    "Companion work has not drained")
        require(os.path.samestat(identity, ledger.lstat()) and os.path.samestat(os.fstat(fd), lock.lstat()),
                "Companion ledger or lock replaced")
        yield
    finally:
        os.close(fd)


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
    manifest, _ = read_release(capsule, allow_working=allow_working)
    return manifest


def file_identity(info):
    return (
        info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_nlink,
        info.st_size, info.st_mtime_ns, info.st_ctime_ns,
    )


def read_release_file(path, *, info=None):
    limit = 2 * 1024**2
    if info is None:
        info = path.lstat()
    require(
        stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size <= limit
        and path.resolve(strict=True) == path,
        "Invalid staged release entry",
    )
    identity = file_identity(info)
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as reader:
        require(
            file_identity(os.fstat(reader.fileno())) == identity,
            "Release entry changed before reading",
        )
        data = reader.read(limit + 1)
        require(
            len(data) == info.st_size
            and file_identity(os.fstat(reader.fileno())) == identity
            and file_identity(path.lstat()) == identity
            and path.resolve(strict=True) == path,
            "Release entry changed while reading",
        )
    return data


def check_cache_directory(path):
    info = path.lstat()
    require(
        stat.S_ISDIR(info.st_mode)
        and info.st_uid == os.getuid()
        and stat.S_IMODE(info.st_mode) == 0o700
        and path.resolve(strict=True) == path,
        "Expected a user-owned private Python cache directory",
    )


def check_cache_file(cache, source, raw, mtime):
    check_cache_directory(cache.parent)
    info = cache.lstat()
    require(stat.S_ISREG(info.st_mode), "Invalid Python cache entry")
    require(
        info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600,
        "Expected a user-owned private Python cache file",
    )
    data = read_release_file(cache, info=info)
    # Reproduce CPython's normal timestamp cache without loading or executing cache bytes.
    code = compile(raw, str(source), "exec", dont_inherit=True, optimize=0)
    header = importlib.util.MAGIC_NUMBER + struct.pack("<III", 0, mtime & 0xffffffff, len(raw))
    # py_compile keeps an owning reference while importlib serialises the code.
    # A borrowed local alone on CPython 3.14 changes marshal's reference table.
    owned = (code,)
    require(data == header + marshal.dumps(owned[0]), "Python cache differs from its verified source")


def read_release(capsule, *, allow_working=False, installed=False, verify_caches=False):
    private(capsule)
    require(
        not verify_caches or (
            installed and capsule.name in (
                MANAGED_PREDECESSOR,
                MANAGED_WORKER_PREDECESSOR,
                MANAGED_TAIL_RECOVERY_PREDECESSOR,
                MANAGED_WORKER_PRIORITY_PREDECESSOR,
                WORKER_PRIORITY_RELEASE,
                WORKER_REPAIR_SCORING_RELEASE,
            )
        ),
        "Python caches require the pinned installed predecessor",
    )
    raw = read_release_file(capsule / "manifest.json")
    require(
        sha(raw) == capsule.name, "Staged directory does not match its manifest hash"
    )
    manifest = json.loads(raw)
    require(
        isinstance(manifest, dict)
        and set(manifest) == {
            "version", "provisional", "commit", "originalLauncherSHA256", "files"
        }
        and type(manifest["version"]) is int
        and manifest["version"] == 1
        and type(manifest["provisional"]) is bool
        and (allow_working or not manifest["provisional"])
        and isinstance(manifest["commit"], str)
        and re.fullmatch(r"[0-9a-f]{40}", manifest["commit"])
        and manifest["originalLauncherSHA256"] == OLD_LAUNCHER,
        "Only a frozen, recorded release can be prepared on the companion",
    )
    declared = manifest["files"]
    require(
        isinstance(declared, dict) and 1 <= len(declared) <= 100
        and all(
            Path(n).as_posix() == n and package_file(Path(n))
            and isinstance(h, str) and re.fullmatch(r"[a-f0-9]{64}", h)
            for n, h in declared.items()
        ),
        "Invalid release file list",
    )
    directories = {
        parent.as_posix()
        for name in declared
        for parent in Path(name).parents
        if parent != Path(".")
    }
    expected = dict(declared)
    expected["manifest.json"] = capsule.name
    if installed:
        expected["launcher.py"] = OLD_LAUNCHER
    cache_sources = {}
    if verify_caches:
        for name in declared:
            source = capsule / name
            if source.suffix != ".py":
                continue
            cache = Path(importlib.util.cache_from_source(str(source), optimization=""))
            require(
                cache.parent == source.parent / "__pycache__",
                "Use the locked Python runtime with its standard cache location",
            )
            cache_sources[cache] = name
    cache_directories = {cache.parent for cache in cache_sources}
    found_caches = set()
    found_cache_directories = set()
    payload = {}
    mtimes = {}
    for path in capsule.rglob("*"):
        if path in cache_directories:
            check_cache_directory(path)
            found_cache_directories.add(path)
            continue
        if path in cache_sources:
            found_caches.add(path)
            continue
        name = path.relative_to(capsule).as_posix()
        if name in directories:
            require(stat.S_ISDIR(path.lstat().st_mode), "Invalid staged release entry")
            continue
        require(name in expected, "Unexpected entry in staged release")
        info = path.lstat()
        payload[name] = read_release_file(path, info=info)
        mtimes[name] = int(info.st_mtime)
    require(
        {name: sha(data) for name, data in payload.items()} == expected,
        "Staged scripts or controls differ from their manifest",
    )
    require(
        found_cache_directories == {cache.parent for cache in found_caches},
        "Unexpected empty Python cache directory",
    )
    for cache in found_caches:
        source = cache_sources[cache]
        check_cache_file(cache, capsule / source, payload[source], mtimes[source])
    return manifest, payload


def installed_configuration(
    target, service, *, managed_release=OLD_RELEASE, require_managed=False
):
    original = target.lstat()
    linked = stat.S_ISLNK(original.st_mode)
    require(not require_managed or linked, "Expected an installed managed launch agent link")
    source = target
    if linked:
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
    identity = file_identity(info)
    descriptor = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as reader:
        require(file_identity(os.fstat(reader.fileno())) == identity,
                "Launch agent changed before reading")
        data = reader.read(limit + 1)
        require(len(data) == info.st_size
                and file_identity(os.fstat(reader.fileno())) == identity
                and file_identity(source.lstat()) == identity
                and source.resolve(strict=True) == source
                and file_identity(target.lstat()) == file_identity(original)
                and (source == target or target.readlink() == source),
                "Launch agent changed while reading")
    return data


def verify_package_changes(before, after, allowed, *, required=frozenset(), detail):
    changed = {name for name in after if after[name] != before.get(name)}
    require(
        before.keys() == after.keys() and changed and required <= changed <= allowed,
        detail,
    )


def prepare_on_host(
    capsule, expected, user, minimum_free=RESERVE, *, predecessor=OLD_RELEASE
):
    """Create a new release and save original/proposed service settings. Never touch the running service."""
    require(
        predecessor in (
            OLD_RELEASE,
            MANAGED_PREDECESSOR,
            MANAGED_WORKER_PREDECESSOR,
            MANAGED_TAIL_RECOVERY_PREDECESSOR,
            MANAGED_WORKER_PRIORITY_PREDECESSOR,
            WORKER_PRIORITY_RELEASE,
        ),
        "Unknown companion release predecessor",
    )
    require(
        capsule.name == expected and re.fullmatch(r"[a-f0-9]{64}", expected),
        "Expected capsule digest required",
    )
    manifest, payload = read_release(capsule)
    worker_priority = predecessor == MANAGED_WORKER_PRIORITY_PREDECESSOR
    worker_repair_scoring = predecessor == WORKER_PRIORITY_RELEASE
    if worker_priority:
        require(
            expected != predecessor and expected == WORKER_PRIORITY_RELEASE
            and manifest["commit"] == WORKER_PRIORITY_COMMIT,
            "Expected the frozen worker priority release",
        )
    elif worker_repair_scoring or expected == WORKER_REPAIR_SCORING_RELEASE:
        require(
            worker_repair_scoring and expected != predecessor
            and expected == WORKER_REPAIR_SCORING_RELEASE
            and manifest["commit"] == WORKER_REPAIR_SCORING_COMMIT,
            "Expected the frozen worker repair scoring release and its installed worker predecessor",
        )
    service = private(user / "retrace-services/companion")
    releases, receipts = private(service / "releases"), private(service / "receipts")
    require(
        shutil.disk_usage(service).free >= minimum_free + 2 * 1024**2,
        "Companion recording reserve is low",
    )
    old = releases / predecessor
    managed = predecessor != OLD_RELEASE
    mixed = predecessor == MANAGED_WORKER_PREDECESSOR
    tail_recovery = predecessor == MANAGED_TAIL_RECOVERY_PREDECESSOR
    agents = MANAGED_AGENTS if managed else AGENTS
    installed_releases = dict.fromkeys(agents, predecessor)
    scripts = manifest["files"]
    if managed:
        # The fixed directory digest attests the exact earlier manifest and shipped code.
        old_manifest, old_payload = read_release(old, installed=True, verify_caches=True)
        old_scripts = old_manifest["files"]
        launcher_code = old_payload["launcher.py"]
        if mixed:
            receiver_manifest, receiver_payload = read_release(
                releases / MANAGED_PREDECESSOR, installed=True, verify_caches=True
            )
            receiver_scripts = receiver_manifest["files"]
            require(
                receiver_payload["launcher.py"] == launcher_code
                and RUNTIME_LOCK in scripts
                and scripts[RUNTIME_LOCK] == old_scripts.get(RUNTIME_LOCK)
                and scripts[RUNTIME_LOCK] == receiver_scripts.get(RUNTIME_LOCK),
                "The companion launcher or locked runtime differs across the mixed releases",
            )
            verify_package_changes(
                receiver_scripts, old_scripts, WORKER_UPGRADE_FILES,
                detail="Unexpected changes between the installed companion releases",
            )
            # The repair code, publisher and both result readers are a single
            # wire change. An older publisher puts the proof at the wrong level.
            verify_package_changes(
                old_scripts, scripts, TAIL_RECOVERY_FILES, required=TAIL_RECOVERY_FILES,
                detail="Unexpected companion tail-recovery changes or incomplete contract upgrade",
            )
            installed_releases["receiver"] = MANAGED_PREDECESSOR
            agents = MANAGED_AGENTS | {"worker": ("worker", MANAGED_WORKER_PLIST_SHA256)}
        elif tail_recovery:
            # Ship the speech retry changes together with worker and queue
            # handling for privacy cleanup when process exit is unresolved.
            verify_package_changes(
                old_scripts, scripts, REMOTE_SPEECH_RETRY_FILES,
                required=REMOTE_SPEECH_RETRY_FILES,
                detail="Unexpected companion remote-speech retry changes or incomplete upgrade",
            )
            agents = MANAGED_TAIL_RECOVERY_AGENTS
        elif worker_priority:
            require(
                RUNTIME_LOCK in scripts and scripts == old_scripts,
                "The worker priority release must preserve the installed companion payload",
            )
            agents = MANAGED_WORKER_PRIORITY_AGENTS
        elif worker_repair_scoring:
            receiver_manifest, receiver_payload = read_release(
                releases / MANAGED_WORKER_PRIORITY_PREDECESSOR, installed=True, verify_caches=True
            )
            require(
                receiver_payload["launcher.py"] == launcher_code
                and RUNTIME_LOCK in old_scripts and receiver_manifest["files"] == old_scripts,
                "The installed receiver and worker must share the verified launcher, payload and locked runtime",
            )
            verify_package_changes(
                old_scripts, scripts, WORKER_REPAIR_SCORING_FILES,
                required=WORKER_REPAIR_SCORING_FILES,
                detail="Expected only the companion worker repair scoring code change",
            )
            installed_releases["receiver"] = MANAGED_WORKER_PRIORITY_PREDECESSOR
            agents = MANAGED_WORKER_PRIORITY_AGENTS | {
                "worker": ("worker", WORKER_PRIORITY_PLIST_SHA256),
            }
        else:
            verify_package_changes(
                old_scripts, scripts, WORKER_UPGRADE_FILES,
                detail="Unexpected code changes in the companion worker-only upgrade",
            )
    else:
        private(old)
        launcher_code = read_release_file(old / "launcher.py")
        require(
            sha(launcher_code) == OLD_LAUNCHER,
            "The deployed service launcher changed",
        )
    wheel_lock = scripts[RUNTIME_LOCK]
    runtime = user / "Library/Application Support/Retrace Workers/runtimes" / wheel_lock
    marker = runtime / ".retrace-ready"
    require(
        marker.is_file() and not marker.is_symlink()
        and read_release_file(marker) == (wheel_lock + "\n").encode("ascii")
        and (runtime / "bin/python").is_file()
        and os.access(runtime / "bin/python", os.X_OK),
        "Prepare the isolated, locked runtime first",
    )
    identities = {}
    original_python = runtime / "bin/python" if managed else user / "outlook/.venv/bin/python"
    for suffix, (mode, checksum) in agents.items():
        label = "com.retrace.companion-" + suffix
        target = user / "Library/LaunchAgents" / (label + ".plist")
        installed_release = installed_releases[suffix]
        installed_launcher = releases / installed_release / "launcher.py"
        original = installed_configuration(
            target, service, managed_release=installed_release, require_managed=managed
        )
        require(
            sha(original) == checksum,
            "Launch agent changed since the read-only inventory",
        )
        configuration = plistlib.loads(original)
        original_arguments = [str(original_python), "-I", str(installed_launcher), mode]
        if worker_repair_scoring and suffix == "worker":
            original_arguments = [*WORKER_PRIORITY_ARGUMENTS, *original_arguments]
        require(
            configuration.get("Label") == label
            and not configuration.get("EnvironmentVariables")
            and configuration.get("ProgramArguments") == original_arguments,
            "Unexpected managed service configuration",
        )
        if suffix == "receiver" and (
            predecessor == MANAGED_PREDECESSOR or worker_priority or worker_repair_scoring
        ):
            # Worker-only rollout. Preserve the receiver link, arguments and
            # exact bytes so a manual rollback doesn't restart ingestion.
            identities[target.name] = (original, original)
            continue
        arguments = [
            str(runtime / "bin/python"),
            "-I",
            str(releases / expected / "launcher.py"),
            mode,
        ]
        if worker_priority or worker_repair_scoring:
            original_process_type = "Background" if worker_priority else "Standard"
            require(
                "Program" not in configuration
                and configuration.get("ProcessType") == original_process_type
                and configuration.get("Nice") == 10 and configuration.get("LowPriorityIO") is True,
                "Unexpected installed worker scheduling configuration",
            )
            configuration["ProcessType"] = "Standard"
            arguments = [*WORKER_PRIORITY_ARGUMENTS, *arguments]
        configuration["ProgramArguments"] = arguments
        identities[target.name] = (original, plistlib.dumps(configuration))
    release = releases / expected
    # A retry verifies previous bytes. Existing directories are never overwritten.
    if not os.path.lexists(release):
        with tempfile.TemporaryDirectory(
            prefix=".companion-code-", dir=releases
        ) as directory:
            tmp = Path(directory)
            (tmp / "scripts").mkdir(mode=0o700)
            for name, data in (payload | {"launcher.py": launcher_code}).items():
                destination = tmp / name
                destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                destination.write_bytes(data)
                destination.chmod(0o600)
            rename_exclusive(tmp, release)
    read_release(release, installed=True)
    recovery = receipts / ("upgrade-" + expected)
    if not os.path.lexists(recovery):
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
                read_release_file(path) == data,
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
    prepare.add_argument(
        "--predecessor",
        choices=(
            OLD_RELEASE,
            MANAGED_PREDECESSOR,
            MANAGED_WORKER_PREDECESSOR,
            MANAGED_TAIL_RECOVERY_PREDECESSOR,
            MANAGED_WORKER_PRIORITY_PREDECESSOR,
            WORKER_PRIORITY_RELEASE,
        ),
        default=OLD_RELEASE,
        help="Release whose worker launch agent is currently installed",
    )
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
        print(
            prepare_on_host(
                options.capsule.absolute(), options.expect, Path.home(),
                predecessor=options.predecessor,
            )
        )


if __name__ == "__main__":
    main()
