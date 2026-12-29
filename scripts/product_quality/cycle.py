"""Inspect one running laptop installation. No polling, installation or data repair."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import math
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
TRANSCRIPTION_CHECKS = (
    ("words_awaiting_quality", "trace_recent_quality_wait", "trace_older_quality_wait"),
    ("context_outstanding", "trace_recent_context_wait", "trace_older_context_wait"),
    ("pending_without_words", "check_saved_draft_coverage", "check_older_saved_draft_coverage"),
)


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


def _transcription_window(window: object) -> bool:
    if not isinstance(window, dict):
        return False
    total = window.get("recordings")
    return (type(total) is int and total >= 0
            and all(type(count) is int and 0 <= count <= total
                    for count in (window.get(metric) for metric, _, _ in TRANSCRIPTION_CHECKS)))


def _transcription_findings(sources: dict) -> list[str]:
    recent, older = set(), set()
    for source in sources.values():
        windows = source["windows"]
        hour = windows.get("1h")
        if not _transcription_window(hour):
            continue
        recent.update(metric for metric, _, _ in TRANSCRIPTION_CHECKS if hour[metric] > 0)
        day = windows.get("24h")
        if not _transcription_window(day):
            continue
        # Both windows use the same recording groups and observation time.
        available = day["recordings"] - hour["recordings"]
        differences = {metric: day[metric] - hour[metric] for metric, _, _ in TRANSCRIPTION_CHECKS}
        if all(0 <= count <= available for count in differences.values()):
            older.update(metric for metric, count in differences.items() if count > 0)
    return ([finding for metric, finding, _ in TRANSCRIPTION_CHECKS if metric in recent]
            + [finding for metric, _, finding in TRANSCRIPTION_CHECKS if metric in older])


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
    persistence = logs.get("audio_persistence", {})
    if persistence.get("media_save_failures"):
        findings.append("check_audio_media_writes")
    if persistence.get("pending_row_registration_failures"):
        findings.append("check_pending_audio_registration")
    if (persistence.get("fallback_invocations")
            and not (persistence.get("media_save_failures") or persistence.get("pending_row_registration_failures"))):
        findings.append("check_audio_persistence_fallback")
    if persistence.get("immediate_transcription_errors"):
        findings.append("check_immediate_audio_transcription")
    if logs.get("live_draft", {}).get("overflows"):
        findings.append("trace_preview_loss")
    if any(group.get("sample_to_draw", {}).get("p95_ms", 0) >= 2000
           for group in logs.get("preview_summaries", {}).values()):
        findings.append("trace_slow_visible_words")
    findings.extend(_transcription_findings(sample["sources"]))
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


def review_observations(sample: dict) -> list[str]:
    if sample["status"] != "ok":
        return []
    logs = sample.get("logs", {})
    reasons = logs.get("review_revocations_by_reason", {})
    observations = []
    if logs.get("review_turn_budget_exhaustions"):
        observations.append("review_turn_budget_exhausted")
    if reasons.get("input") or reasons.get("liveSpeech"):
        observations.append("review_revoked_for_input_or_live_speech")
    if any(reasons.get(reason) for reason in health.REVIEW_REVOCATION_REASONS
           if reason not in {"timeout", "input", "liveSpeech"}):
        observations.append("review_revoked_for_other_reason")
    return observations


def _backlog_counts(counts: object) -> bool:
    return (isinstance(counts, dict) and counts.keys() == set(health.BACKLOG_KEYS)
            and all(type(n) is int and n >= 0 for n in counts.values()))


def _same_target(previous: dict | None, bundle: dict) -> bool:
    return (previous is not None and type(previous.get("schema")) is int and previous["schema"] == VERSION
            and bundle.get("status") == "running" and previous.get("installed") == bundle
            and previous["sample"].get("status") == "ok")


def _observation_boundary(record: dict) -> int | None:
    dated = record["sample"].get("dated_backlog")
    if isinstance(dated, dict):
        boundary = dated.get("as_of_ms")
        if (type(boundary) is int and boundary >= health.MIN_UNIX_SECONDS * 1000
                and boundary // 1000 == record["observed_at"]):
            return boundary
    return None


def _prior_backlog_baseline(previous: dict | None, bundle: dict, now_ms: int) -> dict | None:
    if not _same_target(previous, bundle):
        return None
    boundary = _observation_boundary(previous)
    if boundary is None or not 0 < now_ms - boundary <= health.BACKLOG_COMPARISON_SECONDS * 1000:
        return None
    sample = previous["sample"]
    dated = sample["dated_backlog"]
    counts = dated.get("before_observation")
    if not _backlog_counts(counts) or any(counts[k] > sample["global_backlog"][k] for k in counts):
        return None
    return dated


def _compare_dated_backlog(prior: dict, sample: dict, now_ms: int) -> dict | None:
    dated = sample.get("dated_backlog")
    if not isinstance(dated, dict) or dated.get("as_of_ms") != now_ms:
        return None
    relative = dated.get("relative_to_previous")
    if not isinstance(relative, dict) or relative.get("as_of_ms") != prior["as_of_ms"]:
        return None
    older = relative.get("before_observation")
    recent = relative.get("at_or_after_observation")
    baseline = dated.get("before_observation")
    if (not all(_backlog_counts(counts) for counts in (older, recent, baseline))
            or any(not older[k] <= baseline[k] <= older[k] + recent[k] <= sample["global_backlog"][k]
                   for k in health.BACKLOG_KEYS)):
        return None
    old = prior["before_observation"]
    return {"prior_as_of_ms": prior["as_of_ms"], "prior_older_rows": old, "current_older_rows": older,
            "current_rows_from_prior_observation": recent,
            "older_net_status_change": {k: older[k] - old[k] for k in health.BACKLOG_KEYS}}


def _valid_review_window(counts: object) -> bool:
    return (isinstance(counts, dict) and counts.keys() == set(health.METRICS)
            and type(counts["recordings"]) is int
            and all(type(n) is int and 0 <= n <= counts["recordings"] for n in counts.values())
            and counts["words_awaiting_quality"] <= counts["words"]
            and counts["context_outstanding"] <= counts["context_requested"]
            and all(n <= counts["recordings"] - counts["recorder_marked_blank"]
                    for key, n in counts.items() if key not in {"recordings", "recorder_marked_blank"}))


def _compare_review_windows(previous: dict, sample: dict, boundary: int) -> dict | None:
    """Net changes over identical time bounds. Late imports can also change these totals."""
    reread = sample.get("previous_review_windows")
    if (not isinstance(reread, dict) or type(reread.get("as_of_ms")) is not int
            or reread["as_of_ms"] != boundary):
        return None
    before = previous.get("sources")
    after = reread.get("sources")
    if not isinstance(before, dict) or not isinstance(after, dict):
        return None
    changes = {}
    for source in health.SOURCES:
        original = before.get(source)
        baseline = original.get("windows") if isinstance(original, dict) else None
        current = after.get(source)
        if not isinstance(baseline, dict) or not isinstance(current, dict):
            return None
        changes[source] = {}
        lower_bounds = {}
        for label in sorted(health.WINDOWS, key=health.WINDOWS.get):
            old, new = baseline.get(label), current.get(label)
            if not _valid_review_window(old) or not _valid_review_window(new):
                return None
            # The three intervals nest within one another in each snapshot.
            if any(old[k] < a or new[k] < b for k, (a, b) in lower_bounds.items()):
                return None
            lower_bounds = {k: (old[k], new[k]) for k in health.METRICS}
            changes[source][label] = {key: new[key] - old[key] for key in health.METRICS}
    return {"as_of_ms": boundary, "net_change": changes}


def compare(previous: dict | None, current: dict, now_ms: int, prior: dict | None) -> dict:
    """Compare queue rows for the same target and, when available, date boundary."""
    sample = current["sample"]
    if not _same_target(previous, current["installed"]) or sample["status"] != "ok":
        return {"status": "no_comparable_sample"}
    boundary = _observation_boundary(previous)
    if boundary is None and "dated_backlog" in previous["sample"]:
        return {"status": "no_comparable_sample"}
    elapsed = ((now_ms - boundary) / 1000 if boundary is not None
               else current["observed_at"] - previous["observed_at"])
    if not 0 < elapsed <= health.BACKLOG_COMPARISON_SECONDS:
        return {"status": "no_comparable_sample"}
    changes = {k: sample["global_backlog"][k] - previous["sample"]["global_backlog"][k]
               for k in health.BACKLOG_KEYS}
    result = {"status": "observed", "elapsed_seconds": elapsed, "net_row_change": changes}
    if prior is not None:
        dated = _compare_dated_backlog(prior, sample, now_ms)
        if dated is not None:
            result["dated_backlog"] = dated
            reviews = _compare_review_windows(previous["sample"], sample, prior["as_of_ms"])
            if reviews is not None:
                result["review_windows"] = reviews
    return result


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
        if not _backlog_counts(record["sample"].get("global_backlog")):
            return None
        return record


def observe(history: Path, trigger: advice.AdviceTrigger, check_auth: bool = False) -> dict:
    with exclusive(history):
        inflight = history / ".checking"
        latest = history / "latest.json"
        interrupted = inflight.exists()
        _publish(inflight, {"started": int(time.time())})
        previous = None if interrupted else _previous(latest)
        checkout = source()
        bundle = installed()
        wall_time = time.time()
        now_ms = math.floor(wall_time * 1000)
        now = now_ms // 1000
        prior = _prior_backlog_baseline(previous, bundle, now_ms)
        sample = {"status": "unverified_image_or_store"}
        if bundle.get("status") == "running":
            sample = health.collect(DB, LOGS, now=wall_time, prior_as_of_ms=prior["as_of_ms"] if prior else None)
            if installed() != bundle:
                bundle = {"status": "changed_during_probe"}
                sample = {"status": "discarded"}
        findings = prioritise(bundle, sample)
        result = {
            "schema": VERSION, "observed_at": now, "interrupted_previous_check": interrupted,
            "checkout": checkout, "installed": bundle, "sample": sample, "investigate": findings,
            "review_observations": review_observations(sample),
        }
        result["comparison"] = compare(previous, result, now_ms, prior)
        sample.pop("previous_review_windows", None)
        dated = sample.get("dated_backlog")
        if isinstance(dated, dict) and "relative_to_previous" in dated:
            result["sample"] = {**sample, "dated_backlog": {k: v for k, v in dated.items()
                                                           if k != "relative_to_previous"}}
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
