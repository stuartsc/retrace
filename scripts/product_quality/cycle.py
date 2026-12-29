"""Inspect one running laptop installation. No polling, installation or data repair."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
import time

import advice
import health


ROOT = Path(__file__).resolve().parents[2]
APP = Path("/Applications/Retrace.app/Contents")
HISTORY = Path.home() / "Library/Caches/RetraceProductChecks"
DB = Path.home() / "Library/Application Support/Retrace/retrace.db"
LOGS = Path.home() / "Library/Logs/Retrace"
VERSION = 1


def _command(command: list[str]) -> bytes:
    return subprocess.run(command, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, check=True, timeout=8).stdout


def source() -> dict:
    """Never describe local modifications as a tested Git commit."""
    try:
        rev = _command(["/usr/bin/git", "rev-parse", "--verify", "HEAD"]).strip()
        if re.fullmatch(rb"[0-9a-f]{40}", rev):
            dirty = _command(["/usr/bin/git", "--no-optional-locks", "status", "--porcelain", "-z"])
            return {"head": rev.decode("ascii"), "modified": bool(dirty)}
    except (OSError, subprocess.SubprocessError):
        pass
    return {"head": None, "modified": None}


def _bound_library(pid: bytes, binary: os.stat_result) -> str | None:
    """Bind the mapped executable and an open database by device/inode, never by name alone."""
    library = DB.lstat()
    if not stat.S_ISREG(library.st_mode):
        return None
    output = _command(["/usr/sbin/lsof", "-w", "-nP", "-p", pid.decode("ascii"), "-a", "-FfiD"])
    found_binary = found_db = False
    fd = device = None
    for line in output.splitlines():
        if line.startswith(b"f"):
            fd, device = line[1:], None
        elif line.startswith(b"D"):
            device = int(line[1:], 16)
        elif line.startswith(b"i") and line[1:].isdigit() and fd is not None:
            inode = int(line[1:])
            if fd == b"txt" and (device, inode) == (binary.st_dev, binary.st_ino):
                found_binary = True
            elif fd.isdigit() and (device, inode) == (library.st_dev, library.st_ino):
                found_db = True
    if found_binary and found_db and os.path.samestat(library, DB.lstat()):
        return hashlib.sha256(f"{library.st_dev}/{library.st_ino}".encode()).hexdigest()
    return None


def installed() -> dict:
    """The running image and default library must match before we sample either."""
    binary = APP / "MacOS/Retrace"
    try:
        info = (APP / "Info.plist").read_bytes()
        version = plistlib.loads(info).get("CFBundleVersion")
        if not isinstance(version, str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,3}", version):
            return {"status": "unknown_version"}
        digest = hashlib.sha256()
        with binary.open("rb") as handle:
            start = os.fstat(handle.fileno())
            while block := handle.read(1024 * 1024):
                digest.update(block)
        instances = []
        for line in _command(["/bin/ps", "-axo", "pid=,comm="]).splitlines():
            item = line.split(maxsplit=1)
            if len(item) == 2 and item[1] == os.fsencode(binary) and item[0].isdigit():
                instances.append(item[0])
        if len(instances) != 1:
            return {"status": "not_running" if not instances else "ambiguous"}
        store = _bound_library(instances[0], start)
        if store is None:
            return {"status": "unverified_image_or_store"}
        end = binary.stat()
        if (not os.path.samestat(start, end) or start.st_mtime_ns != end.st_mtime_ns or
                start.st_size != end.st_size or info != (APP / "Info.plist").read_bytes()):
            return {"status": "bundle_changed"}
        return {"status": "running", "library_identity": store,
                "bundle_version": version, "binary_sha256": digest.hexdigest()}
    except (AttributeError, ValueError, plistlib.InvalidFileException, OSError, subprocess.SubprocessError):
        return {"status": "unverified"}


def prioritise(app: dict, sample: dict) -> list[str]:
    """Ordered reasons to investigate, never a declaration that speech was absent."""
    findings = []
    if app.get("status") != "running":
        findings.append("verify_running_build")
        return findings
    if sample["status"] != "ok":
        findings.append("respect_privacy_hold" if sample["status"] == "privacy_blocked" else "check_database_read")
        return findings
    ages = [s["last_recording_end_age_seconds"] for s in sample["sources"].values()
            if s["last_recording_end_age_seconds"] is not None]
    if not ages or min(ages) > 60:
        findings.append("verify_recording_or_deliberate_pause")
    logs = sample["logs"]
    if logs.get("live_draft", {}).get("overflows"):
        findings.append("trace_preview_loss")
    if any(group.get("sample_to_draw", {}).get("p95_ms", 0) >= 2000
           for group in logs.get("preview_summaries", {}).values()):
        findings.append("trace_slow_visible_words")
    hour = [s["windows"]["1h"] for s in sample["sources"].values()]
    if any(w["words_awaiting_quality"] for w in hour):
        findings.append("trace_recent_quality_wait")
    if any(w["context_outstanding"] for w in hour):
        findings.append("trace_recent_context_wait")
    if any(w["pending_without_words"] for w in hour):
        findings.append("check_saved_draft_coverage")
    if logs.get("status") != "ok":
        findings.append("restore_measurement_coverage")
    if sample.get("resource_usage", {}).get("status") != "ok":
        findings.append("check_resource_coverage")
    if logs.get("read_budget_exceeded"):
        findings.append("check_bounded_database_reads")
    if logs.get("review_receipt_errors", {}).get("failed"):
        findings.append("check_review_writes")
    if logs.get("live_draft", {}).get("resource_pressure"):
        findings.append("check_host_load_recovery")
    if any(sample["global_backlog"].values()):
        findings.append("measure_backlog_progress")
    return findings


def compare(previous: dict | None, current: dict) -> dict:
    """Net changes include new arrivals. Neither a drain rate nor a count of people."""
    if (not previous or previous.get("schema") != VERSION or
            current["installed"].get("status") != "running" or
            previous.get("installed") != current["installed"] or
            previous.get("sample", {}).get("status") != "ok" or current["sample"]["status"] != "ok"):
        return {"status": "no_comparable_sample"}
    elapsed = current["observed_at"] - previous["observed_at"]
    if not 0 < elapsed <= 86400:
        return {"status": "no_comparable_sample"}
    changes = {k: n - previous["sample"]["global_backlog"][k]
               for k, n in current["sample"]["global_backlog"].items()}
    return {"status": "observed", "elapsed_seconds": elapsed, "net_row_change": changes}


@contextmanager
def exclusive(history: Path):
    history.mkdir(mode=0o700, parents=True, exist_ok=True)
    attrs = history.lstat()
    if not stat.S_ISDIR(attrs.st_mode) or attrs.st_uid != os.getuid() or attrs.st_mode & 0o077:
        raise PermissionError
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    descriptor = os.open(history / ".lock", flags, 0o600)
    try:
        attrs = os.fstat(descriptor)
        if not stat.S_ISREG(attrs.st_mode) or attrs.st_nlink != 1 or attrs.st_uid != os.getuid():
            raise PermissionError
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(descriptor)


def _publish(path: Path, payload: dict) -> None:
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as handle:
        tmp = Path(handle.name)
        try:
            json.dump(payload, handle, sort_keys=True, allow_nan=False)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def _previous(path: Path) -> dict | None:
    if not path.exists():
        return None
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
        props = os.fstat(handle.fileno())
        if (not stat.S_ISREG(props.st_mode) or props.st_size > 65536 or props.st_uid != os.getuid()
                or props.st_nlink != 1 or props.st_mode & 0o077):
            raise PermissionError
        try:
            record = json.load(handle)
        except (ValueError, RecursionError):
            return None
        if (not isinstance(record, dict) or type(record.get("observed_at")) is not int
                or not isinstance(record.get("sample"), dict)):
            return None
        totals = record["sample"].get("global_backlog")
        if not isinstance(totals, dict) or any(
            type(totals.get(k)) is not int or totals[k] < 0 for k in ("pending_rows", "needs_repair_rows")
        ):
            return None
        return record


def observe(history: Path, trigger: advice.AdviceTrigger, check_auth: bool = False) -> dict:
    with exclusive(history):
        inflight = history / ".checking"
        latest = history / "latest.json"
        interrupted = inflight.exists()
        _publish(inflight, {"started": int(time.time())})
        previous = _previous(latest)
        checkout = source()
        bundle = installed()
        now = int(time.time())
        sample = {"status": "unverified_image_or_store"}
        if bundle.get("status") == "running":
            sample = health.collect(DB, LOGS)
            if installed() != bundle:
                bundle = {"status": "changed_during_probe"}
                sample = {"status": "discarded"}
        findings = prioritise(bundle, sample)
        result = {
            "schema": VERSION, "observed_at": now, "interrupted_previous_check": interrupted,
            "checkout": checkout, "installed": bundle, "sample": sample, "investigate": findings,
        }
        result["comparison"] = compare(None if interrupted else previous, result)
        # A repeated symptom is not two failed fixes. Only the operator who
        # reproduced a defect and tested two changes may assert that trigger.
        result["advice"] = advice.evaluate_advice(trigger, check_auth=check_auth)
        result["advice"]["trigger"] = trigger.value
        result["acceptance"] = "investigate" if findings else "requires_matched_evidence"
        instant = datetime.fromtimestamp(now, timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        _publish(history / f"{instant}-{time.monotonic_ns()}.json", result)
        _publish(latest, result)
        inflight.unlink()
        return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--advice", choices=[t.value for t in advice.AdviceTrigger], default="none")
    parser.add_argument("--check-auth", action="store_true", help="allow one local subscription status check")
    args = parser.parse_args()
    try:
        result = observe(HISTORY, advice.AdviceTrigger(args.advice), args.check_auth)
    except BlockingIOError:
        print('{"status":"check_in_progress"}')
        return 2
    except (OSError, TypeError, ValueError, AttributeError, KeyError, RecursionError):
        print('{"status":"check_unavailable"}')
        return 2
    print(json.dumps(result, sort_keys=True, allow_nan=False))
    return 1 if result["investigate"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
