"""Summarise XCTest evidence from the authored SustainedLivePreviewTests replay."""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import stat
from statistics import median
from typing import NamedTuple

SOURCES = ("microphone", "system")
EXPECTED_TRIALS = 20
CONTROLLER_LIMIT_SECONDS = 2.0
MINIMUM_RECALL = 0.75
SUITE = "SustainedLivePreviewTests"
CASES = (
    "testProductionStartupWithAuthoredPCM",
    "testWarmedOnDeviceFallbackKeepsSentenceInteriorsAndEndingsOnBothTracks",
)
DECIMAL = r"[0-9]{1,6}(?:\.[0-9]{1,18})?"
COMPLETED = re.compile(r"([1-9][0-9]{0,3}) ([0-9]{1,3})")
TRIAL_NAME = re.compile(r"trial-([1-9][0-9]{0,3})\.log")
CASE = re.compile(
    rf"Test Case '-\[AppTests\.{SUITE} (\w+)\]' "
    rf"(started\.|(passed|failed|skipped) \({DECIMAL} seconds\)\.)"
)
SUITE_START = re.compile(
    rf"Test Suite '{SUITE}' started at (\d{{4}}-\d{{2}}-\d{{2}} \d{{2}}:\d{{2}}:\d{{2}}\.\d{{3}})\."
)
SUITE_FINISH = re.compile(
    rf"Test Suite '{SUITE}' (passed|failed) at \d{{4}}-\d{{2}}-\d{{2}} \d{{2}}:\d{{2}}:\d{{2}}\.\d{{3}}\."
)
STARTUP = re.compile(
    rf"PREVIEW_STARTUP requests_metal=(true|false) required_words=([0-3])/3 elapsed=({DECIMAL}) seconds"
)
REPLAY = re.compile(
    rf"PREVIEW_REPLAY source=(microphone|system) expected=14 recall=({DECIMAL}) "
    rf"ending=(true|false) first_controller=(?:Optional\(({DECIMAL}) seconds\)|nil)"
)


class Track(NamedTuple):
    recall: float
    tail_retained: bool
    controller_seconds: float | None


@dataclass
class Trial:
    started_at: str
    passed: bool
    skipped: bool
    startup: list[tuple[bool, int]]
    tracks: dict[str, Track]

    @property
    def measured(self) -> bool:
        return len(self.startup) == 2 and all(
            source in self.tracks and self.tracks[source].controller_seconds is not None
            for source in SOURCES
        )

    @property
    def quality_passed(self) -> bool:
        return self.measured and all(hits == 3 for _, hits in self.startup) and all(
            track.recall >= MINIMUM_RECALL and track.tail_retained
            for track in self.tracks.values()
        )


def read_regular_file(path: Path, limit: int) -> str:
    """Read only bounded regular receipts. Do not follow receipt symlinks."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        metadata = os.fstat(stream.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > limit:
            raise ValueError
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError
    return data.decode("utf-8")


def parse_trial(log: str) -> Trial:
    starts = []
    finishes = []
    case_events = []
    startup = []
    tracks = {}
    for line in log.splitlines():
        if line.startswith(f"Test Suite '{SUITE}'"):
            if match := SUITE_START.fullmatch(line):
                starts.append(match[1])
            elif match := SUITE_FINISH.fullmatch(line):
                finishes.append(match[1])
            else:
                raise ValueError
        elif line.startswith("Test Suite ") and not line.startswith(
            ("Test Suite 'Selected tests' ", "Test Suite 'RetracePackageTests.xctest' ")
        ):
            raise ValueError
        elif line.startswith("Test Case "):
            match = CASE.fullmatch(line)
            if not match or match[1] not in CASES:
                raise ValueError
            case_events.append((match[1], match[3] or "started"))
        elif line.startswith("PREVIEW_STARTUP"):
            match = STARTUP.fullmatch(line)
            if not match or len(startup) == 2:
                raise ValueError
            startup.append((match[1] == "true", int(match[2])))
        elif line.startswith("PREVIEW_REPLAY"):
            match = REPLAY.fullmatch(line)
            if not match or match[1] in tracks:
                raise ValueError
            recall = float(match[2])
            if not 0 <= recall <= 1 or not math.isclose(recall * 14, round(recall * 14), abs_tol=1e-12):
                raise ValueError
            tracks[match[1]] = Track(recall, match[3] == "true", float(match[4]) if match[4] else None)

    if len(starts) != 1 or len(finishes) != 1 or len(case_events) != 4:
        raise ValueError
    for index, name in enumerate(CASES):
        start, finish = case_events[2 * index:2 * index + 2]
        if start != (name, "started") or finish[0] != name or finish[1] == "started":
            raise ValueError
    case_failed = any(outcome == "failed" for _, outcome in case_events)
    if case_failed != (finishes[0] == "failed"):
        raise ValueError
    skipped = any(outcome == "skipped" for _, outcome in case_events)
    return Trial(starts[0], finishes[0] == "passed", skipped, startup, tracks)


def track_summary(trials: list[tuple[Trial, int | None]], source: str, expected: int) -> dict:
    observations = [(trial.tracks[source], exit_code) for trial, exit_code in trials if source in trial.tracks]
    recalls = [track.recall for track, _ in observations]
    timings = sorted(track.controller_seconds for track, _ in observations if track.controller_seconds is not None)
    return {
        "observed_trials": len(observations),
        "missing_track_trials": expected - len(observations),
        "measured_controller_trials": len(timings),
        "missing_controller_trials": expected - len(timings),
        "failed_trials_with_controller_timing": sum(
            track.controller_seconds is not None and code not in (None, 0) for track, code in observations
        ),
        "controller_seconds_p95_nearest_rank": timings[math.ceil(0.95 * len(timings)) - 1] if timings else None,
        "minimum_word_recall": min(recalls) if recalls else None,
        "median_word_recall": median(recalls) if recalls else None,
        "tail_retained_trials": sum(track.tail_retained for track, _ in observations),
        "tail_coverage": sum(track.tail_retained for track, _ in observations) / expected,
    }


def make_report(directory: Path, expected: int) -> dict:
    problems = Counter()
    expected_ids = set(range(1, expected + 1))
    dispositions = {}
    invalid_ids = set()
    try:
        for line in read_regular_file(directory / "completed", 64 * 1024).splitlines():
            match = COMPLETED.fullmatch(line)
            if not match or int(match[1]) not in expected_ids or int(match[2]) > 255:
                problems["invalid_completion_rows"] += 1
                continue
            trial_id, exit_code = map(int, match.groups())
            if trial_id in dispositions:
                invalid_ids.add(trial_id)
                problems["duplicate_completion_rows"] += 1
            dispositions[trial_id] = exit_code
    except (OSError, ValueError):
        problems["unreadable_completion_file"] += 1

    try:
        for entry in directory.iterdir():
            if entry.name.startswith("trial-") and entry.suffix == ".log":
                match = TRIAL_NAME.fullmatch(entry.name)
                if not match or int(match[1]) not in expected_ids:
                    problems["unexpected_trial_logs"] += 1
    except OSError:
        problems["unreadable_trial_directory"] += 1

    evidence = {}
    start_counts = Counter()
    for trial_id in sorted(expected_ids):
        try:
            trial = parse_trial(read_regular_file(directory / f"trial-{trial_id}.log", 1024 * 1024))
        except FileNotFoundError:
            problems["missing_trial_logs"] += 1
        except (OSError, ValueError):
            problems["invalid_trial_logs"] += 1
        else:
            evidence[trial_id] = trial
            start_counts[trial.started_at] += 1

    trials = []
    for trial_id, trial in evidence.items():
        if start_counts[trial.started_at] != 1:
            problems["duplicate_trial_logs"] += 1
            continue
        code = dispositions.get(trial_id) if trial_id not in invalid_ids else None
        if code is not None and trial.passed != (code == 0):
            problems["conflicting_trial_statuses"] += 1
        trials.append((trial, code))

    startup = [check for trial, _ in trials for check in trial.startup]
    expected_startup_checks = expected * 2
    complete_statuses = expected_ids.intersection(dispositions) - invalid_ids
    missing_statuses = expected - len(complete_statuses)
    failed_runs = sum(dispositions[trial_id] != 0 for trial_id in complete_statuses)
    measured_runs = sum(trial.measured for trial, _ in trials)
    tracks = {source: track_summary(trials, source, expected) for source in SOURCES}

    gate_failures = set(problems)
    if missing_statuses or measured_runs != expected:
        gate_failures.add("incomplete_trial_evidence")
    if failed_runs:
        gate_failures.add("failed_trials")
    if any(trial.skipped for trial, _ in trials):
        gate_failures.add("skipped_fixture_tests")
    if any(not trial.quality_passed for trial, _ in trials):
        gate_failures.add("fixture_quality_shortfall")
    # A cohort compares a single startup backend profile. Keep both profiles in
    # the report for diagnosis if a batch spans a backend change.
    profiles = {tuple(metal for metal, _ in trial.startup) for trial, _ in trials if len(trial.startup) == 2}
    if len(profiles) > 1:
        gate_failures.add("mixed_startup_backend_profiles")
    for source, summary in tracks.items():
        p95 = summary["controller_seconds_p95_nearest_rank"]
        if p95 is not None and p95 >= CONTROLLER_LIMIT_SECONDS:
            gate_failures.add(f"{source}_controller_p95_limit")

    return {
        "evidence_scope": "authored_synthetic_sustained_live_preview",
        "controller_time_origin": "start_of_fixture_stream_including_leading_silence",
        "installed_ui_measured": False,
        "passed": not gate_failures,
        "gate_failures": sorted(gate_failures),
        "input_problems": dict(problems),
        "trials": {
            "expected": expected,
            "completed": len(complete_statuses),
            "missing_completion_status": missing_statuses,
            "failed": failed_runs,
            "measured": measured_runs,
            "missing_measurement": expected - measured_runs,
            "failed_and_measured": sum(trial.measured and code not in (None, 0) for trial, code in trials),
        },
        "startup_model_word_coverage": {
            "checks_expected": expected_startup_checks,
            "checks_observed": len(startup),
            "checks_missing": expected_startup_checks - len(startup),
            "checks_with_all_required_words": sum(hits == 3 for _, hits in startup),
            "required_word_hits": sum(hits for _, hits in startup),
            "required_words_expected": expected_startup_checks * 3,
            "checks_requesting_metal": sum(metal for metal, _ in startup),
            "backend_profiles_observed": len(profiles),
        },
        "tracks": tracks,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trial_directory", type=Path)
    parser.add_argument("--expected", type=int, choices=range(1, 1001), metavar="COUNT", default=EXPECTED_TRIALS)
    args = parser.parse_args()
    report = make_report(args.trial_directory, args.expected)
    print(json.dumps(report, sort_keys=True, allow_nan=False))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
