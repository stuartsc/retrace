from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
import plistlib

import stage_companion as release
import stage_worker_wheels as wheels


class CompanionReleaseTests(TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo = Path(__file__).resolve().parents[2]
        self.output = self.private(self.root / "output")

    def private(self, path):
        path.mkdir(parents=True, mode=0o700)
        return path

    def test_working_capsule_detects_changed_payload_and_fences_production(self):
        capsule = release.stage(self.repo, self.output, None, working=True)
        with self.assertRaisesRegex(ValueError, "frozen"):
            release.validate(capsule)
        module = capsule / "scripts/retrace_companion/server.py"
        module.write_bytes(b"# different payload")
        with self.assertRaisesRegex(ValueError, "differ"):
            release.validate(capsule, allow_working=True)

    def test_old_receiver_launch_agents_are_backed_up_without_touching_data(self):
        account = self.private(self.root / "private-account")
        service = self.private(account / "retrace-services/companion")
        releases = self.private(service / "releases")
        self.private(service / "receipts")
        recorded = self.private(service / "data") / "recording"
        recorded.write_bytes(b"authored original")
        original = recorded.stat()
        old = self.private(releases / release.OLD_RELEASE)
        launcher = old / "launcher.py"
        launcher.write_bytes(b"# previously verified launcher")
        agents = self.private(account / "Library/LaunchAgents")
        controls = {}
        for suffix, mode in (("receiver", "serve"), ("worker", "worker")):
            label = "com.retrace.companion-" + suffix
            plist = plistlib.dumps(
                {
                    "Label": label,
                    "KeepAlive": True,
                    "ProgramArguments": [
                        str(account / "outlook/.venv/bin/python"),
                        "-I",
                        str(launcher),
                        mode,
                    ],
                }
            )
            (agents / (label + ".plist")).write_bytes(plist)
            controls[suffix] = (mode, release.sha(plist))
        with (
            patch.object(release, "OLD_LAUNCHER", release.sha(launcher.read_bytes())),
            patch.object(release, "AGENTS", controls),
        ):
            capsule = release.stage(
                self.repo, self.output, "5b2083c1000ffd249ed9f9a6076fab45a105b96f"
            )
            lock = release.validate(capsule)["files"][
                "scripts/audio_worker/runtime-lock.json"
            ]
            runtime = self.private(
                account / "Library/Application Support/Retrace Workers/runtimes" / lock
            )
            (runtime / ".retrace-ready").write_text(lock + "\n")
            self.private(runtime / "bin")
            python = runtime / "bin/python"
            python.write_bytes(b"authored interpreter")
            python.chmod(0o700)
            for _ in range(2):
                backup = release.prepare_on_host(
                    capsule, capsule.name, account, minimum_free=0
                )
            for active in agents.iterdir():
                before = backup / "original" / active.name
                self.assertEqual(before.read_bytes(), active.read_bytes())
                proposed = plistlib.loads(
                    (backup / "proposed" / active.name).read_bytes()
                )
                self.assertEqual(proposed["ProgramArguments"][0], str(python))
                self.assertEqual(proposed["KeepAlive"], True)
            self.assertEqual(recorded.read_bytes(), b"authored original")
            self.assertEqual(
                (recorded.stat().st_ino, recorded.stat().st_mtime_ns),
                (original.st_ino, original.st_mtime_ns),
            )
            with self.assertRaisesRegex(ValueError, "reserve"):
                release.prepare_on_host(
                    capsule, capsule.name, account, minimum_free=2**63
                )


class WheelhouseTests(TestCase):
    def test_locked_mac_arm_wheel_preferred_and_unpinned_or_x86_payload_rejected(self):
        pin = {"version": "1.0", "wheels": ["1" * 64, "2" * 64, "3" * 64]}

        def archive(tag, checksum):
            return {
                "filename": f"package-1.0-{tag}.whl",
                "size": 10,
                "digests": {"sha256": checksum},
                "packagetype": "bdist_wheel",
                "url": "https://files.pythonhosted.org/packages/archive.whl",
            }

        pure = archive("py3-none-any", "1" * 64)
        arm = archive("cp311-cp311-macosx_11_0_arm64", "2" * 64)
        intel = archive("cp311-cp311-macosx_11_0_x86_64", "3" * 64)
        support = wheels.compatible_tags()
        self.assertEqual(
            wheels.select_archive("package", pin, [pure, arm, intel], support)["name"],
            arm["filename"],
        )
        with self.assertRaisesRegex(ValueError, "No compatible"):
            wheels.select_archive(
                "package", pin, [intel, archive("py3-none-any", "4" * 64)], support
            )

    def test_failed_download_leaves_no_published_wheel(self):
        import io

        class Short(io.BytesIO):
            def geturl(self):
                return "https://files.pythonhosted.org/packages/archive.whl"

        with (
            TemporaryDirectory() as td,
            patch.object(wheels, "urlopen", return_value=Short(b"wrong")),
        ):
            target = Path(td)
            item = {
                "name": "archive.whl",
                "size": 5,
                "sha256": "8" * 64,
                "url": "https://files.pythonhosted.org/packages/archive.whl",
            }
            with (
                patch.object(wheels, "RESERVE", 0),
                self.assertRaisesRegex(ValueError, "checksum"),
            ):
                wheels.download(target, item)
            self.assertEqual(list(target.iterdir()), [])
