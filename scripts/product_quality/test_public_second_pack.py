"""Exercise the second public pack without loading a speech model."""

from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
import hashlib
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from product_quality import public_second_pack as pack, public_windows as windows
from speech_accuracy.score import InputError


def digest(data):
    return hashlib.sha256(data).hexdigest()


class PublicPackTests(unittest.TestCase):
    def test_checked_in_baseline_partitions_observed_audio_in_every_mode(self):
        draft = pack.load_draft()
        self.assertEqual(draft.accuracy.counts(283)["errors"], 28)
        self.assertEqual(len(draft.bounds), 13)
        for mode in windows.MODES:
            with self.subTest(mode=mode):
                reads = windows.read_plan(draft.bounds, mode)
                self.assertEqual(reads[0].keep_start, 0)
                self.assertEqual(reads[-1].keep_end, pack.FRAMES)
                self.assertTrue(all(left.keep_end == right.keep_start for left, right in zip(reads, reads[1:])))
                self.assertTrue(all(read.start <= read.keep_start < read.keep_end <= read.end for read in reads))
        pair = windows.read_plan(draft.bounds, "pair_midpoint")
        self.assertEqual(len(pair), 7)
        self.assertEqual(pair[0], windows.Read(0, 400320, 0, 360320))
        self.assertEqual(pair[-1], windows.Read(1923520, 2042135, 1963520, 2042135))

    def test_pinned_inventory_and_clip_bytes_select_only_approved_audio(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch).resolve()
            pcm_path = root / "public.f32"
            raw = struct.pack("<3f", 0.5, -1, 1)
            pcm_path.write_bytes(raw)
            inventory_path = root / "inventory.json"
            inventory = json.dumps([["public", "speaker", "three small words", pcm_path.name, digest(raw)]]).encode()
            inventory_path.write_bytes(inventory)
            packed = struct.pack("<I3h", 3, 16384, -32768, 32767)
            rows = json.dumps([[pcm_path.name, "three small words", 3]]).encode()

            with patch.multiple(pack, SOURCE=root, INVENTORY_SHA256=digest(inventory), SAMPLE_COUNTS=(3,),
                                FRAMES=6), patch.multiple(
                    pack.paced, ADDITIONAL_REFERENCE_CLIPS=1, ADDITIONAL_REFERENCE_WORDS=3,
                    ADDITIONAL_REFERENCE_SIZE=len(rows), ADDITIONAL_REFERENCE_SHA256=digest(rows),
                    ADDITIONAL_PCM_SIZE=len(packed), ADDITIONAL_PCM_SHA256=digest(packed),
                    LEADING_FRAMES=1, TRAILING_FRAMES=2):
                self.assertEqual(pack.load_pack(), (bytes(2) + packed[4:] + bytes(4), (("three", "small", "words"),)))
                pcm_path.write_bytes(bytes(len(raw)))
                with self.assertRaisesRegex(InputError, "^public_clip_digest$"):
                    pack.load_pack()
                inventory_path.write_bytes(b'changed inventory')
                with self.assertRaisesRegex(InputError, "^public_inventory_digest$"):
                    pack.load_pack()

    def test_draft_digest_and_alignment_receipt_are_verified_before_scoring(self):
        receipt = json.loads(pack.DRAFT.read_bytes())
        receipt["draft"]["insertions"] += 1
        changed = json.dumps(receipt).encode()
        with tempfile.TemporaryDirectory() as scratch:
            draft = Path(scratch) / "draft.json"
            draft.write_bytes(changed)
            with patch.object(pack, "DRAFT", draft):
                with self.assertRaisesRegex(InputError, "^draft_digest$"):
                    pack.load_draft()
                with patch.object(pack, "DRAFT_SHA256", digest(changed)):
                    with self.assertRaisesRegex(InputError, "^draft_baseline$"):
                        pack.load_draft()

    @unittest.skipUnless(pack.SOURCE.is_dir() and pack.REPLAY.is_file(), "pinned local public replay unavailable")
    def test_local_public_replay_reconstructs_draft_without_a_model(self):
        _, references = pack.load_pack()
        draft = pack.load_draft()
        pack.verify_draft(references, draft)
        with self.assertRaisesRegex(InputError, "^replay_draft$"):
            pack.verify_draft(references, replace(draft, accuracy=replace(draft.accuracy, deletions=0)))


class ReportTests(unittest.TestCase):
    def test_direct_pair_comparison_counts_gained_and_lost_reference_positions(self):
        references = [["one", "two", "three"], ["four", "five", "six"]]
        draft = windows.accuracy(sum(references, []), ["one", "four", "five", "six"])
        candidates = {"pair_midpoint": ["one", "two", "six"],
                      "whole": ["one", "two", "three", "six", "hallucination-sentinel"],
                      "nonoverlap_newest": None}
        scores = pack.score_candidates(references, draft, candidates)
        pair_vs_draft = scores["pair_midpoint"]["paired_reference_positions"]["draft"]
        self.assertEqual(pair_vs_draft["error_delta"], 1)
        self.assertEqual((pair_vs_draft["definite_gains"], pair_vs_draft["definite_losses"]), (1, 2))
        whole_vs_pair = scores["whole"]["paired_reference_positions"]["pair_midpoint"]
        self.assertEqual(whole_vs_pair["error_delta"], 0)
        self.assertEqual((whole_vs_pair["definite_gains"], whole_vs_pair["definite_losses"]), (1, 0))
        self.assertEqual(scores["nonoverlap_newest"], {"accuracy_status": "unscorable"})
        self.assertNotIn("hallucination-sentinel", json.dumps(scores))

    def test_unscorable_pair_does_not_create_direct_comparisons(self):
        references = [["first", "last"]]
        draft = windows.accuracy(references[0], ["first"])
        scores = pack.score_candidates(references, draft, {"whole": ["last"], "pair_midpoint": None})
        self.assertEqual(set(scores["whole"]["paired_reference_positions"]), {"draft"})

    def test_incorrect_times_block_overlap_scores_but_keep_untrimmed_text(self):
        bounds = ((0, 2 * windows.RATE), (windows.RATE, 3 * windows.RATE))
        audio = range(3 * windows.RATE)
        result = {"text": "token", "segments": [{"words": [{"word": "token", "start": 1, "end": 0.8}]}]}

        def decode(_):
            return result

        words, metrics = pack.measure_candidate(audio, bounds, "overlap_midpoint", decode, lambda: None)
        self.assertIsNone(words)
        self.assertEqual(metrics["accuracy_status"], "unscorable_invalid_word_timing")
        self.assertEqual(metrics["timing_diagnostics"]["timed_tokens_with_invalid_spans"], 2)
        self.assertIsNone(metrics["serial_paced_model_seconds"]["first_nonempty_result"])
        words, metrics = pack.measure_candidate(audio, bounds, "whole", decode, lambda: None)
        self.assertEqual(words, ["token"])
        self.assertNotIn("accuracy_status", metrics)
        self.assertEqual(metrics["timing_diagnostics"]["timed_tokens_with_invalid_spans"], 1)

    def test_missing_timed_text_blocks_pair_score(self):
        bounds = ((0, 2 * windows.RATE), (windows.RATE, 3 * windows.RATE),
                  (2 * windows.RATE, 4 * windows.RATE))
        result = {"text": "token", "segments": []}
        words, metrics = pack.measure_candidate(range(4 * windows.RATE), bounds, "pair_midpoint",
                                                lambda _: result, lambda: None)
        self.assertIsNone(words)
        self.assertEqual(metrics["accuracy_status"], "unscorable_timed_text_mismatch")
        self.assertEqual(metrics["timing_diagnostics"]["unscorable_trimmed_reads"], 2)

    def test_aac_comparison_audits_the_same_decode_as_the_timed_join(self):
        rate = windows.RATE
        bounds = ((0, 2 * rate), (rate, 3 * rate), (2 * rate, 4 * rate))
        plan = windows.read_plan(bounds, "pair_midpoint")
        pairs = [SimpleNamespace(job=SimpleNamespace(start_sample=read.start, sample_count=read.end - read.start),
                                 pcm=bytes(2 * (read.end - read.start)),
                                 keep_start=read.keep_start, keep_end=read.keep_end)
                 for read in plan]
        calls = []

        def decode(data):
            calls.append(data)
            return {"text": "token", "segments": [{"words": [{"word": "token", "start": 0.9, "end": 0.8}]}]}

        from audio_worker.contract import JobError
        from product_quality import word_join

        with (patch.object(word_join, "assemble", side_effect=JobError("unproven_word_placement")) as compare,
              patch.object(windows, "observation", wraps=windows.observation) as observe,
              patch.object(windows, "time") as clock):
            clock.monotonic.side_effect = (1, 2, 5, 7, 10, 10.25)
            candidates, metrics = pack.compare_validated_aac(pairs, bounds, decode, lambda: None)
            self.assertEqual(calls, [part.pcm for part in pairs])
            self.assertEqual(observe.call_count, 2)
            self.assertEqual(metrics["timed_join"]["inference_seconds"], 3)
            self.assertEqual(metrics["timed_join"]["join_seconds"], 0.25)
            self.assertEqual(metrics["timed_join"]["calls_shared_with_midpoint"], 2)
            self.assertEqual(metrics["pair_midpoint"]["timing_diagnostics"]["timed_tokens_with_invalid_spans"], 2)
            self.assertEqual(candidates, {"pair_midpoint": None, "timed_join": None})
            self.assertEqual(metrics["pair_midpoint"]["accuracy_status"], "unscorable_invalid_word_timing")
            self.assertEqual(metrics["timed_join"]["accuracy_status"], "unproven_word_placement")
            pairs[0].keep_end += 1
            with self.assertRaisesRegex(InputError, "^aac_pair_bounds$"):
                pack.compare_validated_aac(pairs, bounds, decode, lambda: None)
            compare.assert_called_once()

    def test_aac_arguments_are_required_together(self):
        for flag in ("--aac-root", "--aac-receipt-sha256"):
            stdout, stderr = io.StringIO(), io.StringIO()
            with self.subTest(flag=flag), redirect_stdout(stdout), redirect_stderr(stderr), \
                    patch.object(windows, "free_reserve") as reserve:
                self.assertEqual(pack.main(["score", flag, "unverified"]), 2)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(json.loads(stderr.getvalue()), {"error": "aac_arguments"})
                reserve.assert_not_called()

    def test_unpinned_aac_receipt_fails_before_loading_any_input(self):
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr), patch.object(windows, "free_reserve") as reserve:
            self.assertEqual(pack.main(["score", "--aac-root", "unverified",
                                        "--aac-receipt-sha256", "0" * 64]), 2)
            self.assertEqual(stdout.getvalue(), "")
            self.assertEqual(json.loads(stderr.getvalue()), {"error": "aac_receipt_digest"})
            reserve.assert_not_called()

    def test_guards_fail_before_model_import_or_decoding(self):
        for guard, category in (("free_reserve", "free_space_below_20_gib"),
                                ("checked_model", "model_digest")):
            stdout, stderr = io.StringIO(), io.StringIO()
            with self.subTest(guard=guard), redirect_stdout(stdout), redirect_stderr(stderr), \
                    patch.object(pack, "load_pack", return_value=(b"", ())), \
                    patch.object(windows, guard, side_effect=InputError(category)), \
                    patch.object(windows, "_decoder") as decoder:
                self.assertEqual(pack.main(["score"]), 2)
                self.assertEqual(stdout.getvalue(), "")
                self.assertEqual(json.loads(stderr.getvalue()), {"error": category})
                decoder.assert_not_called()


if __name__ == "__main__":
    unittest.main()
