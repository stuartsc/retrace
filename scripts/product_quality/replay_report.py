"""Summarise XCTest evidence from an authored warmed or cold live preview replay."""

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
FEED_LATE_THRESHOLD_MS = 200
MINIMUM_RECALL = 0.75
BACKLOG_RECEIPT = (
    "PREVIEW_BACKLOG metadata_only=true quality_model=modelLoadFailed "
    "pending_before=500 pending_after=500 selector_during_feed=20 governed_during_feed=1 sqlite_changes=0"
)
SUITE = "SustainedLivePreviewTests"
WRAPPERS = ("Selected tests", "RetracePackageTests.xctest", SUITE)
COLD_SUITE = "ColdLivePreviewTests"
COLD_CASE = "testColdOnDeviceFallbackKeepsSentenceInteriorsAndEndingsOnBothTracks"
COLD_RECEIPT = "PREVIEW_COLD unprimed=true"
MAX_STAGE_MS = 60_000
MAX_FEED_LATE_MS = ((1 << 64) - 1) // 1_000_000
MAX_TAIL_DRAIN_MS = 500
# Original 16 kHz WAV frame counts. The replay appends two seconds of silence.
PINNED_WAV_FRAMES = {"microphone": 86_274, "system": 78_047}
PINNED_SILENCE_FRAMES = 32_000
CASES = (
    "testProductionStartupWithAuthoredPCM",
    "testWarmedOnDeviceFallbackKeepsSentenceInteriorsAndEndingsOnBothTracks",
)
DECIMAL = r"[0-9]{1,6}(?:\.[0-9]{1,18})?"
COMPLETED = re.compile(r"([1-9][0-9]{0,3}) ([0-9]{1,3})")
TRIAL_NAME = re.compile(r"trial-([1-9][0-9]{0,3})\.log")
CASE = re.compile(
    r"Test Case '-\[AppTests\.(\w+) (\w+)\]' "
    rf"(started\.|(passed|failed|skipped) \({DECIMAL} seconds\)\.)"
)
SUITE_EVENT = re.compile(
    r"Test Suite '([^']+)' (started|passed|failed) at "
    r"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\."
)
SUITE_COUNTS = re.compile(
    rf"Executed (1 test|2 tests), with (?:([0-2]) tests? skipped and )?(?:(1) failure|([0-9]{{1,3}}) failures) "
    rf"\(([0-9]{{1,3}}) unexpected\) in {DECIMAL} \({DECIMAL}\) seconds"
)
STARTUP = re.compile(
    rf"PREVIEW_STARTUP requests_metal=(true|false) required_words=([0-3])/3 elapsed=({DECIMAL}) seconds"
)
REPLAY = re.compile(
    rf"PREVIEW_REPLAY source=(microphone|system) expected=14 recall=({DECIMAL}) "
    rf"ending=(true|false) opening=(true|false) first_controller=(?:Optional\(({DECIMAL}) seconds\)|nil)"
)
INPUT = re.compile(
    r"PREVIEW_INPUT binary=([0-9a-f]{64}) fixtures=(pinned|rendered) model=tiny_c26419bb requests_metal=(true|false)"
)

SERVICE = re.compile(
    r"PREVIEW_SERVICE source=(microphone|system) starts=[0-9]{1,5} completed=[0-9]{1,5} "
    r"results=[0-9]{1,5} displaced=[0-9]{1,5} deferred=[0-9]{1,5} max_inference_ms=[0-9]{1,8}"
)

AUTHORED_TIMING = re.compile(
    r"AUTHORED_TIMING source=(microphone|system) append_ms=([0-9]{1,5}) "
    r"inference_ms=([0-9]{1,5}) max_feed_late_ms=([0-9]{1,14})"
)
TAIL_SOURCE = re.compile(r"TAIL_DELIVERY source=(microphone|system)(?: |$)")
TAIL_DELIVERY = re.compile(
    r"TAIL_DELIVERY source=(microphone|system) target=([0-9]{1,6}) "
    r"at_feed_end=([0-9]{1,6}) measured=([0-9]{1,6}) drain_ms=([0-9]{1,6})"
)


class Stages(NamedTuple):
    append_ms: int
    inference_ms: int
    max_feed_late_ms: int


class Track(NamedTuple):
    recall: float
    tail_retained: bool
    opening_correct: bool
    controller_seconds: float | None


class TailDelivery(NamedTuple):
    target: int
    at_feed_end: int
    measured: int
    drain_ms: int

    def has_valid_offsets(self, pinned_wav_frames: int | None) -> bool:
        if self.target == 0 or self.at_feed_end > self.measured:
            return False
        return pinned_wav_frames is None or (
            self.target == pinned_wav_frames and self.measured <= pinned_wav_frames + PINNED_SILENCE_FRAMES
        )


@dataclass
class Trial:
    started_at: str
    passed: bool
    skipped: bool
    startup: list[tuple[bool, int]]
    tracks: dict[str, Track]
    stages: dict[str, Stages]
    tail_delivery: dict[str, TailDelivery | None]
    unassigned_tail_receipt: bool
    backlog_exercised: bool
    identity: tuple[str, str, bool] | None
    cold: bool = False

    @property
    def measured(self) -> bool:
        return (self.cold or len(self.startup) == 2) and all(
            source in self.tracks and self.tracks[source].controller_seconds is not None
            for source in SOURCES
        )

    @property
    def quality_passed(self) -> bool:
        return self.measured and all(hits == 3 for _, hits in self.startup) and all(
            track.recall >= MINIMUM_RECALL and track.tail_retained and track.opening_correct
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


def parse_xctest_events(events: list[str], *, cold: bool = False) -> tuple[str, bool, bool]:
    suite = COLD_SUITE if cold else SUITE
    wrappers = (*WRAPPERS[:-1], suite)
    cases = (COLD_CASE,) if cold else CASES
    if len(events) != len(wrappers) * 3 + len(cases) * 2:
        raise ValueError

    timestamps = []
    for event, wrapper in zip(events, wrappers):
        match = SUITE_EVENT.fullmatch(event)
        if not match or (match[1], match[2]) != (wrapper, "started"):
            raise ValueError
        timestamps.append(match[3])

    outcomes = []
    case_start = len(wrappers)
    for index, name in enumerate(cases):
        start = CASE.fullmatch(events[case_start + 2 * index])
        finish = CASE.fullmatch(events[case_start + 2 * index + 1])
        if (not start or not finish or start.group(1, 2) != (suite, name) or start[4]
                or finish.group(1, 2) != (suite, name) or not finish[4]):
            raise ValueError
        outcomes.append(finish[4])

    passed = "failed" not in outcomes
    expected_result = "passed" if passed else "failed"
    skipped = outcomes.count("skipped")
    next_event = case_start + len(cases) * 2
    count_groups = set()
    for index, wrapper in enumerate(reversed(wrappers)):
        finish = SUITE_EVENT.fullmatch(events[next_event + 2 * index])
        counts = SUITE_COUNTS.fullmatch(events[next_event + 2 * index + 1])
        if (not finish or not counts or (finish[1], finish[2]) != (wrapper, expected_result)
                or counts[1] != ("1 test" if cold else "2 tests")):
            raise ValueError
        _, reported_skips_text, singular_failure, plural_failures, unexpected_text = counts.groups()
        reported_skips = int(reported_skips_text or 0)
        failures = int(singular_failure or plural_failures)
        unexpected = int(unexpected_text)
        if reported_skips != skipped or failures < outcomes.count("failed") or unexpected > failures:
            raise ValueError
        if passed and failures != 0:
            raise ValueError
        count_groups.add((reported_skips, failures, unexpected))
        timestamps.append(finish[3])
    if len(count_groups) != 1 or timestamps != sorted(timestamps):
        raise ValueError
    return timestamps[case_start - 1], passed, bool(skipped)


def parse_trial(log: str, *, cold: bool = False) -> Trial:
    xctest_events = []
    startup = []
    tracks = {}
    stages = {}
    tail_delivery = {}
    unassigned_tail_receipt = False
    backlog = False
    unprimed = False
    services = set()
    identity = None
    for line in log.splitlines():
        # XCTest can flush the Swift stdout receipts after all suite closures.
        event = line.lstrip()
        if event.startswith(("Test Suite ", "Test Case ", "Executed ")):
            xctest_events.append(event)
        elif event.startswith("PREVIEW_COLD"):
            if not cold or unprimed or line != COLD_RECEIPT:
                raise ValueError
            unprimed = True
        elif cold and not unprimed and event.startswith(("PREVIEW_", "AUTHORED_TIMING")):
            raise ValueError
        elif event.startswith("PREVIEW_SERVICE"):
            match = SERVICE.fullmatch(line)
            if not match or match[1] in services:
                raise ValueError
            services.add(match[1])
        elif event.startswith("PREVIEW_INPUT"):
            match = INPUT.fullmatch(line)
            if identity is not None or not match:
                raise ValueError
            identity = match[1], match[2], match[3] == "true"
        elif event.startswith("PREVIEW_BACKLOG"):
            if backlog or line != BACKLOG_RECEIPT:
                raise ValueError
            backlog = True
        elif event.startswith("TAIL_DELIVERY"):
            source = TAIL_SOURCE.match(event)
            if source is None:
                unassigned_tail_receipt = True
                continue
            name = source[1]
            # An early tail cannot establish a cold delivery. The other
            # measurements still count if the cold marker itself is valid.
            match = None if cold and not unprimed else TAIL_DELIVERY.fullmatch(line)
            tail_delivery[name] = TailDelivery(*map(int, match.groups()[1:])) if (
                match and name not in tail_delivery
            ) else None
        elif event.startswith("AUTHORED_TIMING"):
            match = AUTHORED_TIMING.fullmatch(line)
            if not match or match[1] in stages:
                raise ValueError
            timing = Stages(*map(int, match.groups()[1:]))
            if max(timing.append_ms, timing.inference_ms) > MAX_STAGE_MS or timing.max_feed_late_ms > MAX_FEED_LATE_MS:
                raise ValueError
            stages[match[1]] = timing
        elif event.startswith("PREVIEW_STARTUP"):
            match = STARTUP.fullmatch(line)
            if cold or not match or len(startup) == 2:
                raise ValueError
            startup.append((match[1] == "true", int(match[2])))
        elif event.startswith("PREVIEW_REPLAY"):
            match = REPLAY.fullmatch(line)
            if not match or match[1] in tracks:
                raise ValueError
            recall = float(match[2])
            if not 0 <= recall <= 1 or not math.isclose(recall * 14, round(recall * 14), abs_tol=1e-12):
                raise ValueError
            tracks[match[1]] = Track(recall, match[3] == "true", match[4] == "true", float(match[5]) if match[5] else None)
        elif cold and event.startswith("PREVIEW_"):
            raise ValueError

    if cold and (not unprimed or services != set(SOURCES)):
        raise ValueError
    started_at, passed, skipped = parse_xctest_events(xctest_events, cold=cold)
    return Trial(started_at, passed, skipped, startup, tracks, stages, tail_delivery,
                 unassigned_tail_receipt, backlog, identity, cold=cold)


def nearest_rank_p95(values: list[int] | list[float]) -> int | float | None:
    return sorted(values)[math.ceil(0.95 * len(values)) - 1] if values else None


def tail_summary(trials: list[tuple[Trial, int | None]], source: str, expected: int) -> dict:
    receipts = []
    invalid = 0
    for trial, _ in trials:
        if source not in trial.tail_delivery:
            continue
        receipt = trial.tail_delivery[source]
        pinned = trial.identity is not None and trial.identity[1] == "pinned"
        if receipt is None or not receipt.has_valid_offsets(PINNED_WAV_FRAMES[source] if pinned else None):
            invalid += 1
        else:
            receipts.append(receipt)
    return {
        "tail_delivery_receipt_trials": len(receipts),
        "missing_tail_delivery_receipt_trials": expected - len(receipts) - invalid,
        "invalid_tail_delivery_receipt_trials": invalid,
        "tail_ready_by_feed_end_trials": sum(receipt.at_feed_end >= receipt.target for receipt in receipts),
        "tail_ready_after_bounded_drain_trials": sum(
            receipt.at_feed_end < receipt.target <= receipt.measured and receipt.drain_ms <= MAX_TAIL_DRAIN_MS
            for receipt in receipts
        ),
        "tail_not_delivered_trials": sum(receipt.measured < receipt.target for receipt in receipts),
        "tail_drain_over_limit_trials": sum(receipt.drain_ms > MAX_TAIL_DRAIN_MS for receipt in receipts),
    }


def track_summary(trials: list[tuple[Trial, int | None]], source: str, expected: int) -> dict:
    observations = [(trial.tracks[source], exit_code) for trial, exit_code in trials if source in trial.tracks]
    recalls = [track.recall for track, _ in observations]
    timings = [track.controller_seconds for track, _ in observations if track.controller_seconds is not None]
    stages = [trial.stages[source] for trial, _ in trials if source in trial.stages]
    feed_delays = [timing.max_feed_late_ms for timing in stages]
    complete_feed_evidence_trials = sum(
        code is not None and trial.passed == (code == 0) and not trial.skipped
        and source in trial.stages and source in trial.tracks
        and trial.tracks[source].controller_seconds is not None
        for trial, code in trials
    )
    return {
        "observed_trials": len(observations),
        "missing_track_trials": expected - len(observations),
        "measured_controller_trials": len(timings),
        "missing_controller_trials": expected - len(timings),
        "failed_trials_with_controller_timing": sum(
            track.controller_seconds is not None and code not in (None, 0) for track, code in observations
        ),
        "controller_seconds_p95_nearest_rank": nearest_rank_p95(timings),
        "authored_stage_timing_trials": len(stages),
        "missing_authored_stage_timing_trials": expected - len(stages),
        "authored_stage_p95_nearest_rank": {
            field: nearest_rank_p95([getattr(timing, field) for timing in stages]) for field in Stages._fields
        },
        # Swift truncates nanoseconds to milliseconds, so a receipt of 200
        # cannot prove the injection delay met the paced replay's 200 ms ceiling.
        "authored_feed_late_threshold_ms": FEED_LATE_THRESHOLD_MS,
        "authored_feed_late_trials": sum(delay >= FEED_LATE_THRESHOLD_MS for delay in feed_delays),
        "max_authored_feed_late_ms": max(feed_delays, default=None),
        "incomplete_authored_feed_evidence_trials": expected - complete_feed_evidence_trials,
        "minimum_word_recall": min(recalls) if recalls else None,
        "median_word_recall": median(recalls) if recalls else None,
        "correct_opening_trials": sum(track.opening_correct for track, _ in observations),
        "tail_retained_trials": sum(track.tail_retained for track, _ in observations),
        "tail_coverage": sum(track.tail_retained for track, _ in observations) / expected,
        **tail_summary(trials, source, expected),
    }


def make_report(directory: Path, expected: int, *, cold: bool = False) -> dict:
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
            trial = parse_trial(read_regular_file(directory / f"trial-{trial_id}.log", 1024 * 1024), cold=cold)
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
        if trial.unassigned_tail_receipt:
            problems["invalid_tail_delivery_receipts"] += 1
        trials.append((trial, code))

    startup = [check for trial, _ in trials for check in trial.startup]
    expected_startup_checks = expected * 2
    complete_statuses = expected_ids.intersection(dispositions) - invalid_ids
    missing_statuses = expected - len(complete_statuses)
    failed_runs = sum(dispositions[trial_id] != 0 for trial_id in complete_statuses)
    measured_runs = sum(trial.measured for trial, _ in trials)
    tracks = {source: track_summary(trials, source, expected) for source in SOURCES}
    late_feed = any(summary["authored_feed_late_trials"] for summary in tracks.values())
    incomplete_feed_evidence = any(summary["incomplete_authored_feed_evidence_trials"] for summary in tracks.values())
    withhold_timing = late_feed or incomplete_feed_evidence
    incomplete_tail_receipts = "invalid_tail_delivery_receipts" in problems or any(
        summary["missing_tail_delivery_receipt_trials"] or summary["invalid_tail_delivery_receipt_trials"]
        for summary in tracks.values()
    )

    gate_failures = set(problems)
    backlog_trials = sum(trial.backlog_exercised for trial, _ in trials)
    if backlog_trials != expected:
        gate_failures.add("missing_backlog_and_worker_fault_evidence")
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
    identities = {trial.identity for trial, _ in trials}
    rendered = any(item is not None and item[1] == "rendered" for item in identities)
    identity = next(iter(identities)) if len(identities) == 1 else None
    if identity is None or identity[1] != "pinned":
        gate_failures.add("missing_mixed_or_unpinned_inputs")
    elif any(profile[-1] != identity[2] for profile in profiles):
        gate_failures.add("decoder_changed_during_replay")
    for source, summary in tracks.items():
        for problem in ("missing_tail_delivery_receipt", "invalid_tail_delivery_receipt",
                        "tail_not_delivered", "tail_drain_over_limit"):
            if summary[f"{problem}_trials"]:
                gate_failures.add(f"{source}_{problem}")
        if summary["missing_authored_stage_timing_trials"]:
            gate_failures.add(f"{source}_missing_authored_stage_timing")
        if summary["authored_feed_late_trials"]:
            gate_failures.add(f"{source}_authored_feed_too_late")
        if summary["incomplete_authored_feed_evidence_trials"]:
            gate_failures.add(f"{source}_incomplete_authored_feed_evidence")
        # Both sources use the same paced loop and controller. Keep the cohort
        # intact instead of comparing timings from a subset of its repetitions.
        if withhold_timing:
            summary["controller_seconds_p95_nearest_rank"] = None
            summary["authored_stage_p95_nearest_rank"] = dict.fromkeys(Stages._fields)
        p95 = summary["controller_seconds_p95_nearest_rank"]
        if p95 is not None and p95 >= CONTROLLER_LIMIT_SECONDS:
            gate_failures.add(f"{source}_controller_p95_limit")

    return {
        "evidence_scope": "authored_synthetic_sustained_live_preview",
        "replay_mode": "cold_fresh_process" if cold else "warmed",
        "controller_time_origin": "start_of_fixture_stream_including_leading_silence",
        "installed_ui_measured": False,
        "test_executable_sha256": identity[0] if identity else None,
        "fixture_mode": identity[1] if identity else None,
        "requests_metal_during_replay": identity[2] if identity else None,
        "diagnostic_only": expected < EXPECTED_TRIALS or rendered or incomplete_tail_receipts or withhold_timing,
        "timing_aggregates_withheld_for_late_feed": late_feed,
        "timing_aggregates_withheld_for_incomplete_feed_evidence": incomplete_feed_evidence,
        "private_queue_and_absent_quality_model": {
            "trials_with_500_pending_and_no_changes": backlog_trials,
            "pending_fixtures_are_metadata_only": True,
            "live_worker_process_measured": False,
        },
        "passed": expected >= EXPECTED_TRIALS and not gate_failures,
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
        "startup_model_word_coverage": {"status": "not_applicable"} if cold else {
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
    parser.add_argument("--cold", action="store_true", help="require the unprimed cold replay suite")
    args = parser.parse_args()
    report = make_report(args.trial_directory, args.expected, cold=args.cold)
    print(json.dumps(report, sort_keys=True, allow_nan=False))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
