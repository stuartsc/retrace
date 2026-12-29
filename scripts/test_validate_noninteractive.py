import io
import json
import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from types import SimpleNamespace
from release_validation import verify_signed_bundle as evidence
from validate_noninteractive import main, run_clean_transcription_validation, validation_environment


class NoninteractiveValidationTests(unittest.TestCase):
    def test_cli_does_not_write_import_caches_into_the_frozen_source(self):
        with TemporaryDirectory() as temp:
            folder = Path(temp)
            scripts = folder / "source" / "scripts"
            validation = scripts / "release_validation"
            validation.mkdir(parents=True)
            runner = scripts / "validate_noninteractive.py"
            shutil.copyfile(Path(__file__).with_name(runner.name), runner)
            shutil.copyfile(evidence.__file__, validation / "verify_signed_bundle.py")
            (scripts.parent / ".build-validation" / "debug").mkdir(parents=True)
            result = subprocess.run([sys.executable, "-E", str(runner), "debug", "--clean-receipt",
                                     str(folder / "result.json")], cwd=folder, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"scratch directory must be fresh", result.stderr)
            self.assertFalse(list(scripts.rglob("*.pyc")))

    def test_clean_receipt_disallows_filters_and_build_reuse(self):
        for extra in (["--filter", "OneSuite"], ["--skip-build"], ["--native-draft"], ["--native-coverage"]):
            argv = ["validate_noninteractive.py", "debug", "--clean-receipt", "/authored/receipt.json", *extra]
            with (self.subTest(extra=extra), patch("sys.argv", argv), patch("sys.stderr"),
                  patch("subprocess.Popen") as run):
                with self.assertRaises(SystemExit):
                    main()
                run.assert_not_called()

    def test_clean_receipt_requires_a_fresh_scratch_directory(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            source = root / "source"
            evidence.clean_transcription_scratch(source, "debug").mkdir(parents=True)
            with patch("subprocess.Popen") as run:
                with self.assertRaisesRegex(ValueError, "must be fresh"):
                    run_clean_transcription_validation(source, "debug", root / "debug.json")
                run.assert_not_called()

    def test_clean_receipt_records_the_actual_unfiltered_subprocess_transcript(self):
        transcript = (b"Build complete! (2s)\nTest Suite 'All tests' passed at 2026-12-29 19:00:00.123.\n"
                      b"\t Executed 2233 tests, with 36 tests skipped and 0 failures (0 unexpected) in 12.1 (12.2) seconds\n")
        frozen = {"sourceCommit": "a" * 40, "sourceTree": "b" * 40}
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            source, receipt = root / "source", root / "debug.json"
            source.mkdir()
            stdout = io.BytesIO()
            with (patch.object(evidence, "run", return_value=frozen["sourceCommit"]),
                  patch.object(evidence, "verified_transcription_source", return_value={}),
                  patch.object(evidence, "clean_transcription_snapshot", return_value=frozen) as snapshot,
                  patch.object(evidence, "clean_transcription_host", return_value="c" * 64),
                  patch.object(evidence, "clean_transcription_dependencies", return_value={"sparkle": "d" * 40}),
                  patch("sys.stdout", SimpleNamespace(buffer=stdout)), patch("subprocess.Popen") as launch,
                  patch.dict("os.environ", {"CC": "/unreviewed/compiler", "RETRACE_TEST_NATIVE_SETTINGS": "1"})):
                process = launch.return_value.__enter__.return_value
                process.stdout = io.BytesIO(transcript)
                process.wait.return_value = 0
                self.assertEqual(run_clean_transcription_validation(source, "debug", receipt), 0)
            self.assertEqual(snapshot.call_count, 2)
            self.assertEqual(stdout.getvalue(), transcript)
            reported = json.loads(receipt.read_bytes())
            self.assertEqual(reported["fullTestLogSHA256"], evidence.sha(transcript))
            self.assertEqual(reported["command"], launch.call_args.args[0])
            self.assertEqual(reported["command"], evidence.clean_transcription_command(source, "debug"))
            self.assertNotIn("CC", launch.call_args.kwargs["env"])
            self.assertNotIn("RETRACE_TEST_NATIVE_SETTINGS", launch.call_args.kwargs["env"])

    def test_inherited_interactive_and_live_export_settings_are_removed(self):
        env = validation_environment(
            {
                "PATH": "/usr/bin",
                "DEVELOPER_DIR": "/test/sdk",
                "RETRACE_TEST_NATIVE_SETTINGS": "1",
                "RETRACE_TEST_NATIVE_LIVE_CONTEXT_VISIBLE": "1",
                "RETRACE_TEST_NATIVE_LIVE_CONTEXT_INPUT": "1",
                "RETRACE_OCR_QUALITY_EXPORT": "/live/path",
                "RETRACE_SUSTAINED_PREVIEW_MODEL": "/personal/model.bin",
                "RUN_INTERACTIVE_ACCESSIBILITY_INSPECTOR": "1",
                "AX_VERBOSE": "1",
                "TEST_SCREENSHOT_PATH": "/live/screenshot.png",
                "RETRACE_TEST_DISABLE_FILE_LOGGING": "0",
            }
        )
        self.assertEqual(
            env,
            {
                "PATH": "/usr/bin",
                "DEVELOPER_DIR": "/test/sdk",
                "RETRACE_TEST_DISABLE_FILE_LOGGING": "1",
                "RETRACE_TEST_NONINTERACTIVE": "1",
            },
        )

    def test_native_coverage_requires_explicit_opt_in_and_stays_headless(self):
        for opt_in in (False, True):
            argv = ["validate_noninteractive.py", "debug", "--skip-build"]
            if opt_in:
                argv.append("--native-coverage")
            with (
                patch("sys.argv", argv),
                patch(
                    "shutil.disk_usage",
                    return_value=SimpleNamespace(free=100 * 1024**3),
                ),
                patch("subprocess.call", return_value=0) as run,
                patch.dict(
                    "os.environ",
                    {
                        "RETRACE_NATIVE_FIRST_PASS_COVERAGE_TEST": "1",
                        "RETRACE_TEST_NATIVE_LIVE_CONTEXT_VISIBLE": "1",
                    },
                    clear=True,
                ),
            ):
                self.assertEqual(main(), 0)
            environment = run.call_args.kwargs["env"]
            self.assertNotIn("RETRACE_TEST_NATIVE_LIVE_CONTEXT_VISIBLE", environment)
            self.assertEqual(environment["RETRACE_TEST_NONINTERACTIVE"], "1")
            self.assertEqual(
                environment.get("RETRACE_NATIVE_FIRST_PASS_COVERAGE_TEST"),
                "1" if opt_in else None,
            )
            if opt_in:
                self.assertEqual(
                    run.call_args.args[0][-2:],
                    ["--filter", "LiveTranscriptionNativeTests"],
                )

    def test_sustained_preview_reads_only_the_explicit_model_in_its_own_suite(self):
        argv = ["validate_noninteractive.py", "debug", "--sustained-preview-model", __file__]
        with (
            patch("sys.argv", argv),
            patch("shutil.disk_usage", return_value=SimpleNamespace(free=100 * 1024**3)),
            patch("subprocess.call", return_value=0) as run,
            patch.dict("os.environ", {"RETRACE_SUSTAINED_PREVIEW_MODEL": "/personal/model.bin",
                                      "RETRACE_SUSTAINED_PREVIEW_FIXTURES": "/personal/media"}),
        ):
            self.assertEqual(main(), 0)
        self.assertEqual(run.call_args.args[0][-2:], ["--filter", "SustainedLivePreviewTests"])
        self.assertEqual(run.call_args.kwargs["env"]["RETRACE_SUSTAINED_PREVIEW_MODEL"], __file__)
        self.assertEqual(run.call_args.kwargs["env"]["RETRACE_TEST_NONINTERACTIVE"], "1")
        self.assertNotIn("RETRACE_SUSTAINED_PREVIEW_FIXTURES", run.call_args.kwargs["env"])

    def test_cold_preview_runs_alone_with_explicit_audio_and_no_inherited_switch(self):
        folder = str(Path(__file__).resolve().parent)
        selection = ["validate_noninteractive.py", "debug", "--sustained-preview-model", __file__]
        with (
            patch("sys.stderr"),
            patch("shutil.disk_usage", return_value=SimpleNamespace(free=100 * 1024**3)),
            patch("subprocess.call", return_value=0) as run,
            patch.dict("os.environ", {"RETRACE_COLD_PREVIEW": "1", "RETRACE_SUSTAINED_PREVIEW_FIXTURES": folder}),
        ):
            for argv in (selection[:2] + ["--cold-preview"], selection + ["--cold-preview"]):
                with patch("sys.argv", argv), self.assertRaises(SystemExit):
                    main()
            run.assert_not_called()
            with patch("sys.argv", selection):
                self.assertEqual(main(), 0)
            self.assertNotIn("RETRACE_COLD_PREVIEW", run.call_args.kwargs["env"])
            with patch("sys.argv", selection + ["--sustained-preview-fixtures", folder, "--cold-preview"]):
                self.assertEqual(main(), 0)
            self.assertEqual(run.call_args.args[0][-2:], ["--filter", "ColdLivePreviewTests"])
            self.assertEqual(run.call_args.kwargs["env"]["RETRACE_COLD_PREVIEW"], "1")
            self.assertEqual(run.call_args.kwargs["env"]["RETRACE_SUSTAINED_PREVIEW_FIXTURES"], folder)

    def test_pinned_wav_override_needs_the_explicit_preview_model(self):
        folder = str(Path(__file__).resolve().parent)
        argv = ["validate_noninteractive.py", "debug", "--sustained-preview-fixtures", folder]
        with (
            patch("sys.argv", argv),
            patch("sys.stderr"),
            patch("shutil.disk_usage", return_value=SimpleNamespace(free=100 * 1024**3)),
            patch("subprocess.call", return_value=0) as run,
        ):
            with self.assertRaises(SystemExit):
                main()
            run.assert_not_called()
            argv.extend(["--sustained-preview-model", __file__])
            self.assertEqual(main(), 0)
            self.assertEqual(run.call_args.kwargs["env"]["RETRACE_SUSTAINED_PREVIEW_FIXTURES"], folder)
            self.assertEqual(run.call_args.args[0][-2:], ["--filter", "SustainedLivePreviewTests"])


if __name__ == "__main__":
    unittest.main()
