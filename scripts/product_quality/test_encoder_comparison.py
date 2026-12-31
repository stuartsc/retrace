from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from encoder_comparison import ComparisonError, ReceiptError, compare, main, parse_calls, parse_native, verified_log


def parity(mode, call, *, input_digit="1", output_digit="2", prompted="false",
           language_hint="false", reuse=None, elapsed=300, status="ok"):
    if reuse is None:
        reuse = "true" if mode == "reuse" and language_hint == "false" else "false"
    output = output_digit * 64 if status == "ok" else "-"
    return (
        f"RETRACE_REVIEW_PARITY mode={mode} call={call} status={status} threads=1 "
        f"word_level=true prompted={prompted} language_hint={language_hint} "
        f"reuse={reuse} elapsed_ms={elapsed} pcm_sha256={'3' * 64} "
        f"input_sha256={input_digit * 64} output_sha256={output}\n"
    )


def native(reuse, runs, *, prompted="false", total=100):
    return [
        f"RETRACE_ENCODER_TEST reuse={reuse} prompt={prompted}",
        f"whisper_print_timings:   encode time = {total:.2f} ms /     {runs} runs "
        f"( {total / runs:.2f} ms per run)",
    ]


class EncoderComparisonTests(unittest.TestCase):
    def test_pairs_repeated_inputs_by_occurrence_and_splits_timings(self):
        baseline = parse_calls([
            "unrelated text",
            parity("baseline", 1, elapsed=500),
            parity("baseline", 2, output_digit="4"),
            parity("baseline", 3, input_digit="5", language_hint="true", prompted="true"),
        ], "baseline")
        reuse = parse_calls([
            parity("reuse", 1, elapsed=350),
            parity("reuse", 2, output_digit="4", elapsed=200),
            parity("reuse", 3, input_digit="5", language_hint="true", prompted="true"),
        ], "reuse")
        report = compare(
            baseline, reuse,
            parse_native(native("false", 2, total=200) + native("false", 3) +
                         native("false", 1, prompted="true")),
            parse_native(native("true", 1) + native("true", 2, total=60) +
                         native("false", 1, prompted="true")),
        )
        self.assertEqual(report, {
            "status": "measured", "calls": 3, "eligible_reuse_calls": 2,
            "baseline": {
                "whole_call_time_ms": {"total": 1100, "first_call": 500, "subsequent_calls_total": 600},
                "native_encoder": {"runs": 6, "time_ms": 400.0},
            },
            "reuse": {
                "whole_call_time_ms": {"total": 850, "first_call": 350, "subsequent_calls_total": 500},
                "native_encoder": {"runs": 4, "time_ms": 260.0},
            },
        })

    def test_reordered_inputs_failed_calls_and_swapped_occurrences_block_comparison(self):
        baseline = [
            parity("baseline", 1),
            parity("baseline", 2, input_digit="4"),
            parity("baseline", 3, output_digit="5"),
        ]
        for other, reason in (
            ([parity("reuse", 1, input_digit="4"), parity("reuse", 2),
              parity("reuse", 3, output_digit="5")], "ordered_inputs_mismatch"),
            ([parity("reuse", 1, output_digit="5"), parity("reuse", 2, input_digit="4"),
              parity("reuse", 3)], "ordered_outputs_mismatch"),
            ([parity("reuse", 1, status="cancelled", reuse="-"), parity("reuse", 2, input_digit="4"),
              parity("reuse", 3, output_digit="5")], "unsuccessful_call"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(ComparisonError, reason):
                compare(parse_calls(baseline, "baseline"), parse_calls(other, "reuse"))

    def test_bad_routes_and_no_eligible_calls(self):
        for language_hint, flag, reason in (
            ("false", "false", "unexpected_reuse_route"),
            ("true", "false", "no_eligible_reuse_calls"),
        ):
            with self.subTest(language_hint=language_hint), self.assertRaisesRegex(ComparisonError, reason):
                compare(
                    parse_calls([parity("baseline", 1, language_hint=language_hint)], "baseline"),
                    parse_calls([parity("reuse", 1, language_hint=language_hint, reuse=flag)], "reuse"),
                )
        with self.assertRaisesRegex(ComparisonError, "unexpected_reuse_route"):
            compare(
                parse_calls([parity("baseline", 1), parity("baseline", 2, language_hint="true")], "baseline"),
                parse_calls([parity("reuse", 1), parity("reuse", 2, language_hint="true", reuse="true")], "reuse"),
            )

    def test_rejects_malformed_missing_and_out_of_sequence_parity_receipts(self):
        for lines, reason in (
            ([], "missing_parity_receipts"),
            ([parity("reuse", 1)], "invalid_mode_or_call_sequence"),
            ([parity("baseline", 2)], "invalid_mode_or_call_sequence"),
            ([parity("baseline", 1).replace("threads=1", "threads=0")], "invalid_parity_receipt"),
            ([parity("baseline", 1).replace("status=ok", "status=error")], "invalid_status_or_output"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(ReceiptError, reason):
                parse_calls(lines, "baseline")

    def test_rejects_unpaired_invalid_and_impossible_native_receipts(self):
        lines = native("false", 2)
        for bad, reason in (
            (lines[:1], "missing_native_timing"),
            (lines[1:], "unpaired_or_invalid_native_timing"),
            (lines[:1] * 2 + lines[1:], "invalid_native_submission"),
            ([lines[0], lines[1].replace("2 runs", "0 runs")], "unpaired_or_invalid_native_timing"),
            ([lines[0], lines[1].replace("50.00", "60.00")], "invalid_native_duration"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(ReceiptError, reason):
                parse_native(bad)

        baseline = parse_calls([parity("baseline", 1)], "baseline")
        reuse = parse_calls([parity("reuse", 1)], "reuse")
        with self.assertRaisesRegex(ReceiptError, "native_duration_exceeds_call"):
            compare(baseline, reuse, parse_native(native("false", 2, total=350)), parse_native(native("true", 1)))
        with self.assertRaisesRegex(ReceiptError, "native_receipt_count_mismatch"):
            compare(baseline, reuse, [], parse_native(native("true", 1)))
        with self.assertRaisesRegex(ComparisonError, "native_submission_mismatch"):
            compare(baseline, reuse, parse_native(lines), parse_native(native("true", 1, prompted="true")))
        with self.assertRaisesRegex(ComparisonError, "unexpected_native_encoder_runs"):
            compare(baseline, reuse, parse_native(lines), parse_native(native("true", 2)))

    def test_matching_errors_still_block_comparison(self):
        baseline = parse_calls([parity("baseline", 1, reuse="-", status="error")], "baseline")
        reuse = parse_calls([parity("reuse", 1, reuse="-", status="error")], "reuse")
        with self.assertRaisesRegex(ComparisonError, "unsuccessful_call"):
            compare(baseline, reuse)

    def test_requires_the_same_completed_review_on_both_streams(self):
        from test_paced_report import test_envelope
        from paced_report import REVIEW_REPLAY_TEST

        reads = [parity("baseline", 1).strip(), parity("baseline", 2, prompted="true").strip()]
        turns = [
            "PUBLIC_REVIEW stage=first status=complete pending_before=2 pending_after=0 recovery_recordings=0 small_readings=2 small_errors=0",
            "PUBLIC_REVIEW stage=processed first_pass=2 quality_checked=0 context_checked=0 retained_excerpts=2",
            reads[0],
            "PUBLIC_REVIEW stage=automatic turn=1 turbo_unprompted=1 turbo_contextual=0 turbo_errors=0 ready=false quality_remaining=exhausted context_remaining=eligible",
            reads[1],
            "PUBLIC_REVIEW stage=automatic turn=2 turbo_unprompted=1 turbo_contextual=1 turbo_errors=0 ready=false quality_remaining=exhausted context_remaining=exhausted",
            "PUBLIC_REVIEW stage=automatic status=exhausted",
            "PUBLIC_REVIEW stage=reviewed first_pass=2 quality_checked=1 context_checked=1 retained_excerpts=2",
        ]
        stderr = test_envelope(REVIEW_REPLAY_TEST)
        stderr[4:4] = [*native("false", 2), reads[0], *native("false", 2, prompted="true"), reads[1]]
        log = "\n".join(turns).encode()
        err = "\n".join(stderr).encode()
        calls, stats = verified_log(log, err, "baseline")
        self.assertEqual((len(calls), len(stats)), (2, 2))
        for incomplete, wrong in [
            (log, err.replace(b"PACED_EXIT 0", b"PACED_EXIT 1")),
            (log, err.replace(b"elapsed_ms=300", b"elapsed_ms=301")),
            (log, err.replace(reads[1].encode(), b"")),
            (log.replace(b"status=exhausted", b"status=deferred"), err),
            (log.replace(b"context_checked=1", b"context_checked=0"), err),
            (log.replace(b"turbo_contextual=1", b"turbo_contextual=0"), err),
            (log.split(b"stage=reviewed")[0], err),
        ]:
            with self.subTest(missing=len(incomplete), other=len(wrong)), self.assertRaises(ReceiptError):
                verified_log(incomplete, wrong, "baseline")

    def test_cli_keeps_reports_content_free(self):
        with TemporaryDirectory() as folder:
            baseline = Path(folder, "private-a")
            reuse = Path(folder, "private-b")
            baseline.write_text(parity("baseline", 1))
            reuse.write_text(parity("reuse", 1))
            args = ["--baseline-stdout", str(baseline), "--reuse-stdout", str(reuse)]
            output = StringIO()
            with redirect_stdout(output):
                status = main(args)
            self.assertEqual(status, 0)
            self.assertEqual(json.loads(output.getvalue()), {
                "status": "parity_only", "calls": 1, "eligible_reuse_calls": 1,
            })

            reuse.write_text(parity("reuse", 1, output_digit="6") + "private transcript\n")
            output = StringIO()
            with redirect_stdout(output):
                status = main(args)
            self.assertEqual(status, 3)
            self.assertEqual(json.loads(output.getvalue()), {
                "status": "mismatch", "error": "ordered_outputs_mismatch",
            })
            self.assertNotIn("private", output.getvalue())

            output = StringIO()
            with redirect_stdout(output):
                status = main(args + ["--baseline-stderr", str(baseline)])
            self.assertEqual(status, 2)
            self.assertEqual(json.loads(output.getvalue()), {
                "status": "invalid_receipts", "error": "both_native_logs_required",
            })


if __name__ == "__main__":
    unittest.main()
