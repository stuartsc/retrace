#!/usr/bin/env python3
"""Measure three one-hour baseline/candidate pairs without changing capture or opening windows."""

from __future__ import annotations

import argparse
from collections import defaultdict
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import sqlite3
import subprocess
import threading
import time

import cpu
from dual_capture import TRACKS, bookmark, catalog

NS = 1_000_000_000
VERSION = 1
POWER_SOURCE = "AppleSmartBattery.PowerTelemetryData.AccumulatedSystemLoad/SystemLoadAccumulatorCount"
UI_SOURCE = "Retrace timeline.open.window_visible_ms"
METRICS = (
    "app_and_workers_cpu_percent",
    "including_shared_services_cpu_percent",
    "peak_observed_footprint_bytes",
    "average_system_load_watts",
    "foreground_p95_ms",
)
ERRORS = (
    OSError,
    ValueError,
    KeyError,
    TypeError,
    sqlite3.Error,
    subprocess.SubprocessError,
)
OPEN = "WINDOW BECOMING VISIBLE NOW"
LATENCY = re.compile(
    r"^\[PERF\] timeline\.open\.window_visible_ms n=(\d+) total=(\d+) latest=[\d.]+ms "
    r"p50=[\d.]+ms p95=([\d.]+)ms min=[\d.]+ms max=[\d.]+ms$"
)


def absolute_clock(timebase):
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    lib.mach_continuous_time.restype = ctypes.c_uint64
    return lambda: lib.mach_continuous_time() * timebase["numer"] // timebase["denom"]


def power_sample():
    """Only aggregate sampler counters leave this function. ioreg serials and properties are discarded."""
    try:
        data = subprocess.check_output(
            ["/usr/sbin/ioreg", "-a", "-r", "-n", "AppleSmartBattery"],
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
        if len(data) > 1024 * 1024:
            return None
        rows = plistlib.loads(data)
        if len(rows) != 1:
            return None
        telemetry = rows[0]["PowerTelemetryData"]
        values = [
            telemetry[k]
            for k in (
                "AccumulatedSystemLoad",
                "SystemLoadAccumulatorCount",
                "PowerTelemetryErrorCount",
            )
        ]
        if not all(type(v) is int and v >= 0 for v in values) or not values[1]:
            return None
        return values
    except (*ERRORS, plistlib.InvalidFileException):
        return None


class TimelineObservation:
    """Read only the target PID's real foreground open metric and its event count."""

    def __init__(self, pid):
        self.process = None
        self.thread = None
        self.opens = 0
        self.summaries = []
        self.invalid = False
        if pid is None:
            return
        predicate = (
            'subsystem == "io.retrace.app" AND (eventMessage BEGINSWITH '
            '"[PERF] timeline.open.window_visible_ms n=" OR '
            'eventMessage CONTAINS "WINDOW BECOMING VISIBLE NOW")'
        )
        try:
            self.process = subprocess.Popen(
                [
                    "/usr/bin/log",
                    "stream",
                    "--process",
                    str(pid),
                    "--level",
                    "info",
                    "--style",
                    "ndjson",
                    "--predicate",
                    predicate,
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
            self.thread = threading.Thread(target=self._read, daemon=True)
            self.thread.start()
        except OSError:
            self.invalid = True

    def _read(self):
        try:
            for line in self.process.stdout:
                if len(line) > 32768:
                    self.invalid = True
                    continue
                try:
                    data = json.loads(line)
                except (ValueError, UnicodeError):
                    continue  # OS also emits a non-event stream header.
                msg = data.get("eventMessage", "") if isinstance(data, dict) else ""
                if isinstance(msg, str) and OPEN in msg:
                    self.opens += 1
                elif isinstance(msg, str) and (m := LATENCY.fullmatch(msg)):
                    if len(self.summaries) >= 40:
                        self.invalid = True
                    else:
                        self.summaries.append((int(m[1]), int(m[2]), float(m[3])))
                elif isinstance(data, dict) and data.get("eventType") == "lossEvent":
                    self.invalid = True
        except (OSError, ValueError):
            self.invalid = True

    def finish(self):
        if self.process:
            self.invalid |= self.process.poll() is not None
            if self.process.poll() is None:
                self.process.terminate()
            try:
                self.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
            self.thread.join(timeout=2)
            self.invalid |= self.thread.is_alive()
            self.process.stdout.close()
        return foreground(self.opens, self.summaries, self.invalid)


def foreground(opens, summaries, invalid):
    # The native summary covers a rolling 200. All inputs must belong to THIS run.
    # Counts prove that the observed final summary covers every physical open including any preceding app state.
    totals = [t for _, t, _ in summaries]
    complete = (
        not invalid
        and 20 <= opens <= 200
        and totals == list(range(5, opens + 1, 5))
        and bool(summaries)
        and summaries[-1][0] == summaries[-1][1] == opens
    )
    return {
        "source": UI_SOURCE,
        "observed_opens": opens,
        "p95_ms": summaries[-1][2] if complete else None,
        "complete": complete,
    }


class NativeObservers(cpu.MacProcesses):
    def __init__(self, executable):
        super().__init__(executable)
        self.lib.proc_listchildpids.argtypes = [
            ctypes.c_int,
            ctypes.c_void_p,
            ctypes.c_int,
        ]
        self.lib.proc_listchildpids.restype = ctypes.c_int
        self.continuous = absolute_clock(self.timebase)
        self.images = set(cpu.macho_uuids(Path(executable)))

    def sample_for_gate(self):
        system = self.sample()
        seen = {r["pid"]: r for r in system["records"]}
        issues = set()
        if system["failures"] or system["unknown_paths"]:
            issues.add("incomplete_process_inventory")
        app = [r for r in seen.values() if r["group"] == "retrace"]
        if len(app) != 1 or app[0].get("image_uuid") not in self.images:
            issues.add("running_image_unverified")
        pending = [r["pid"] for r in app]
        discovered = set(pending)
        while pending:
            parent = pending.pop()
            children = (ctypes.c_int * 128)()
            # Unlike proc_listpids, proc_listchildpids returns the number of PIDs.
            count = self.lib.proc_listchildpids(
                parent, children, ctypes.sizeof(children)
            )
            if count < 0 or count >= len(children):
                issues.add("descendant_enumeration_incomplete")
                break
            for pid in children[:count]:
                if pid in discovered:
                    continue
                if len(discovered) >= 128 or pid <= 0:
                    issues.add("descendant_enumeration_incomplete")
                    pending.clear()
                    break
                discovered.add(pid)
                pending.append(pid)
                if pid not in seen:
                    r = self.native_counter(pid)
                    if r:
                        seen[pid] = {**r, "pid": pid, "group": "retrace_descendant"}
                    else:
                        issues.add("descendant_counters_unavailable")
        records = {}
        for r in seen.values():
            if r.get("counter_source") != cpu.NATIVE_COUNTER or not r.get(
                "footprint_bytes"
            ):
                issues.add("native_helper_cpu_or_footprint_unavailable")
            # Process lifetimes remain opaque in memory; emit aggregate series only.
            key = (r["pid"], r["start"], r.get("image_uuid"), r["group"])
            records[key] = (r["cpu_ns"], r.get("footprint_bytes"))
        return {
            "at": self.continuous(),
            "records": records,
            "power": power_sample(),
            "issues": sorted(issues),
            "app_pid": app[0]["pid"] if len(app) == 1 else None,
        }


def resources(samples):
    issues = {error for row in samples for error in row["issues"]}
    elapsed = (samples[-1]["at"] - samples[0]["at"]) / NS
    if elapsed <= 0:
        raise ValueError("invalid_observation_interval")
    totals = defaultdict(int)
    peaks = []
    group_peaks = defaultdict(int)
    readings = []
    for i, row in enumerate(samples):
        records = row["records"]
        group_sums = defaultdict(int)
        for key, (_, footprint) in records.items():
            if footprint is not None and footprint > 0:
                group_sums[key[-1]] += footprint
        for group, footprint in group_sums.items():
            group_peaks[group] = max(group_peaks[group], footprint)
        if records and all(r[1] is not None and r[1] > 0 for r in records.values()):
            peaks.append(sum(r[1] for r in records.values()))
        else:
            issues.add("physical_footprint_unavailable")
        if i:
            previous = samples[i - 1]
            if row["at"] - previous["at"] > 10 * NS:
                issues.add("process_sample_gap")
            if previous["records"].keys() != records.keys():
                issues.add("process_inventory_changed")
            for key in previous["records"].keys() & records.keys():
                delta = records[key][0] - previous["records"][key][0]
                if delta < 0:
                    issues.add("cpu_counter_reset")
                else:
                    totals[key[-1]] += delta
        if row["power"] is None:
            issues.add("host_power_unavailable")
        else:
            readings.append((row["at"], *row["power"]))
    # macOS refreshes these counters periodically. Repeated reads of the same counter add no energy evidence.
    watt_seconds = power_seconds = 0
    updates = 0
    if readings:
        prev_time, prev_sum, prev_count, prev_errors = readings[0]
        observed_boundary = False
        for at, total, count, errors in readings[1:]:
            if count == prev_count and total == prev_sum and errors == prev_errors:
                continue
            interval = (at - prev_time) / NS
            if (
                count <= prev_count
                or total <= prev_sum
                or errors != prev_errors
                or interval > 90
            ):
                issues.add("power_counter_reset_or_stale")
            else:
                watts = (total - prev_sum) / (count - prev_count) / 1000
                if not 0 < watts <= 500:
                    issues.add("invalid_power_reading")
                elif observed_boundary:
                    # The initial ioreg reading can predate collection by one refresh.
                    watt_seconds += watts * interval
                    power_seconds += interval
                    updates += 1
            observed_boundary = True
            prev_time, prev_sum, prev_count, prev_errors = at, total, count, errors
    if updates < 2 or power_seconds < 0.97 * elapsed:
        issues.add("energy_window_incomplete")
    group_cpu = {k: 100 * n / (NS * elapsed) for k, n in totals.items()}
    attributed = sum(
        group_cpu.get(k, 0) for k in ("retrace", "speech_helpers", "retrace_descendant")
    )
    return {
        "elapsed_seconds": elapsed,
        "samples": len(samples),
        "issues": sorted(issues),
        "observed_cpu_by_group_percent": group_cpu,
        "app_and_workers_cpu_percent": attributed if "retrace" in group_cpu else None,
        "including_shared_services_cpu_percent": sum(group_cpu.values())
        if group_cpu
        else None,
        "observed_peak_footprint_by_group_bytes": dict(group_peaks),
        "peak_observed_footprint_bytes": max(peaks)
        if len(peaks) == len(samples)
        else None,
        "power_source": POWER_SOURCE,
        "power_updates": updates,
        "power_observed_seconds": power_seconds,
        "average_system_load_watts": watt_seconds / power_seconds
        if power_seconds
        else None,
    }


def collect(args):
    exe = args.executable.resolve(strict=True)
    backend = NativeObservers(str(exe))
    start_hash = cpu.file_digest(exe)
    boot = cpu.boot_session_identity()
    path = args.context_db
    after = None
    if path is not None:
        try:
            after = bookmark(path)
        except ERRORS:
            pass
    out = cpu.private_directory(args.output)
    observation = None
    try:
        first = backend.sample_for_gate()
        observation = TimelineObservation(first["app_pid"])
        samples = [first]
        deadline = first["at"] + NS * args.seconds
        while samples[-1]["at"] < deadline:
            time.sleep(max(0, min(5, (deadline - backend.continuous()) / NS)))
            samples.append(backend.sample_for_gate())
        ui = observation.finish()
        observation = None
        start, end = first["at"], samples[-1]["at"]
        resource = resources(samples)
        coverage = {}
        if after is not None:
            # Give the final 15-second recording and its five-second overlap time to commit.
            for retry in range(5):
                try:
                    coverage = catalog(path, after, boot, start, end)
                    if all(c["continuous"] for c in coverage.values()):
                        break
                except ERRORS:
                    break
                if retry < 4:
                    time.sleep(5)
        value = {
            "schema": VERSION,
            "pair": args.pair,
            "arm": args.arm,
            "host": hashlib.sha256(platform.node().encode()).hexdigest(),
            "os_build": subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "kern.osversion"], text=True
            ).strip(),
            "chip": subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"], text=True
            ).strip(),
            "boot": boot,
            "build": start_hash,
            "build_after": cpu.file_digest(exe),
            "workload": cpu.digest(args.protocol_sha256, "matched protocol"),
            "configuration": cpu.digest(
                args.configuration_sha256 or start_hash, "arm configuration"
            ),
            "start_ns": start,
            "end_ns": end,
            "requested_seconds": args.seconds,
            "resources": resource,
            "foreground": ui,
            "coverage": coverage,
        }
        cpu.write_private_json(out, "run.json", value)
        return value
    finally:
        if observation:
            observation.finish()
        os.close(out)


def compare(runs):
    if len(runs) != 6 or {(row["pair"], row["arm"]) for row in runs} != {
        (i, arm) for i in range(1, 4) for arm in ("baseline", "candidate")
    }:
        raise ValueError("need_three_distinct_pairs")
    issues, comparisons = set(), []
    for key in ("host", "os_build", "chip", "workload"):
        if len({row[key] for row in runs}) != 1:
            issues.add("mismatched_" + key)
    for field in ("host", "build", "workload", "configuration"):
        for row in runs:
            cpu.digest(row[field], field)
    if any(row["chip"] != "Apple M1 Max" for row in runs):
        issues.add("target_chip_unverified")
    for arm in ("baseline", "candidate"):
        if (
            len(
                {
                    (row["build"], row["configuration"])
                    for row in runs
                    if row["arm"] == arm
                }
            )
            != 1
        ):
            issues.add("inconsistent_" + arm + "_build")
    for boot in {r["boot"] for r in runs}:
        arm_order = sorted(
            (r["start_ns"], r["end_ns"]) for r in runs if r["boot"] == boot
        )
        if any(lo < hi for (_, hi), (lo, _) in zip(arm_order, arm_order[1:])):
            issues.add("overlapping_runs")
    for i in range(1, 4):
        before, after = [
            next(r for r in runs if r["pair"] == i and r["arm"] == arm)
            for arm in ("baseline", "candidate")
        ]
        per_pair = {}
        for r in (before, after):
            if r["schema"] != VERSION or r["build"] != r["build_after"]:
                issues.add("schema_or_image_changed")
            if (
                r["requested_seconds"] != 3600
                or not 3600 <= (r["end_ns"] - r["start_ns"]) / NS <= 3610
                or abs(
                    (r["end_ns"] - r["start_ns"]) / NS
                    - r["resources"]["elapsed_seconds"]
                )
                > 0.001
            ):
                issues.add("requires_full_matched_hour")
            issues.update(r["resources"]["issues"])
            if (
                r["resources"]["power_source"] != POWER_SOURCE
                or r["foreground"]["source"] != UI_SOURCE
            ):
                issues.add("measurement_source_mismatch")
            if not r["foreground"]["complete"]:
                issues.add("foreground_interactions_unverified")
            for source in TRACKS:
                c = r["coverage"].get(source, {})
                if (
                    not c.get("continuous")
                    or c.get("issues")
                    or not c.get("unique_frames")
                ):
                    issues.add(source + "_coverage_unverified")
        if (
            before["foreground"]["observed_opens"]
            != after["foreground"]["observed_opens"]
        ):
            issues.add("foreground_workloads_differ")
        if (before["build"], before["configuration"]) == (
            after["build"],
            after["configuration"],
        ):
            issues.add("baseline_and_candidate_identical")
        for metric in METRICS:

            def value(row):
                return (
                    row["foreground"]["p95_ms"]
                    if metric == "foreground_p95_ms"
                    else row["resources"][metric]
                )

            baseline, candidate = value(before), value(after)
            if not all(
                type(v) in (int, float) and math.isfinite(v) and v > 0
                for v in (baseline, candidate)
            ):
                issues.add("missing_" + metric)
                per_pair[metric] = None
            else:
                per_pair[metric] = (candidate - baseline) / baseline
        comparisons.append(per_pair)
    exceeds = any(
        delta is not None and delta > 0.10 + 1e-12
        for pair in comparisons
        for delta in pair.values()
    )
    return {
        "schema": VERSION,
        "status": "inconclusive"
        if issues
        else ("regressed" if exceeds else "within_target"),
        "issues": sorted(issues),
        "paired_fractional_changes": comparisons,
        "gate": "Each measured pair must be within 10% of its functioning dual-source baseline.",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmds = parser.add_subparsers(dest="command", required=True)
    obs = cmds.add_parser("collect")
    obs.add_argument("--pair", choices=(1, 2, 3), type=int, required=True)
    obs.add_argument("--arm", choices=("baseline", "candidate"), required=True)
    obs.add_argument(
        "--executable",
        type=Path,
        default=Path("/Applications/Retrace.app/Contents/MacOS/Retrace"),
    )
    obs.add_argument(
        "--context-db",
        type=Path,
        help="Explicit opt-in to read only committed recorder clock metadata",
    )
    obs.add_argument("--seconds", default=3600, type=int)
    obs.add_argument("--protocol-sha256", required=True)
    obs.add_argument(
        "--configuration-sha256",
        help="Fingerprint of this arm's settings, required for same-image comparisons",
    )
    obs.add_argument("--output", type=Path, required=True, help="New private directory")
    comp = cmds.add_parser("compare")
    comp.add_argument("runs", type=Path, nargs=6)
    comp.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.command == "collect":
            if not 1 <= args.seconds <= 3600:
                parser.error(
                    "Use 1 through 3600 seconds. Short observations cannot qualify."
                )
            collect(args)
            print("Recorded private measurements.")
            return 0
        result = compare([cpu.read_json(p) for p in args.runs])
        out = cpu.private_directory(args.output)
        try:
            cpu.write_private_json(out, "comparison.json", result)
        finally:
            os.close(out)
        print(result["status"])
        return 0 if result["status"] == "within_target" else 2
    except ERRORS as error:
        parser.exit(2, f"Measurement unavailable ({type(error).__name__}): {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
