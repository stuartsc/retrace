import unittest

from package_worker_only import EXECUTABLE, MODULE, PLIST, SEAL, WORKER, check_payload_changes, check_source_changes


class WorkerResourcePackageTests(unittest.TestCase):
    def testRefusesChangesToAnyOtherBuildOrWorkerInput(self):
        approved = ["scripts/" + MODULE, "docs/companion-worker-upgrade.md", "scripts/audio_worker/tests/test_backend_contract.py"]
        check_source_changes(approved)
        for name in ("UI/Retrace.entitlements", "App/AppCoordinator.swift", "Package.resolved",
                     "scripts/package_audio_worker_runtime.py", "scripts/retrace_companion/worker.py",
                     "scripts/audio_worker/runtime-lock.json", "docs/fixtures/release-validation/injected.py"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "another product"):
                check_source_changes([*approved, name])
        with self.assertRaisesRegex(ValueError, "another product"):
            check_source_changes(approved[1:])

    def testRequiresOnlyResignedEnvelopeAndFixedWorkerModuleToChange(self):
        licensed_model = "Contents/Resources/LivePreview/ggml-tiny.bin"
        link = "Contents/Frameworks/Sparkle.framework/Versions/Current"
        unchanged = {licensed_model: "frozen", link: "link:A"}
        allowed = (EXECUTABLE, PLIST, SEAL, WORKER + "manifest.json", WORKER + MODULE)
        old = {**unchanged, **dict.fromkeys(allowed, "before")}
        new = {**unchanged, **dict.fromkeys(allowed, "after")}
        self.assertEqual(check_payload_changes(old, new), sorted(allowed))
        for changed in (dict(new, extra="injected"), {k: v for k, v in new.items() if k != link},
                        {**new, licensed_model: "replacement"}, {**new, link: "link:B"}, {**new, SEAL: old[SEAL]}):
            with self.assertRaisesRegex(ValueError, "Unexpected signed bundle"):
                check_payload_changes(old, changed)
