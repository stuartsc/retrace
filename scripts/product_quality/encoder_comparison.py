"""Compare the stock and reuse receipts from two fresh public speech fixture runs."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from decimal import Decimal
import json
from pathlib import Path
import re
from typing import Iterable

if __package__:
    from . import paced_report as paced
else:
    import paced_report as paced

PARITY_MARKER = "RETRACE_REVIEW_PARITY"
NATIVE_MARKER = "RETRACE_ENCODER_TEST"
TIMING_MARKER = re.compile(r"whisper_print_timings:\s*encode time")
SHA256 = r"[0-9a-f]{64}"
BOOL = r"true|false"
POSITIVE = r"[1-9][0-9]{0,8}"
MILLISECONDS = r"[0-9]{1,9}\.[0-9]{2}"
PARITY = re.compile(
    rf"{PARITY_MARKER} mode=(?P<mode>baseline|reuse) call=(?P<call>{POSITIVE}) "
    rf"status=(?P<status>ok|cancelled|error) threads=(?P<threads>{POSITIVE}) "
    rf"word_level=(?P<word_level>{BOOL}) prompted=(?P<prompted>{BOOL}) "
    rf"language_hint=(?P<language_hint>{BOOL}) reuse=(?P<reuse>{BOOL}|-) "
    rf"elapsed_ms=(?P<elapsed>[0-9]{{1,9}}) pcm_sha256=(?P<pcm>{SHA256}) "
    rf"input_sha256=(?P<input>{SHA256}) output_sha256=(?P<output>{SHA256}|-)"
)
NATIVE = re.compile(rf"{NATIVE_MARKER} reuse=({BOOL}) prompt=({BOOL})")
TIMING = re.compile(
    rf"{TIMING_MARKER.pattern}\s*=\s*({MILLISECONDS}) ms\s*/\s*"
    rf"({POSITIVE}) runs\s*\(\s*({MILLISECONDS}) ms per run\s*\)"
)


class ReceiptError(Exception):
    """A malformed or missing receipt."""


class ComparisonError(Exception):
    """A well-formed receipt that prevents comparison."""


@dataclass(frozen=True)
class Call:
    # Full input hash also binds permit, explicit request, prompt and language values.
    identity: tuple[str, ...]
    output: str
    status: str
    expected_eligible: bool
    reuse: str
    prompted: str
    elapsed_ms: int


@dataclass(frozen=True)
class NativeTiming:
    reuse: str
    prompted: str
    runs: int
    elapsed_ms: Decimal


def parse_calls(lines: Iterable[str], mode: str) -> list[Call]:
    calls = []
    for line in lines:
        line = line.strip()
        if not line.startswith(PARITY_MARKER):
            continue
        match = PARITY.fullmatch(line)
        if match is None:
            raise ReceiptError("invalid_parity_receipt")
        fields = match.groupdict()
        if fields["mode"] != mode or int(fields["call"]) != len(calls) + 1:
            raise ReceiptError("invalid_mode_or_call_sequence")
        if (fields["status"] == "ok") != (fields["output"] != "-"):
            raise ReceiptError("invalid_status_or_output")
        identity = tuple(fields[key] for key in (
            "input", "pcm", "threads", "word_level", "prompted", "language_hint"
        ))
        # The public Turbo fixture sends only background review requests.
        eligible = fields["word_level"] == "true" and fields["language_hint"] == "false"
        calls.append(Call(identity, fields["output"], fields["status"], eligible,
                          fields["reuse"], fields["prompted"], int(fields["elapsed"])))
    if not calls:
        raise ReceiptError("missing_parity_receipts")
    return calls


def parse_native(lines: Iterable[str]) -> list[NativeTiming]:
    receipts = []
    submission = None
    for line in lines:
        line = line.strip()
        if line.startswith(NATIVE_MARKER):
            match = NATIVE.fullmatch(line)
            if match is None or submission is not None:
                raise ReceiptError("invalid_native_submission")
            submission = match.groups()
        elif TIMING_MARKER.match(line):
            match = TIMING.fullmatch(line)
            if match is None or submission is None:
                raise ReceiptError("unpaired_or_invalid_native_timing")
            elapsed_ms, runs, average_ms = Decimal(match[1]), int(match[2]), Decimal(match[3])
            # Whisper independently rounds the total and per-run mean to two decimals.
            if elapsed_ms <= 0 or abs(elapsed_ms / runs - average_ms) > Decimal("0.01"):
                raise ReceiptError("invalid_native_duration")
            receipts.append(NativeTiming(*submission, runs, elapsed_ms))
            submission = None
    if submission is not None:
        raise ReceiptError("missing_native_timing")
    return receipts


def validate_native(calls: list[Call], receipts: list[NativeTiming]) -> None:
    if len(calls) != len(receipts):
        raise ReceiptError("native_receipt_count_mismatch")
    for call, native in zip(calls, receipts):
        if (call.reuse, call.prompted) != (native.reuse, native.prompted):
            raise ComparisonError("native_submission_mismatch")
        # Swift truncates elapsed time to milliseconds; the native total is rounded.
        if native.elapsed_ms > call.elapsed_ms + Decimal("1.01"):
            raise ReceiptError("native_duration_exceeds_call")


def timings(calls: list[Call], native: list[NativeTiming]) -> dict:
    return {
        "whole_call_time_ms": {
            "total": sum(call.elapsed_ms for call in calls),
            "first_call": calls[0].elapsed_ms,
            "subsequent_calls_total": sum(call.elapsed_ms for call in calls[1:]),
        },
        "native_encoder": {
            "runs": sum(receipt.runs for receipt in native),
            "time_ms": float(sum(receipt.elapsed_ms for receipt in native)),
        },
    }


def compare(
    baseline: list[Call], reuse: list[Call],
    baseline_native: list[NativeTiming] | None = None,
    reuse_native: list[NativeTiming] | None = None,
) -> dict:
    # Ordered equality matches repeated inputs by occurrence and keeps decoder history intact.
    if [call.identity for call in baseline] != [call.identity for call in reuse]:
        raise ComparisonError("ordered_inputs_mismatch")
    if any(call.status != "ok" for call in baseline + reuse):
        raise ComparisonError("unsuccessful_call")
    if [call.output for call in baseline] != [call.output for call in reuse]:
        raise ComparisonError("ordered_outputs_mismatch")
    eligible = sum(call.expected_eligible for call in reuse)
    if eligible == 0:
        raise ComparisonError("no_eligible_reuse_calls")
    if any(call.reuse != "false" for call in baseline) or any(
        call.reuse != ("true" if call.expected_eligible else "false") for call in reuse
    ):
        raise ComparisonError("unexpected_reuse_route")

    summary = {"calls": len(baseline), "eligible_reuse_calls": eligible}
    if baseline_native is None and reuse_native is None:
        return {"status": "parity_only", **summary}
    if baseline_native is None or reuse_native is None:
        raise ReceiptError("both_native_logs_required")
    validate_native(baseline, baseline_native)
    validate_native(reuse, reuse_native)
    for call, stock, trial in zip(reuse, baseline_native, reuse_native):
        # Reuse removes one detection/decoding duplication even for multi-window inputs.
        if stock.runs - trial.runs != int(call.expected_eligible):
            raise ComparisonError("unexpected_native_encoder_runs")
    return {
        "status": "measured",
        **summary,
        "baseline": timings(baseline, baseline_native),
        "reuse": timings(reuse, reuse_native),
    }


def verified_log(log: bytes, native: bytes, mode: str) -> tuple[list[Call], list[NativeTiming]]:
    """Require a completed fixture, its final saved-stage counts and both streams."""
    try:
        paced.verify_xctest(native, paced.REVIEW_REPLAY_TEST)
        out = log.decode("utf-8").splitlines()
        err = native.decode("utf-8").splitlines()
        calls = parse_calls(out, mode)
        # The Swift fixture emits the same content-free receipt immediately
        # after each native block on stderr. Equal prefixes are insufficient.
        markers = [line for line in out if line.startswith(PARITY_MARKER)]
        order = []
        for line in err:
            line = line.strip()
            if line.startswith(NATIVE_MARKER):
                order.append("submit")
            elif TIMING_MARKER.match(line):
                order.append("timing")
            elif line.startswith(PARITY_MARKER):
                order.append(line)
        if order != [entry for receipt in markers for entry in ("submit", "timing", receipt)]:
            raise ReceiptError("different_or_unlinked_runs")
        stages = [line for line in out if line.startswith("PUBLIC_REVIEW ")]
        if len(stages) < 5:
            raise ReceiptError("missing_stage_receipts")
        first = paced.review_categories(stages[0], paced.REVIEW_FIRST)
        count = first["pending_before"]
        if not count or first["status"] != "complete" or first["pending_after"] or first["small_errors"]:
            raise ReceiptError("incomplete_initial_review")
        paced.review_saved_counts(stages[1], "processed", count)
        saved = paced.review_saved_counts(stages[-1], "reviewed", count)
        if paced.review_categories(stages[-2], paced.REVIEW_END)["status"] != "exhausted":
            raise ReceiptError("incomplete_automatic_review")
        last = paced.automatic_turns(stages[2:-2], "exhausted", count)["last_observed_turn"]
        prompted = sum(call.prompted == "true" for call in calls)
        if (last["errors"] or not saved["quality_checked"] or not saved["context_checked"]
                or not 0 < prompted < len(calls) or last["contextual"] != prompted
                or last["unprompted"] != len(calls) - prompted):
            raise ReceiptError("review_counts_do_not_match")
        return calls, parse_native(err)
    except paced.InputError:
        raise ReceiptError("invalid_replay_envelope") from None


class PrivateArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, '{"error":"invalid_arguments"}\n')


def main(argv: list[str] | None = None) -> int:
    parser = PrivateArgumentParser(
        description=__doc__,
        epilog="Use completed runs with the same replay, models and decoder lifecycle. "
               "Only the first call is known to start cold.",
        allow_abbrev=False,
    )
    for mode in ("baseline", "reuse"):
        parser.add_argument(f"--{mode}-stdout", type=Path, required=True,
                            help=f"{mode} run stdout or filtered parity receipts")
        parser.add_argument(f"--{mode}-stderr", type=Path,
                            help=f"{mode} complete replay stderr with PACED_EXIT; provide both or neither")
    args = parser.parse_args(argv)
    try:
        if (args.baseline_stderr is None) != (args.reuse_stderr is None):
            raise ReceiptError("both_native_logs_required")
        def load(mode, stdout, stderr):
            out = paced.read_bounded(stdout, paced.REPLAY_LIMIT)
            if stderr is None:
                return parse_calls(out.decode("utf-8").splitlines(), mode), None
            return verified_log(out, paced.read_bounded(stderr, paced.REPLAY_LIMIT), mode)

        baseline, baseline_native = load("baseline", args.baseline_stdout, args.baseline_stderr)
        reuse, reuse_native = load("reuse", args.reuse_stdout, args.reuse_stderr)
        report = compare(baseline, reuse, baseline_native, reuse_native)
    except ComparisonError as error:
        print(json.dumps({"status": "mismatch", "error": str(error)}))
        return 3
    except ReceiptError as error:
        print(json.dumps({"status": "invalid_receipts", "error": str(error)}))
        return 2
    except (OSError, UnicodeError, paced.InputError):
        print(json.dumps({"status": "invalid_receipts", "error": "unreadable_logs"}))
        return 2
    print(json.dumps(report))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
