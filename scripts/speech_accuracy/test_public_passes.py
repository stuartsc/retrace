"""Offline regressions for the pinned public XCTest transcript report."""

from hashlib import sha256
import json
import struct
from unittest import TestCase, mock

from speech_accuracy import public_passes as replay


class PublicPassesTests(TestCase):
    executable_sha256 = sha256(b"synthetic test executable").hexdigest()
    clips = [
        ["vctk_sentences", "a", "Bob took one, not two.", "a.f32", "digest"],
        ["attenuated_45dbfs", "a", "Bob took one, not two.", "a_-45.f32", "digest"],
    ]
    receipt = {
        "version": 1, "corpus_sha256": replay.PCM_SHA256,
        "preview_model_sha256": replay.PREVIEW_MODEL_SHA256, "quality_model_sha256": replay.QUALITY_MODEL_SHA256,
        "test_executable_sha256": executable_sha256, "use_gpu": False, "threads": 1,
    }

    def row(self, index):
        return {
            "index": index, "corpus": replay.PCM_SHA256, "samples": 100,
            "baseline": "Bob took one", "draft": "He took one, not two",
            "quality": "Bob took one, not two", "selected": "Bob took one, not two",
            "decision": "stage=quality reason=correction before=5 after=5 matched=4 "
                        "coveragePct=80 modelConfidencePct=90 gate=eligible",
            "changes_words": True,
            "baseline_ms": 40 + index, "draft_ms": 20 + index, "quality_ms": 80 + index,
        }

    def log(self, rows, case_result="passed", tail="trailing stdout", receipt=None):
        case = replay.CASE
        receipt = self.receipt if receipt is None else receipt
        return "\n".join([
            "Test Suite 'Selected tests' started at 2026-12-29 12:34:56.000.",
            "Test Suite 'RetracePackageTests.xctest' started at 2026-12-29 12:34:56.000.",
            "Test Suite 'PublicTranscriptReplayTests' started at 2026-12-29 12:34:56.000.",
            f"Test Case '{case}' started.",
            replay.RECEIPT_PREFIX + json.dumps(receipt),
            *["PUBLIC_REPLAY " + json.dumps(row) for row in rows],
            f"Test Case '{case}' {case_result} (1.000 seconds).",
            "Test Suite 'PublicTranscriptReplayTests' passed at 2026-12-29 12:34:57.000.",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            "Test Suite 'RetracePackageTests.xctest' passed at 2026-12-29 12:34:57.000.",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            "Test Suite 'Selected tests' passed at 2026-12-29 12:34:57.000.",
            "    Executed 1 test, with 0 failures (0 unexpected) in 1.000 (1.000) seconds",
            tail,
        ])

    def parse(self, log, executable_sha256=None):
        with mock.patch.object(replay, "SAMPLE_COUNTS", (100, 100)):
            return replay.parse_log(log, self.executable_sha256 if executable_sha256 is None else executable_sha256)

    def contextual_row(self, index, *, text=None, gate="eligible", prompt_safe=True):
        row = self.row(index)
        row.update(
            samples=replay.SAMPLE_COUNTS[index], context=None, independent_prompt=False,
            baseline="They left the red bag under the stairs.", draft="They left the red bag under the stairs.",
            quality="They left the blue bag under the stairs.", selected="They left the blue bag under the stairs.",
            decision="stage=quality reason=correction before=8 after=8 matched=7 "
                     "coveragePct=87 modelConfidencePct=90 gate=eligible",
        )
        if text is not None:
            row.update(
                decision="stage=quality reason=confidence before=8 after=8 matched=7 "
                         "coveragePct=87 modelConfidencePct=60 gate=keep",
                selected="The spare key stayed under the large planter.",
                draft="The spare key stayed under the large planter.", quality=text, independent_prompt=True,
            )
            reason = "correction" if gate == "eligible" else "confidence"
            confidence = 90 if gate == "eligible" else 60
            row["context"] = {
                "prior_index": index - 1, "text": text, "prompt_safe": prompt_safe, "context_ms": index + 0.25,
                "decision": f"stage=context reason={reason} before=8 after=8 matched=7 "
                            f"coveragePct=87 modelConfidencePct={confidence} gate={gate}",
                "selected": text if gate == "eligible" and prompt_safe else row["selected"],
            }
        return row

    def contextual_rows(self):
        return [self.contextual_row(index) for index in range(len(replay.SAMPLE_COUNTS))]

    def contextual_log(self, rows, **kwargs):
        return self.log(rows, receipt=dict(self.receipt, version=2), **kwargs)

    def test_pcm_conversion_encodes_clamped_int16_and_length_prefix(self):
        samples = [-2, -1, -0.5, 0, 0.5, 1, 2]
        raw = struct.pack("<7f", *samples)
        self.assertEqual(replay.pcm_clip(raw, 7), struct.pack("<I7h", 7, -32767, -32767, -16383, 0,
                                                             16383, 32767, 32767))
        with self.assertRaises(ValueError):
            replay.pcm_clip(struct.pack("<f", float("nan")), 1)
        with self.assertRaises(ValueError):
            replay.pcm_clip(raw[:-1], 7)

    def test_inventory_rejects_reference_changes_reordering_and_missing_rows(self):
        digest = sha256(replay.canonical_json(self.clips)).hexdigest()
        changed = [row[:] for row in self.clips]
        changed[0][2] = "different reference"
        with mock.patch.multiple(replay, INVENTORY_SHA256=digest, SAMPLE_COUNTS=(100, 100)):
            self.assertEqual(replay.validate_inventory(self.clips), self.clips)
            for rows in (changed, self.clips[::-1], self.clips[:1]):
                with self.subTest(rows=rows), self.assertRaisesRegex(ValueError, "inventory"):
                    replay.validate_inventory(rows)

    def test_reads_direct_xctest_log_and_reports_only_grouped_aggregates(self):
        receipt, rows = self.parse(self.log([self.row(0), self.row(1)]))
        report = replay.report(self.clips, rows, receipt)
        self.assertEqual(report["replay_receipt"], self.receipt)
        original = report["cohorts"]["vctk_sentences"]
        quiet = report["cohorts"]["attenuated_45dbfs"]
        self.assertEqual(original["passes"]["baseline"]["wer_percent"], 40.0)
        self.assertEqual(original["passes"]["selected"]["exact_first_word"], 1)
        self.assertEqual(original["passes"]["selected"]["entities_correct"], 1)
        self.assertEqual(original["passes"]["selected"]["numbers_correct"], 2)
        self.assertEqual(original["passes"]["selected"]["negations_correct"], 1)
        self.assertEqual(original["comparisons"]["selected_vs_draft"]["improved"], 1)
        self.assertEqual(original["selection"]["quality_selected"], 1)
        self.assertEqual(original["timing"]["first_clip_ms"]["draft"], 20)
        self.assertIsNone(quiet["timing"]["first_clip_ms"])
        self.assertEqual(quiet["timing"]["subsequent_clips_ms"]["draft"]["median"], 21)
        self.assertNotIn("Bob", json.dumps(report))
        self.assertNotIn("He took", json.dumps(report))
        self.assertNotIn("context_replay", original)
        self.assertNotIn("decision_effects", original)

    def test_accepts_replay_receipt_and_rows_flushed_after_the_xctest_summary(self):
        rows = [self.row(0), self.row(1)]
        lines = self.log(rows).splitlines()
        prefixes = (replay.PREFIX, replay.RECEIPT_PREFIX)
        replay_lines = [line for line in lines if line.startswith(prefixes)]
        other_lines = [line for line in lines if not line.startswith(prefixes)]
        self.assertEqual(self.parse("\n".join(other_lines + replay_lines)), (self.receipt, rows))

    def test_receipt_rejects_missing_repeated_unbound_and_non_strict_metadata(self):
        rows = [self.row(0), self.row(1)]
        log = self.log(rows)
        receipt_line = next(line for line in log.splitlines() if line.startswith(replay.RECEIPT_PREFIX))
        invalid = [
            log.replace(receipt_line + "\n", ""),
            log.replace(receipt_line, receipt_line + "\n" + receipt_line),
            log.replace(receipt_line, receipt_line.replace('"version": 1', '"version": 1, "version": 1')),
            receipt_line + "\n" + log.replace(receipt_line + "\n", ""),
            log.replace(receipt_line + "\n", "") + "\n" + receipt_line,
            self.log(rows, receipt={key: value for key, value in self.receipt.items() if key != "version"}),
            *[self.log(rows, receipt=dict(self.receipt, **change)) for change in (
                {"version": True}, {"version": 2.0}, {"version": 3},
                {"preview_model_sha256": "a" * 64}, {"quality_model_sha256": "b" * 64},
                {"corpus_sha256": "c" * 64}, {"test_executable_sha256": "d" * 64}, {"threads": 2},
                {"threads": 1.0}, {"use_gpu": True}, {"use_gpu": 0}, {"path": "unexpected"},
            )],
        ]
        for log in invalid:
            with self.subTest(log=log), self.assertRaises(ValueError):
                self.parse(log)
        with self.assertRaisesRegex(ValueError, "XCTest executable"):
            self.parse(self.log(rows), executable_sha256="f" * 64)

    def test_v2_reports_final_and_raw_context_with_their_own_denominators(self):
        correct = "The spare key stayed under the small planter."
        other_correct = "We spent the morning at the crowded park."
        degraded = "We spent the morning."
        rows = self.contextual_rows()
        rows[1] = self.contextual_row(1, text=correct)
        rows[2] = self.contextual_row(2, text=other_correct, gate="keep", prompt_safe=False)
        rows[2]["draft"] = rows[2]["selected"] = "We spent the morning at the quiet park."
        rows[2]["context"].update(
            text=degraded, selected=rows[2]["selected"],
            decision="stage=context reason=loss before=8 after=4 matched=4 "
                     "coveragePct=50 modelConfidencePct=90 gate=keep",
        )
        rows[4] = self.contextual_row(4, text=correct, gate="keep")
        rows[5] = self.contextual_row(5, text=correct)
        rows[5].update(context=None, independent_prompt=False)  # Previous reading was unconfirmed.
        receipt, parsed = replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        self.assertEqual(parsed, rows)
        clips = [
            ["vctk_sentences" if index < 23 else replay.COHORTS[index % 2 + 1],
             "Speaker A" if index < 11 else "Speaker B", row["quality"], "unused", "unused"]
            for index, row in enumerate(rows)
        ]
        report = replay.report(clips, parsed, receipt)
        self.assertEqual(receipt, dict(self.receipt, version=2))
        original = report["cohorts"]["vctk_sentences"]["context_replay"]
        quiet = report["cohorts"]["attenuated_45dbfs"]["context_replay"]
        self.assertEqual(original["counts"], {
            "eligible": 4, "ran": 3, "changed": 1, "retained": 2, "missing_independent_prompt": 1,
        })
        self.assertEqual(original["final"]["clips"], 23)
        self.assertEqual(original["final"]["edit_errors"], 3)
        self.assertEqual(original["final_vs_draft"]["improved"], 20)
        self.assertEqual(original["final_vs_selected"], {"improved": 1, "regressed": 0, "tied": 22, "edit_error_delta": -1})
        self.assertEqual(original["context_vs_selected"]["context"]["clips"], 3)
        self.assertEqual(original["context_vs_selected"]["selected"]["edit_errors"], 3)
        self.assertEqual(original["context_vs_selected"]["comparison"], {
            "improved": 2, "regressed": 1, "tied": 0, "edit_error_delta": 1,
        })
        self.assertEqual(original["timing_ms"], {"median": 2.25, "max": 4.25})
        self.assertEqual(quiet["final"]["clips"], 4)
        self.assertTrue(all(count == 0 for count in quiet["counts"].values()))
        self.assertIsNone(quiet["context_vs_selected"])
        self.assertIsNone(quiet["timing_ms"])
        for private_text in (correct, degraded, "Speaker A", "prior_index", "stage=context"):
            self.assertNotIn(private_text, json.dumps(report))

    def test_v2_reports_decision_effects_by_real_attempt_and_reason(self):
        correct = "The spare key stayed under the small planter."
        previous = "The spare key stayed under the large planter."
        rows = self.contextual_rows()
        rows[1] = self.contextual_row(1, text=correct)
        rows[2] = self.contextual_row(2, text=correct)
        rows[2]["context"].update(
            text="The spare key stayed.", prompt_safe=False, selected=previous,
            decision="stage=context reason=loss before=8 after=4 matched=4 "
                     "coveragePct=50 modelConfidencePct=90 gate=keep",
        )
        rows[4] = self.contextual_row(4, text=correct, gate="keep")
        rows[5] = self.contextual_row(5, text=correct)
        rows[5].update(context=None, independent_prompt=False)
        rows[6].update(
            quality=rows[6]["draft"].rstrip("."), selected=rows[6]["draft"], changes_words=False,
            decision="stage=quality reason=equivalent before=8 after=8 matched=8 "
                     "coveragePct=100 modelConfidencePct=90 gate=eligible",
        )
        rows[7] = self.contextual_row(7, text=correct, prompt_safe=False)
        rows[9] = self.contextual_row(9, text=correct, prompt_safe=False)
        rows[9]["context"].update(
            text=previous.rstrip("."), decision="stage=context reason=equivalent before=8 after=8 matched=8 "
                                    "coveragePct=100 modelConfidencePct=90 gate=eligible",
        )
        rows[10].update(
            quality="", selected=rows[10]["draft"],
            decision="stage=quality reason=empty before=8 after=0 matched=0 "
                     "coveragePct=0 modelConfidencePct=na gate=keep",
        )
        rows[13] = self.contextual_row(13, text=correct)
        clips = [
            [replay.COHORTS[0] if i < 23 else replay.COHORTS[1 + i % 2],
             "Speaker A" if i < 11 else "Speaker B", row["quality"] or row["draft"], "unused", "unused"]
            for i, row in enumerate(rows)
        ]
        for index in (3, 7, 13):
            clips[index][2] = rows[index]["draft"]
        receipt, parsed = replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        report = replay.report(clips, parsed, receipt)
        quality = report["cohorts"]["vctk_sentences"]["decision_effects"]["quality"]
        context = report["cohorts"]["vctk_sentences"]["decision_effects"]["context"]

        self.assertEqual(quality["comparator"], "draft")
        self.assertEqual(context["comparator"], "selected")
        self.assertEqual(quality["totals"]["attempted_clips"], 23)
        self.assertEqual(quality["totals"]["reference_words"], 184)
        self.assertEqual(context["totals"], {
            "attempted_clips": 6, "reference_words": 48,
            "comparator_edit_errors": 4, "candidate_edit_errors": 7, "selected_edit_errors": 4,
            "raw_candidate_better": 2, "raw_candidate_worse": 3, "raw_candidate_equal": 1,
            "potential_errors_saved": 2, "potential_errors_introduced": 5,
            "promoted_errors_saved": 1, "promoted_errors_introduced": 1,
            "prevented_errors": 4, "missed_improvement_errors": 1, "prompt_safety_failed_clips": 3,
        })
        accepted_quality = quality["by_outcome"]["accepted"]["correction"]
        self.assertGreater(accepted_quality["promoted_errors_saved"], 0)
        self.assertEqual(accepted_quality["promoted_errors_introduced"], 1)
        self.assertEqual(quality["by_outcome"]["gate_rejected"]["empty"]["prevented_errors"], 8)
        self.assertEqual(quality["by_outcome"]["unchanged"]["equivalent"]["raw_candidate_equal"], 1)
        self.assertEqual(context["by_outcome"]["accepted"]["correction"]["promoted_errors_saved"], 1)
        self.assertEqual(context["by_outcome"]["accepted"]["correction"]["promoted_errors_introduced"], 1)
        self.assertEqual(context["by_outcome"]["gate_rejected"]["loss"]["prevented_errors"], 3)
        self.assertEqual(context["by_outcome"]["gate_rejected"]["loss"]["prompt_safety_failed_clips"], 1)
        self.assertEqual(context["by_outcome"]["gate_rejected"]["confidence"]["missed_improvement_errors"], 1)
        self.assertEqual(context["by_outcome"]["prompt_safety_rejected"]["correction"]["prevented_errors"], 1)
        self.assertEqual(context["by_outcome"]["unchanged"]["equivalent"]["raw_candidate_equal"], 1)

        for stage in (quality, context):
            for key, total in stage["totals"].items():
                with self.subTest(comparator=stage["comparator"], field=key):
                    self.assertEqual(total, sum(
                        counts[key] for reasons in stage["by_outcome"].values() for counts in reasons.values()
                    ))
        quiet_context = report["cohorts"]["attenuated_45dbfs"]["decision_effects"]["context"]
        self.assertTrue(all(count == 0 for count in quiet_context["totals"].values()))
        self.assertEqual(quiet_context["by_outcome"], {})
        for private_text in (correct, previous, "Speaker A", "prior_index", "stage=context", "unused"):
            self.assertNotIn(private_text, json.dumps(report))

    def test_v2_rejects_missing_and_stealth_context_fields_and_failed_replay(self):
        rows = self.contextual_rows()
        missing = [self.contextual_log([{key: value for key, value in rows[0].items() if key != field}, *rows[1:]])
                   for field in ("context", "independent_prompt")]
        for log in (self.log(rows), *missing, self.contextual_log(rows, case_result="failed")):
            with self.subTest(log=log), self.assertRaises(ValueError):
                replay.parse_log(log, self.executable_sha256)
        for bad_marker in (True, 0, "false"):
            invalid = [dict(rows[0], independent_prompt=bad_marker), *rows[1:]]
            with self.subTest(independent_prompt=bad_marker), self.assertRaisesRegex(ValueError, "prompt marker"):
                replay.parse_log(self.contextual_log(invalid), self.executable_sha256)

    def test_v2_accepts_context_only_after_a_rejected_quality_reading_and_usable_predecessor(self):
        rows = self.contextual_rows()
        correct = "The spare key stayed under the small planter."
        for index in (1, 10, 12, 22):
            rows[index] = self.contextual_row(index, text=correct)
        replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        for index in (0, 11, 23, 30):
            with self.subTest(index=index), self.assertRaisesRegex(ValueError, "context pass"):
                invalid = rows[:]
                invalid[index] = self.contextual_row(index, text=correct)
                replay.parse_log(self.contextual_log(invalid), self.executable_sha256)
        first = self.contextual_row(0)
        second = self.contextual_row(1, text=correct)
        rows[1] = second
        for prior in (" ", " [silence] ", "[hallucination]", "[decode_error]", "Unconfirmed prior reading"):
            before = len(prior.split())
            coverage = "0" if before else "na"
            rows[0] = dict(first, draft=prior, quality="", selected=prior,
                           decision=f"stage=quality reason=empty before={before} after=0 matched=0 "
                                    f"coveragePct={coverage} modelConfidencePct=na gate=keep")
            with self.subTest(prior=prior), self.assertRaisesRegex(ValueError, "context pass"):
                replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        rows[0] = dict(first, draft="", quality="[silence]", selected="[silence]",
                       decision="stage=quality reason=initial before=0 after=1 matched=0 "
                                "coveragePct=na modelConfidencePct=90 gate=eligible")
        with self.assertRaisesRegex(ValueError, "context pass"):
            replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        rows[0] = first
        rows[1] = dict(second, decision=first["decision"], selected=second["quality"], independent_prompt=False)
        with self.assertRaisesRegex(ValueError, "prompt marker"):
            replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        rows[1]["independent_prompt"] = True
        with self.assertRaisesRegex(ValueError, "context pass"):
            replay.parse_log(self.contextual_log(rows), self.executable_sha256)

    def test_v2_rejects_forged_context_fields_and_selections(self):
        rows = self.contextual_rows()
        row = self.contextual_row(1, text="The spare key stayed under the small planter.")
        context = row["context"]
        decision = context["decision"]
        invalid = (
            [], "not an object", {key: value for key, value in context.items() if key != "text"},
            *[dict(context, **update) for update in (
                {"text": 3}, {"prior_index": 1}, {"prior_index": False}, {"prior_index": 0.0},
                {"context_ms": True}, {"context_ms": -1}, {"context_ms": float("inf")},
                {"context_ms": float("nan")}, {"context_ms": 3_600_001},
                {"prompt_safe": 1}, {"prompt_safe": False}, {"unexpected": []},
                {"decision": False}, {"decision": decision.replace("stage=context", "stage=quality")},
                {"decision": decision.replace("reason=correction", "reason=madeUp")},
                {"decision": decision.replace("gate=eligible", "gate=keep")},
                {"decision": decision.replace("coveragePct=87", "coveragePct=90")},
                {"decision": decision.replace("modelConfidencePct=90", "modelConfidencePct=101")},
                {"decision": decision.replace("modelConfidencePct=90", "modelConfidencePct=70")},
                {"decision": decision.replace("after=8", "after=9")},
                {"decision": decision.replace("reason=correction", "reason=equivalent")},
                {"decision": decision.replace("before=8 after=8 matched=7 coveragePct=87",
                                              "before=7 after=7 matched=6 coveragePct=85")},
                {"text": " "},
                {"selected": row["selected"]}, {"selected": "unrelated"},
            )],
        )
        for forged in invalid:
            with self.subTest(context=forged), self.assertRaisesRegex(ValueError, "context"):
                rows[1] = dict(row, context=forged)
                replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        rows[1] = row
        duplicated = self.contextual_log(rows).replace('"prior_index": 0', '"prior_index": 0, "prior_index": 0')
        with self.assertRaisesRegex(ValueError, "Duplicate field"):
            replay.parse_log(duplicated, self.executable_sha256)

    def test_v2_rejects_prompt_safe_claims_for_zero_word_sides(self):
        rows = self.contextual_rows()
        row = self.contextual_row(1, text="The spare key stayed under the small planter.")
        context = row["context"]
        for zero_before in (True, False):
            invalid = dict(row)
            if zero_before:
                invalid.update(draft="", selected="", quality="", changes_words=False,
                               decision="stage=quality reason=empty before=0 after=0 matched=0 "
                                        "coveragePct=na modelConfidencePct=na gate=keep")
                invalid["context"] = dict(context, decision="stage=context reason=initial before=0 after=8 matched=0 "
                                                            "coveragePct=na modelConfidencePct=90 gate=eligible")
            else:
                invalid["context"] = dict(context, text="", selected=row["selected"],
                                          decision="stage=context reason=empty before=8 after=0 matched=0 "
                                                   "coveragePct=0 modelConfidencePct=na gate=keep")
            rows[1] = invalid
            with self.subTest(zero_before=zero_before), self.assertRaisesRegex(ValueError, "prompt safety"):
                replay.parse_log(self.contextual_log(rows), self.executable_sha256)
        rows[1]["context"]["prompt_safe"] = False
        replay.parse_log(self.contextual_log(rows), self.executable_sha256)

    def test_enforces_both_gate_and_swift_word_change_decisions(self):
        first = self.row(0)
        second = self.row(1)
        keep_decision = second["decision"].replace("gate=eligible", "gate=keep")
        for valid in (
            dict(second, decision=keep_decision, selected=second["draft"]),
            dict(second, changes_words=False, quality=second["draft"] + ".", selected=second["draft"]),
        ):
            self.assertEqual(self.parse(self.log([first, valid]))[1], [first, valid])
        for invalid in (
            dict(second, selected=second["draft"]),
            dict(second, decision=keep_decision),
            dict(second, changes_words=False),
            dict(second, changes_words=1),
            dict(second, changes_words=True, quality=second["draft"], selected=second["draft"]),
        ):
            with self.subTest(row=invalid), self.assertRaisesRegex(ValueError, "selection"):
                self.parse(self.log([first, invalid]))

    def test_rejects_missing_repeated_mismatched_and_failed_replays(self):
        rows = [self.row(0), self.row(1)]
        log = self.log(rows)
        lines = log.splitlines()
        invalid = [
            self.log(rows[:1]),
            self.log([*rows, self.row(1)]),
            self.log([rows[0], dict(rows[1], samples=101)]),
            self.log([rows[0], dict(rows[1], draft_ms=float("inf"))]),
            self.log([rows[0], dict(rows[1], selected="unrelated")]),
            self.log(rows, case_result="failed"),
            log.split(f"Test Case '{replay.CASE}' passed")[0],
            log.replace("'Selected tests' passed", "'Selected tests' failed"),
            log.replace("0 failures (0 unexpected)", "1 failure (1 unexpected)"),
            "\n".join(lines[:1] + lines[2:]),
            "\n".join(lines[:1] + [lines[2], lines[1]] + lines[3:]),
            "\n".join(lines[:1] + [lines[1], *lines[1:]]),
            "\n".join(lines[:-2] + lines[-1:]),
            "\n".join(lines[:-3] + [lines[-2], lines[-3], lines[-1]]),
            log.replace("trailing stdout", "Test Case '-[OtherTests testRun]' started."),
        ]
        for log in invalid:
            with self.subTest(log=log), self.assertRaises(ValueError):
                self.parse(log)
