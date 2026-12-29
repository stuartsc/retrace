from contextlib import nullcontext
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from release_validation import measure_supervised_audio as benchmark
from retrace_companion import execution, worker
from retrace_companion.queue import CompanionQueue


def authored_enrichment():
    words = [
        {"text": token, "start": index / 4, "end": (index + 1) / 4}
        for index, token in enumerate(benchmark.EXPECTED_WORDS)
    ]
    return {
        "enhancedText": " ".join(benchmark.EXPECTED_WORDS),
        "automaticNamesCalibrated": False,
        "qualityEvidenceSHA256": benchmark.sha256(b"synthetic quality evidence"),
        "turns": [{
            "text": " ".join(benchmark.EXPECTED_WORDS),
            "start": words[0]["start"],
            "end": words[-1]["end"],
            "speakerID": "0" * 64 + ":state:unknown",
            "speakerLabel": "Unknown speaker",
            "speakerStatus": "unknown",
            "candidateName": None,
            "personID": None,
            "similarity": None,
            "words": words,
        }],
    }


class SupervisedAudioBenchmarkTests(unittest.TestCase):
    def test_only_pinned_adapters_reach_worker_outlook(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            outlook = root / "input"
            adapters = outlook / benchmark.ADAPTERS
            adapters.mkdir(parents=True)
            (outlook / "data").mkdir()
            (outlook / "src/__init__.py").write_text("raise RuntimeError()")
            code = b"# authored synthetic adapter\n"
            (adapters / "voice_match.py").write_bytes(code)
            pins = {"voice_match.py": benchmark.sha256(code)}
            private = root / "output"
            benchmark.isolate_outlook(outlook, private, pins)
            self.assertEqual((private / benchmark.ADAPTERS / "voice_match.py").read_bytes(), code)
            self.assertFalse((private / "src/__init__.py").exists())
            self.assertEqual(list((private / "data").iterdir()), [])
            self.assertEqual(json.loads((private / "logs/autosync/_role.json").read_bytes()), {"role": "primary"})

    def test_rejects_nonempty_and_linked_outlook_data(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            outlook = root / "input"
            data = outlook / "data"
            data.mkdir(parents=True)
            (data / "unexpected").touch()
            with self.assertRaisesRegex(benchmark.BenchmarkError, "outlook_data_not_empty"):
                benchmark.isolate_outlook(outlook, root / "output", {})
            (data / "unexpected").unlink()
            data.rmdir()
            empty = root / "empty"
            empty.mkdir()
            data.symlink_to(empty, target_is_directory=True)
            with self.assertRaisesRegex(benchmark.BenchmarkError, "outlook_data_not_empty"):
                benchmark.isolate_outlook(outlook, root / "output", {})

    def test_rejects_changed_adapter_and_wrong_fixture(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            outlook = root / "input"
            adapters = outlook / benchmark.ADAPTERS
            adapters.mkdir(parents=True)
            (outlook / "data").mkdir()
            (adapters / "voice_match.py").write_bytes(b"different")
            with self.assertRaisesRegex(benchmark.BenchmarkError, "outlook_adapter_digest"):
                benchmark.isolate_outlook(outlook, root / "output", {"voice_match.py": "0" * 64})
            fixture = root / "clip.m4a"
            fixture.write_bytes(b"different")
            with self.assertRaisesRegex(benchmark.BenchmarkError, "fixture_digest"):
                benchmark.read_fixture(fixture)

    def test_all_words_are_timed_and_hashed_without_names_or_text(self):
        enrichment = authored_enrichment()
        report = benchmark.measure_words(enrichment)
        self.assertEqual(report["timedWords"], 32)
        self.assertEqual(report["missingWords"], 0)
        self.assertEqual(report["missingTimings"], 0)
        self.assertEqual(set(report), {"timedWords", "missingWords", "missingTimings", "timedWordsSHA256", "turns"})
        self.assertRegex(report["timedWordsSHA256"], "^[0-9a-f]{64}$")
        enrichment["turns"][0]["words"][0]["asrProbability"] = 0.7
        self.assertEqual(report, benchmark.measure_words(enrichment))
        enrichment["turns"][0]["words"][0]["end"] = 0.2
        self.assertNotEqual(report["timedWordsSHA256"], benchmark.measure_words(enrichment)["timedWordsSHA256"])

    def test_empty_voice_library_requires_no_identification(self):
        for field, value in (("candidateName", "Synthetic name"), ("personID", "synthetic-id"),
                             ("speakerStatus", "suggested"), ("speakerStatus", "automatic")):
            with self.subTest(field=field, value=value):
                enrichment = authored_enrichment()
                enrichment["turns"][0][field] = value
                with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_naming_policy"):
                    benchmark.measure_words(enrichment)
        enrichment = authored_enrichment()
        enrichment["automaticNamesCalibrated"] = True
        with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_naming_policy"):
            benchmark.measure_words(enrichment)

    def test_rejects_omission_wrong_word_order_or_invalid_time(self):
        enrichment = authored_enrichment()
        words = enrichment["turns"][0]["words"]
        last = words.pop()
        with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_timed_words"):
            benchmark.measure_words(enrichment)
        words.append(last)
        words[0]["text"], words[1]["text"] = words[1]["text"], words[0]["text"]
        with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_timed_words"):
            benchmark.measure_words(enrichment)
        enrichment = authored_enrichment()
        enrichment["turns"][0]["words"][-1]["end"] = 15.01
        with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_word_timing"):
            benchmark.measure_words(enrichment)

    def test_rejects_added_amount_and_reversed_audio_anchors(self):
        enrichment = authored_enrichment()
        enrichment["enhancedText"] += " $125."
        with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_transcript_words"):
            benchmark.measure_words(enrichment)
        enrichment = authored_enrichment()
        enrichment["turns"][0]["words"][1].update(start=2.0, end=2.4)
        with self.assertRaisesRegex(benchmark.BenchmarkError, "authored_word_timing"):
            benchmark.measure_words(enrichment)

    def test_repair_preserves_link_and_retained_timed_words(self):
        content = b"synthetic media"
        job = benchmark.make_job(content)
        other = benchmark.make_job(content)
        self.assertNotEqual(job["sourceStoreID"], other["sourceStoreID"])
        quality = authored_enrichment()
        repair = benchmark.make_repair(job, quality)
        self.assertEqual(worker.audio_request(job), worker.audio_request(repair))
        self.assertEqual(repair["repairQualityEvidenceSHA256"], quality["qualityEvidenceSHA256"])
        self.assertEqual(repair["repairBaselineSHA256"], benchmark.sha256(quality["enhancedText"].encode()))
        retained = authored_enrichment() | {"repairDisposition": "retained"}
        self.assertEqual(benchmark.check_repair(quality, retained), "retained")
        retained["turns"][0]["words"][0]["end"] = 0.2
        with self.assertRaisesRegex(benchmark.BenchmarkError, "repair_changed_retained_words"):
            benchmark.check_repair(quality, retained)
        retained["repairDisposition"] = "accepted"
        self.assertEqual(benchmark.check_repair(quality, retained), "accepted")
        retained["qualityEvidenceSHA256"] = "0" * 64
        with self.assertRaisesRegex(benchmark.BenchmarkError, "repair_evidence"):
            benchmark.check_repair(quality, retained)

    def test_private_queue_claim_result_readback_and_acknowledgement(self):
        with tempfile.TemporaryDirectory() as work:
            queue = CompanionQueue(Path(work))
            try:
                execution.heartbeat(queue.db)
                execution.report_worker_state(queue.db, "ready")
                content = b"synthetic media"
                job = benchmark.make_job(content)
                claim = benchmark.claim_job(queue, job, content)
                job_id = claim["jobID"]
                self.assertEqual(claim["request"], job)
                self.assertEqual(queue.status(job_id)["state"], "running")
                self.assertTrue(execution.permitted(queue.db, job_id))
                quality = authored_enrichment() | {
                    "source": "microphone",
                    "sourceIdentity": job["speaker"]["sourceIdentity"],
                    "firstPassSHA256": benchmark.sha256(job["speaker"]["firstPassText"].encode()),
                    "modelFingerprint": "a" * 64,
                }
                result = {"version": 1, "jobID": job_id, "kind": "speaker", "sourceStoreID": job["sourceStoreID"],
                          "speakerEnrichment": quality}
                queue.db.execute("INSERT INTO execution_owner VALUES (1,?,2)", (job_id,))
                with self.assertRaisesRegex(benchmark.BenchmarkError, "execution_owner"):
                    benchmark.finish_job(queue, job_id, result)
                queue.db.execute("DELETE FROM execution_owner")
                benchmark.finish_job(queue, job_id, result)
                self.assertEqual(queue.status(job_id)["state"], "acknowledged")
                self.assertEqual(json.loads(queue.result(job_id)), result)
                self.assertIsNone(queue.db.execute("SELECT 1 FROM execution_grants").fetchone())
            finally:
                queue.close()

    def test_environment_is_private_and_restored_after_failure(self):
        keys = ("TMPDIR", "HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY",
                "PYANNOTE_METRICS_ENABLED", "PYTHONDONTWRITEBYTECODE")
        previous = {key: os.environ.get(key) for key in keys}
        old_cache = tempfile.tempdir
        old_mask = os.umask(0o022)
        try:
            os.environ.pop("TRANSFORMERS_OFFLINE", None)
            os.environ["HF_HUB_OFFLINE"] = "0"
            with tempfile.TemporaryDirectory() as parent:
                os.environ["TMPDIR"] = str(Path(parent) / "stale-env")
                tempfile.tempdir = str(Path(parent) / "stale-cache")
                current = {key: os.environ.get(key) for key in keys}
                current_cache = tempfile.tempdir
                for fail in (False, True):
                    with self.subTest(fail=fail):
                        expected = self.assertRaisesRegex(benchmark.BenchmarkError, "synthetic_failure") if fail else nullcontext()
                        with expected:
                            with benchmark.private_environment() as private:
                                self.assertEqual(stat.S_IMODE(private.stat().st_mode), 0o700)
                                self.assertEqual(Path(tempfile.gettempdir()), private / "tmp")
                                self.assertEqual(Path(os.environ["TMPDIR"]), private / "tmp")
                                self.assertEqual(os.environ["HF_HUB_OFFLINE"], "1")
                                self.assertEqual(os.environ["TRANSFORMERS_OFFLINE"], "1")
                                self.assertEqual(os.environ["HF_HUB_DISABLE_TELEMETRY"], "1")
                                self.assertEqual(os.environ["PYANNOTE_METRICS_ENABLED"], "0")
                                self.assertEqual(os.environ["PYTHONDONTWRITEBYTECODE"], "1")
                                self.assertEqual(os.umask(0o077), 0o077)
                                if fail:
                                    raise benchmark.BenchmarkError("synthetic_failure")
                        self.assertFalse(private.exists())
                        self.assertEqual(tempfile.tempdir, current_cache)
                        self.assertEqual(os.umask(0o022), 0o022)
                        self.assertEqual({key: os.environ.get(key) for key in keys}, current)
        finally:
            tempfile.tempdir = old_cache
            os.umask(old_mask)
            for key, value in previous.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

    def test_isolated_cli_uses_sibling_packages_without_pythonpath(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            fixture = root / "invalid.m4a"
            fixture.write_bytes(b"synthetic invalid fixture")
            run = subprocess.run(
                [sys.executable, "-IB", str(Path(benchmark.__file__).resolve()), "--fixture", str(fixture),
                 "--outlook", str(root), "--runs", "1"],
                cwd=root, env={}, capture_output=True, text=True, check=False,
            )
            self.assertEqual(run.returncode, 1)
            self.assertEqual(run.stderr, "")
            self.assertEqual(json.loads(run.stdout), {"status": "failed", "phase": "fixture", "reason": "fixture_digest"})

    def test_invalid_cli_does_not_echo_user_argument(self):
        private_argument = "an-unexpected-private-argument"
        run = subprocess.run(
            [sys.executable, "-B", str(Path(benchmark.__file__)), "--fixture", private_argument,
             "--outlook", private_argument, "--runs", private_argument],
            capture_output=True, text=True, check=False,
        )
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stderr, "")
        self.assertNotIn(private_argument, run.stdout)
        self.assertEqual(json.loads(run.stdout), {"status": "failed", "phase": "arguments", "reason": "invalid_arguments"})


if __name__ == "__main__":
    unittest.main()
