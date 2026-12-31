"""Unit checks for the public-only window experiment, without importing MLX."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from product_quality import public_windows as benchmark


def digest(data):
    return hashlib.sha256(data).hexdigest()


class Plans(unittest.TestCase):
    def test_plans_have_exact_owned_coverage(self):
        for spacing, windows in benchmark.WINDOWS.items():
            for mode in benchmark.MODES:
                with self.subTest(spacing=spacing, mode=mode):
                    plan = benchmark.read_plan(windows, mode)
                    self.assertEqual(plan[0].keep_start, 0)
                    self.assertEqual(plan[-1].keep_end, windows[-1][1])
                    for read in plan:
                        self.assertLess(read.keep_start, read.keep_end)
                        self.assertGreaterEqual(read.keep_start, read.start)
                        self.assertLessEqual(read.keep_end, read.end)
                    for left, right in zip(plan, plan[1:]):
                        self.assertEqual(left.keep_end, right.keep_start)

    def test_midpoint_is_of_observed_overlap_without_rounding_recording_bounds(self):
        windows = benchmark.WINDOWS["adjacent"]
        single = benchmark.read_plan(windows, "overlap_midpoint")
        self.assertEqual(single[:2], (benchmark.Read(0, 240480, 0, 200480),
                                      benchmark.Read(160480, 400800, 200480, 360800)))
        pair = benchmark.read_plan(windows, "pair_midpoint")
        self.assertEqual(pair[0], benchmark.Read(0, 400800, 0, 360800))
        self.assertEqual(len(pair), 5)

    def test_odd_final_recording_is_processed_once(self):
        windows = benchmark.WINDOWS["room"]
        pair = benchmark.read_plan(windows, "pair_midpoint")
        self.assertEqual(len(pair), 6)
        self.assertEqual(pair[-1], benchmark.Read(1603360, 1819519, 1643360, 1819519))
        self.assertEqual(benchmark.read_plan(windows, "whole"), (benchmark.Read(0, 1819519, 0, 1819519),))

    def test_nonoverlap_policy_keeps_shared_audio_from_correct_recording(self):
        windows = benchmark.WINDOWS["adjacent"]
        oldest = benchmark.read_plan(windows, "nonoverlap_oldest")
        newest = benchmark.read_plan(windows, "nonoverlap_newest")
        self.assertEqual((oldest[0].end, oldest[1].start), (240480, 240480))
        self.assertEqual((newest[0].end, newest[1].start), (160480, 160480))
        self.assertEqual(len(oldest), len(windows))
        self.assertEqual(len(newest), len(windows))


class Observations(unittest.TestCase):
    @staticmethod
    def model_result(words):
        return {"text": "first seam wrong missing end", "segments": [{"words": words}]}

    def test_midpoint_tie_goes_to_later_read_and_bad_times_stay_visible_in_counts(self):
        rows = [dict(word="first", start=0, end=0.2), dict(word="seam", start=0.9, end=1.1),
                dict(word="wrong", start=1.5, end=1.3), dict(word="end", start=2, end=2.01)]
        value = {"text": "first seam wrong end", "segments": [{"words": rows}]}
        rate = benchmark.RATE
        later, diagnostics = benchmark.observation(value, benchmark.Read(0, 2 * rate, rate, 2 * rate))
        earlier, _ = benchmark.observation(value, benchmark.Read(0, 2 * rate, 0, rate))
        self.assertEqual(earlier, ["first"])
        self.assertEqual(later, ["seam"])
        self.assertEqual(diagnostics, {"invalid_word_timing_rows": 2,
                                       "text_tokens_without_matching_timing_row": 0,
                                       "timed_tokens_with_invalid_spans": 2,
                                       "unmatched_timing_tokens": 0,
                                       "reads_with_text_timing_mismatch": 0,
                                       "unscorable_trimmed_reads": 0,
                                       "tokens_outside_kept_overlap_interval": 1})

    def test_model_scalar_times_survive_a_join_but_boolean_times_do_not(self):
        # MLX emits NumPy scalar seconds. Exercise the Real boundary without
        # requiring any model dependencies in the offline test suite.
        from fractions import Fraction

        rows = [dict(word="first", start=Fraction(1, 10), end=Fraction(2, 10)),
                dict(word="seam", start=Fraction(9, 10), end=Fraction(11, 10)),
                dict(word="wrong", start=True, end=1.2),
                dict(word="missing", start=1.2, end=float("inf")),
                dict(word="end", start=1.3, end=1.4)]
        rate = benchmark.RATE
        later, diagnostics = benchmark.observation(self.model_result(rows),
                                                   benchmark.Read(0, 2 * rate, rate, 2 * rate))
        self.assertEqual(later, ["seam", "end"])
        self.assertEqual(diagnostics["invalid_word_timing_rows"], 2)

    def test_untrimmed_read_keeps_reported_text_with_invalid_or_missing_times(self):
        rows = [dict(word="first", start=0.1, end=0.1), dict(word="seam", start=float("nan"), end=0.2),
                dict(word="extra", start=0.2, end=0.4)]
        reading, diagnostics = benchmark.observation(self.model_result(rows),
                                                     benchmark.Read(0, benchmark.RATE, 0, benchmark.RATE))
        self.assertEqual(reading, ["first", "seam", "wrong", "missing", "end"])
        self.assertEqual(diagnostics["timed_tokens_with_invalid_spans"], 2)
        self.assertEqual(diagnostics["text_tokens_without_matching_timing_row"], 3)
        self.assertEqual(diagnostics["unmatched_timing_tokens"], 1)

    def test_repeated_timed_token_across_the_seam_invalidates_midpoint_accuracy(self):
        rate = benchmark.RATE
        value = {"text": "go", "segments": [{"words": [
            {"word": "go", "start": 0.25, "end": 0.5},
            {"word": "go", "start": 1.25, "end": 1.5},
        ]}]}
        read = benchmark.Read(0, 2 * rate, 0, rate)
        with patch.object(benchmark.time, "monotonic", side_effect=[1, 2]):
            words, measurements = benchmark.run_mode(range(2 * rate), (read,), lambda _: value, lambda: None)
        self.assertIsNone(words)
        self.assertEqual(measurements["timing_diagnostics"]["unscorable_trimmed_reads"], 1)
        self.assertEqual(measurements["timing_diagnostics"]["unmatched_timing_tokens"], 1)
        self.assertIsNone(measurements["serial_paced_model_seconds"]["first_nonempty_result"])
        score = benchmark.score_cohort([["go"]], benchmark.accuracy(["go"], ["go"]),
                                       {"overlap_midpoint": words}, {"overlap_midpoint": measurements})
        self.assertEqual(score["overlap_midpoint"]["accuracy_status"], "unscorable_timed_text_mismatch")
        self.assertNotIn("errors", score["overlap_midpoint"])
        self.assertNotIn("paired_reference_positions", score["overlap_midpoint"])

    def test_warmup_has_fixed_public_bounds_and_its_own_elapsed_time(self):
        _, first_end = benchmark.WINDOWS["adjacent"][0]
        audio = range(first_end + 100)
        observed = []

        def decode(samples):
            observed.append(("read", len(samples)))
            self.assertEqual(samples, range(first_end))
            return {"text": "warmup word", "segments": []}

        with patch.object(benchmark.time, "monotonic", side_effect=[10, 12.25]):
            result = benchmark.warm_up(audio, decode, lambda: observed.append(("guard", None)))
        self.assertEqual(observed, [("guard", None), ("read", first_end)])
        self.assertEqual(result, {"input_frames": first_end, "inference_wall_seconds": 2.25})

    def test_metrics_account_for_deleted_regions_and_paired_gains_and_losses(self):
        reference = [["one", "two", "three"], ["four", "five", "six"]]
        candidates = {mode: ["one", "two", "six"] for mode in benchmark.MODES}
        draft = benchmark.accuracy([word for clip in reference for word in clip], ["one", "four", "five", "six"])
        score = benchmark.score_cohort(reference, draft, candidates, {})["whole"]
        self.assertEqual(score["paired_reference_positions"]["draft"]["definite_gains"], 1)
        self.assertEqual(score["paired_reference_positions"]["draft"]["definite_losses"], 2)
        self.assertEqual(score["deletions"], 3)
        self.assertEqual(score["error_delta_vs_draft"], 1)
        self.assertEqual(score["missing_runs"]["definitely_unmatched"]["runs_of_3_or_more"], 1)
        self.assertEqual(score["missing_runs"]["selected_alignment"]["longest_unmatched_words"], 3)

    def test_timing_uses_model_wall_time_and_separately_simulates_paced_availability(self):
        rate = benchmark.RATE
        completed = [benchmark.Read(0, rate, 0, rate), benchmark.Read(rate, 2 * rate, rate, 2 * rate)]
        data = list(range(2 * rate))
        slices, checks = [], []
        def decode(samples):
            slices.append((samples[0], samples[-1]))
            return {"text": "word" if len(slices) == 2 else "", "segments": []}
        with patch.object(benchmark.time, "monotonic", side_effect=[10, 10.25, 11, 11.5]):
            reading, metrics = benchmark.run_mode(data, completed, decode, lambda: checks.append(True))
        self.assertEqual(reading, ["word"])
        self.assertEqual(slices, [(0, rate - 1), (rate, 2 * rate - 1)])
        self.assertEqual(len(checks), 2)
        self.assertEqual(metrics["inference_wall_seconds"]["total"], 0.75)
        self.assertEqual(metrics["serial_paced_model_seconds"]["first_nonempty_result"], 2.5)


class InputGuards(unittest.TestCase):
    def setUp(self):
        working = tempfile.TemporaryDirectory()
        self.addCleanup(working.cleanup)
        self.directory = Path(working.name)

    def test_replay_reads_only_pinned_prefix_and_rejects_changed_or_short_input(self):
        replay = self.directory / "paced.log"
        public = b"known public receipt\n"
        with patch.object(benchmark, "REPLAY_PREFIXES", {"adjacent": (len(public), digest(public))}):
            replay.write_bytes(public + b"unrelated extension")
            self.assertEqual(benchmark.replay_prefix(replay, "adjacent"), public)
            for value in (public[:-1], b"x" + public[1:]):
                with self.subTest(value=value):
                    replay.write_bytes(value)
                    with self.assertRaisesRegex(benchmark.InputError, "^replay_digest$"):
                        benchmark.replay_prefix(replay, "adjacent")
            replay.unlink()
            with self.assertRaises(FileNotFoundError):
                benchmark.replay_prefix(replay, "adjacent")

    def test_wrong_public_pack_fails_before_inventory_access(self):
        (self.directory / "holdout.bin").write_bytes(b"not the pack")
        with patch.object(benchmark, "load_inventory") as inventory:
            with self.assertRaisesRegex(benchmark.InputError, "^pcm_digest$"):
                benchmark.load_pack(self.directory)
        inventory.assert_not_called()

    def test_combines_only_verified_capture_frames_and_individual_reference(self):
        pcm = struct.pack("<Ih", 1, 100)
        reference = b"word"
        (self.directory / "holdout.bin").write_bytes(pcm)
        part = self.directory / "decoded-clip.txt"
        part.write_bytes(reference)
        inventory = [["clip.txt", "", digest(reference), "", 1, 1, digest(pcm)]]
        with patch.multiple(benchmark, PCM_SHA256=digest(pcm), PCM_SIZE=len(pcm)), \
                patch.object(benchmark.paced, "REFERENCE_WORDS", 1), \
                patch.object(benchmark, "load_inventory", return_value=inventory):
            self.assertEqual(benchmark.load_pack(self.directory), ([pcm[4:]], [["word"]]))
            part.write_bytes(b"stale")
            with self.assertRaisesRegex(benchmark.InputError, "^reference_digest$"):
                benchmark.load_pack(self.directory)
            part.unlink()
            with self.assertRaises(FileNotFoundError):
                benchmark.load_pack(self.directory)

    def test_checked_in_receipt_is_hash_bound_and_contains_no_words(self):
        receipt = benchmark.load_draft(benchmark.DEFAULT_DRAFT, benchmark.paced.REFERENCE_WORDS)
        self.assertEqual(set(receipt), set(benchmark.WINDOWS))
        for spacing, accuracy in receipt.items():
            self.assertFalse(hasattr(accuracy, "draft_tokens"))
            self.assertEqual(accuracy.counts(benchmark.paced.REFERENCE_WORDS)["errors"],
                             benchmark.DRAFT_ERRORS[spacing])

    def test_draft_scope_hash_order_and_pinned_match_masks(self):
        draft = self.directory / "draft.json"
        accuracy = benchmark.Accuracy(1, 0, 0, 0, {0}, {0}, {0})
        payload = {"version": 1, "pcm_sha256": benchmark.PCM_SHA256, "cohorts": {
            spacing: {"windows": [list(bounds) for bounds in windows], "draft": benchmark.draft_summary(accuracy)}
            for spacing, windows in benchmark.WINDOWS.items()
        }}
        raw = json.dumps(payload).encode("utf-8")
        draft.write_bytes(raw)
        with patch.object(benchmark, "DRAFT_SHA256", digest(raw)), \
                patch.object(benchmark.paced, "REFERENCE_WORDS", 1), \
                patch.object(benchmark, "DRAFT_ERRORS", {"adjacent": 0, "room": 0}):
            self.assertEqual(benchmark.load_draft(draft, 1), {"adjacent": accuracy, "room": accuracy})
            draft.write_bytes(raw + b" ")
            with self.assertRaisesRegex(benchmark.InputError, "^draft_digest$"):
                benchmark.load_draft(draft, 1)
            adjacent = payload["cohorts"]["adjacent"]
            adjacent["draft"]["possible"] = "2"
            with self.assertRaisesRegex(benchmark.InputError, "^draft_match_mask$"):
                benchmark.check_draft(payload, 1)
            adjacent["draft"]["possible"] = "0"
            with self.assertRaisesRegex(benchmark.InputError, "^draft_baseline$"):
                benchmark.check_draft(payload, 1)
            adjacent["draft"]["possible"] = "1"
            adjacent["windows"][0][0] = 1
            with self.assertRaisesRegex(benchmark.InputError, "^draft_windows$"):
                benchmark.check_draft(payload, 1)
            draft.unlink()
            with self.assertRaises(FileNotFoundError):
                benchmark.load_draft(draft, 1)

    def test_version_lock_is_checked_before_model_metadata_and_scores(self):
        (self.directory / "runtime-lock.json").write_bytes(b"stale")
        with patch.object(benchmark, "WORKER", self.directory), patch.object(benchmark, "version") as version:
            with self.assertRaisesRegex(benchmark.InputError, "^runtime_lock_digest$"):
                benchmark.checked_model()
        version.assert_not_called()

    def test_model_preflight_checks_tokenizer_version_and_snapshot(self):
        pins_data = json.dumps({"models": {benchmark.MODEL_NAME: {
            "revision": "fixed", "files": {"config.json": digest(b"config"), "weights.npz": digest(b"weights")},
        }}}).encode()
        lock_data = json.dumps({"modelPinsSHA256": digest(pins_data), "python": "fixed",
                                "packages": {name: {"version": "1"} for name in benchmark.PACKAGES}}).encode()
        worker = self.directory / "worker"
        worker.mkdir()
        (worker / "runtime-lock.json").write_bytes(lock_data)
        (worker / "runtime-pins.json").write_bytes(pins_data)
        model = self.directory / ".cache/huggingface/hub/models--mlx-community--whisper-large-v3-mlx/snapshots/fixed"
        model.mkdir(parents=True)
        (model / "config.json").write_bytes(b"config")
        weights = model / "weights.npz"
        weights.write_bytes(b"weights")
        with patch.multiple(benchmark, WORKER=worker, LOCK_SHA256=digest(lock_data)), \
                patch.object(benchmark.Path, "home", return_value=self.directory), \
                patch.object(benchmark.platform, "python_version", return_value="fixed"), \
                patch.object(benchmark, "version", side_effect=lambda name: "2" if name == "tiktoken" else "1") as versions:
            with self.assertRaisesRegex(benchmark.InputError, "^package_version$"):
                benchmark.checked_model()
            versions.assert_any_call("tiktoken")
            versions.side_effect = lambda name: "1"
            (model / "README.md").write_text("Model documentation")
            (model / ".gitattributes").write_text("*.npz filter=lfs")
            self.assertEqual(benchmark.checked_model(), (model, "fixed"))
            extra = model / "weights.safetensors"
            extra.write_bytes(b"unlocked model")
            with self.assertRaisesRegex(benchmark.InputError, "^model_files$"):
                benchmark.checked_model()
            extra.unlink()
            metadata = model / "README.md"
            metadata.unlink()
            metadata.mkdir()
            with self.assertRaisesRegex(benchmark.InputError, "^model_files$"):
                benchmark.checked_model()
            metadata.rmdir()
            weights.write_bytes(b"wrong weights")
            with self.assertRaisesRegex(benchmark.InputError, "^model_digest$"):
                benchmark.checked_model()

    def test_free_space_failure_precedes_runtime_check(self):
        with patch.object(benchmark, "free_reserve", side_effect=benchmark.InputError("free_space_below_20_gib")), \
                patch.object(benchmark, "checked_model") as model:
            with self.assertRaisesRegex(benchmark.InputError, "^free_space_below_20_gib$"):
                benchmark.run(self.directory, self.directory / "draft")
        model.assert_not_called()

    def test_cli_never_reflects_an_invalid_path_or_argument(self):
        stderr, stdout = io.StringIO(), io.StringIO()
        with redirect_stderr(stderr), redirect_stdout(stdout), \
                patch.object(benchmark, "run", side_effect=FileNotFoundError("sensitive.path")):
            self.assertEqual(benchmark.main(["score", "--pack-dir", ".", "--draft", "missing"]), 2)
            with self.assertRaises(SystemExit):
                benchmark.main(["score", "--pack-dir", ".", "--draft", "missing", "private argument"])
        self.assertEqual(stdout.getvalue(), "")
        self.assertNotIn("sensitive.path", stderr.getvalue())
        self.assertNotIn("private argument", stderr.getvalue())
