import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import stage_transcription as staging


class StageTranscriptionTests(unittest.TestCase):
    def test_even_without_dash_b_the_cli_leaves_a_fresh_source_tree_pristine(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            script = path / "stage_transcription.py"
            shutil.copyfile(staging.__file__, script)
            shutil.copyfile(staging.bundle.__file__, path / "verify_signed_bundle.py")
            result = subprocess.run([sys.executable, "-E", str(script), "--check-only", "--commit", "short"],
                                    capture_output=True, text=True, cwd=path, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("reviewed source commit", result.stderr)
            self.assertEqual(sorted(p.name for p in path.iterdir()), [script.name, "verify_signed_bundle.py"])

    def test_requires_exactly_one_matching_trusted_developer_identity(self):
        authority = "Developer ID Application: Example Team (STAGING1)"
        valid = f'  1) {"A" * 40} "{authority}"'
        other = valid.replace("Team", "Team Alternate")
        self.assertTrue(staging.matches_identity(valid + "\n" + other, authority))
        for output in ("", other, valid + " (expired)", valid + "\n" + valid, valid.replace("A" * 40, "short")):
            self.assertFalse(staging.matches_identity(output, authority))

    def test_pinned_archive_required_even_for_an_explicit_override(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            archive = root / "Sparkle.zip"
            archive.write_bytes(b"pinned")
            with patch.object(staging, "SPARKLE_CACHE", root), \
                    patch.object(staging, "SPARKLE_DIGEST", staging.bundle.digest(archive)):
                self.assertEqual(staging.sparkle_archive(None), archive)
                self.assertEqual(staging.sparkle_archive(archive), archive)
                archive.write_bytes(b"changed")
                for value in (None, archive, Path("Sparkle.zip")):
                    with self.assertRaisesRegex(ValueError, "pinned Sparkle"):
                        staging.sparkle_archive(value)

    def test_check_only_never_stages_even_if_everything_passes(self):
        with patch.object(staging, "preflight"), patch.object(staging, "sparkle_archive"), \
                patch.object(staging.tempfile, "mkdtemp") as new_directory:
            staging.stage(Path.cwd(), "2" * 40, check_only=True)
            new_directory.assert_not_called()

    def test_preflight_fails_before_writing_to_disk_when_signer_unavailable(self):
        with patch.object(staging, "preflight", side_effect=ValueError("missing identity")), \
                patch.object(staging.tempfile, "mkdtemp") as new_directory, \
                patch.object(staging.subprocess, "run") as execute:
            with self.assertRaisesRegex(ValueError, "missing identity"):
                staging.stage(Path.cwd(), "1" * 40)
            new_directory.assert_not_called()
            execute.assert_not_called()

    def test_preflight_rejects_unreviewed_whisper_before_host_checks_or_builds(self):
        with (tempfile.TemporaryDirectory() as directory,
              patch.object(staging.bundle, "verified_transcription_source",
                           side_effect=ValueError("differs from the reviewed Whisper vendor bytes")) as verify,
              patch.object(staging.bundle, "clean_transcription_snapshot") as snapshot,
              patch.object(staging, "sparkle_archive") as archive,
              patch.object(staging.tempfile, "mkdtemp") as new_directory,
              patch.object(staging.subprocess, "run") as execute):
            repo, commit = Path(directory), "1" * 40
            for check_only in (True, False):
                with self.assertRaisesRegex(ValueError, "reviewed Whisper vendor bytes"):
                    staging.stage(repo, commit, check_only=check_only)
            verify.assert_called_with(repo, commit)
            snapshot.assert_not_called()
            archive.assert_not_called()
            new_directory.assert_not_called()
            execute.assert_not_called()

    def test_failed_clean_test_stops_before_optimised_build_or_signing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            calls = []

            def run(args, **options):
                calls.append(args)
                options["stdout"].write(b"one failure")
                raise staging.subprocess.CalledProcessError(1, args)

            with patch.object(staging.subprocess, "run", side_effect=run):
                with self.assertRaises(staging.subprocess.CalledProcessError):
                    staging.build_and_stage(root, "1" * 40, root, root / "Sparkle.zip")
            self.assertEqual(len(calls), 1)
            self.assertIn("debug", calls[0])
            self.assertEqual((root / "debug.log").read_bytes(), b"one failure")
            self.assertFalse((root / "release.log").exists())

    def test_uses_matching_test_and_build_receipts_and_stages_only(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            calls = []
            raw = "a" * 64

            def run(args, **options):
                args = list(map(str, args))
                calls.append(args)
                self.assertTrue(options["check"])
                self.assertFalse(any(k.startswith(("RETRACE_", "RUN_INTERACTIVE_")) for k in options["env"]))
                if "--clean-receipt" in args:
                    receipt = Path(args[args.index("--clean-receipt") + 1])
                    receipt.write_text(json.dumps({"rawReleaseBinarySHA256": raw}))

            with patch.object(staging.subprocess, "run", side_effect=run), \
                    patch.object(staging, "preflight") as check:
                staging.build_and_stage(root, "1" * 40, root, root / "Sparkle.zip")
            check.assert_called_once_with(root, "1" * 40, fresh=False)
            self.assertEqual(len(calls), 3)
            self.assertIn("debug", calls[0])
            self.assertIn("release", calls[1])
            signing = calls[2]
            self.assertTrue(any(path.endswith("verify_signed_bundle.py") for path in signing))
            expected = {"--stage-directory": root, "--output": root / "signing.json",
                        "--sparkle-archive": root / "Sparkle.zip",
                        "--full-test-log": root / "debug.log", "--release-log": root / "release.log",
                        "--full-test-receipt": root / "debug.json", "--clean-build-receipt": root / "release.json",
                        "--binary-sha256": raw, "--commit": "1" * 40,
                        "--local-build-version": staging.bundle.VERIFIED_TRANSCRIPTION_BUILD}
            for option, value in expected.items():
                self.assertEqual(signing[signing.index(option) + 1], str(value))
            self.assertNotIn("install", signing)
            self.assertNotIn("rollback", signing)
