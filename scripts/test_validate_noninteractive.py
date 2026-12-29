import unittest
from pathlib import Path
from unittest.mock import patch
from types import SimpleNamespace
from validate_noninteractive import main, validation_environment


class NoninteractiveValidationTests(unittest.TestCase):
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
