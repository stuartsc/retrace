from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
import importlib.util
import os
import plistlib
import py_compile
import sqlite3
import subprocess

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

    def has_commit(self, commit):
        return subprocess.run(
            ["git", "-C", self.repo, "cat-file", "-e", commit + "^{commit}"],
            capture_output=True,
            env=os.environ | {"GIT_NO_LAZY_FETCH": "1"},
        ).returncode == 0

    def test_recorded_release_pins_are_preserved(self):
        self.assertEqual(
            release.OLD_RELEASE,
            "5ce1cec12d98f8a96c4bd375cd46618fc6406983d9a6dd295446c0c937eb0688",
        )
        self.assertEqual(
            release.OLD_LAUNCHER,
            "ef91abf691dd34d008bc75f69da33344e9207ab1091dd30e12e80606b5a8e703",
        )
        self.assertEqual(
            release.AGENTS,
            {
                "receiver": (
                    "serve",
                    "06293cce599cb2e25e0c5827658b9cf0704dbccc5a0efa677ac70d7823393ecf",
                ),
                "worker": (
                    "worker",
                    "2cb7f21de8593dd8e1d310e02c8fbb11c858fd771a799b424f17d59149761a00",
                ),
            },
        )
        self.assertEqual(
            release.MANAGED_PREDECESSOR,
            "d2880287102262eb796b3d01fba9d9b87cd5895ef8a0ae78622731fa7984c09a",
        )
        self.assertEqual(
            release.MANAGED_AGENTS,
            {
                "receiver": (
                    "serve",
                    "ed3a8409b0ece98843f2813047c2d2e5744f292ea8ac81cb566b2789a8a5e45d",
                ),
                "worker": (
                    "worker",
                    "b0deed36f63aa934c8224225e3250d5c8356c61a6711bd77c8e22c7d832a9dcf",
                ),
            },
        )
        self.assertEqual(
            release.MANAGED_WORKER_PREDECESSOR,
            "889337dfe8aef8e6f5837b5016f132818254b4b45046389d6e291d3327160b63",
        )
        self.assertEqual(
            release.MANAGED_WORKER_PLIST_SHA256,
            "5cac7b295fc4cf0c5a2b280c8f3bfd960aafa9973a25fdac1df3adfa8a7bfd86",
        )
        self.assertEqual(
            release.MANAGED_TAIL_RECOVERY_PREDECESSOR,
            "c7414786fe0ab65ed48e49540970bd559e9da14e66d9d5a4dd04cfde0c63ea95",
        )
        self.assertEqual(
            release.MANAGED_TAIL_RECOVERY_AGENTS,
            {
                "receiver": (
                    "serve",
                    "5e5d54018d90bfdeb2d9e2577bbab20d8289c1e2539954bdb9305d7cc6edc388",
                ),
                "worker": (
                    "worker",
                    "063fdc8169a5f64c6ff7f6c2322759c06d9340d375c3a18e3099dafa2eb0e10e",
                ),
            },
        )

    def test_pinned_predecessor_manifest_matches_retained_source(self):
        commit = "0e3f67699b14a1057de0a61bd4ff389f111fcd78"
        if not self.has_commit(commit):
            self.skipTest("The shallow checkout omits the recorded predecessor commit")
        capsule = release.stage(self.repo, self.output, commit)
        self.assertEqual(capsule.name, release.MANAGED_PREDECESSOR)
        self.assertEqual(len(release.validate(capsule)["files"]), 26)

    def test_retained_source_matches_the_mixed_worker_pin_and_tail_recovery_allowlist(self):
        worker_commit = "3285be4805feb6300205d00dac48611f4179fbc4"
        tail_recovery_commit = "df5310ad83d042e0ed2389c7fae074bcbfcecaf1"
        if not all(self.has_commit(commit) for commit in (worker_commit, tail_recovery_commit)):
            self.skipTest("The shallow checkout omits the reviewed tail-recovery commits")
        worker = release.stage(self.repo, self.output, worker_commit)
        tail_recovery = release.stage(self.repo, self.output, tail_recovery_commit)
        self.assertEqual(worker.name, release.MANAGED_WORKER_PREDECESSOR)
        self.assertEqual(tail_recovery.name, release.MANAGED_TAIL_RECOVERY_PREDECESSOR)
        older = release.validate(worker)["files"]
        newer = release.validate(tail_recovery)["files"]
        self.assertEqual(older.keys(), newer.keys())
        self.assertEqual(
            {path for path in newer if older[path] != newer[path]}, release.TAIL_RECOVERY_FILES
        )

    def test_frozen_worker_priority_release_has_the_installed_payload(self):
        predecessor_commit = "c7e430b8f1518a62ff361eff5d0804e9ed86be9d"
        priority_commit = "ab591ec2dbd442f0455010c65f9124805fa1f33d"
        if not all(self.has_commit(commit) for commit in (predecessor_commit, priority_commit)):
            self.skipTest("The shallow checkout omits the frozen worker priority commits")
        predecessor = release.stage(self.repo, self.output, predecessor_commit)
        candidate = release.stage(self.repo, self.output, priority_commit)
        self.assertEqual(predecessor.name, release.MANAGED_WORKER_PRIORITY_PREDECESSOR)
        self.assertEqual(candidate.name, release.WORKER_PRIORITY_RELEASE)
        self.assertEqual(priority_commit, release.WORKER_PRIORITY_COMMIT)
        self.assertNotEqual(candidate.name, predecessor.name)
        self.assertEqual(release.validate(candidate)["files"], release.validate(predecessor)["files"])

    def test_prepare_parser_accepts_the_worker_priority_predecessor(self):
        capsule = self.output / release.WORKER_PRIORITY_RELEASE
        with (
            patch("sys.argv", [
                "stage_companion.py", "prepare", "--capsule", str(capsule), "--expect", capsule.name,
                "--predecessor", release.MANAGED_WORKER_PRIORITY_PREDECESSOR,
            ]),
            patch.object(Path, "home", return_value=self.root),
            patch.object(release, "prepare_on_host") as prepare,
            patch("builtins.print"),
        ):
            release.main()
        prepare.assert_called_once_with(
            capsule, capsule.name, self.root, predecessor=release.MANAGED_WORKER_PRIORITY_PREDECESSOR,
        )

    def test_frozen_worker_repair_scoring_release_changes_only_worker_code(self):
        commit = "1e9cd51dbcb887134d851d6ccc7eed5a10530209"
        self.assertEqual(release.WORKER_REPAIR_SCORING_COMMIT, commit)
        self.assertEqual(
            release.WORKER_PRIORITY_PLIST_SHA256,
            "9f0fa5ed05a82b502734002bdfd8986c0318936e900246e3e80cb124227f7f34",
        )
        if not all(self.has_commit(revision) for revision in (release.WORKER_PRIORITY_COMMIT, commit)):
            self.skipTest("The shallow checkout omits the frozen worker repair scoring commits")
        prior = release.stage(self.repo, self.output, release.WORKER_PRIORITY_COMMIT)
        candidate = release.stage(self.repo, self.output, commit)
        self.assertEqual(prior.name, release.WORKER_PRIORITY_RELEASE)
        self.assertEqual(candidate.name, release.WORKER_REPAIR_SCORING_RELEASE)
        older = release.validate(prior)["files"]
        newer = release.validate(candidate)["files"]
        self.assertEqual(older.keys(), newer.keys())
        self.assertEqual(
            {name for name in newer if older[name] != newer[name]}, {"scripts/retrace_companion/worker.py"}
        )

    def test_prepare_parser_accepts_the_installed_worker_and_rejects_the_candidate_as_predecessor(self):
        capsule = self.output / release.WORKER_REPAIR_SCORING_RELEASE
        arguments = ["stage_companion.py", "prepare", "--capsule", str(capsule), "--expect", capsule.name]
        with (
            patch.object(Path, "home", return_value=self.root),
            patch.object(release, "prepare_on_host") as prepare,
            patch("builtins.print"),
        ):
            with patch("sys.argv", arguments + ["--predecessor", release.WORKER_PRIORITY_RELEASE]):
                release.main()
            prepare.assert_called_once_with(
                capsule, capsule.name, self.root, predecessor=release.WORKER_PRIORITY_RELEASE,
            )
            with (
                patch("sys.argv", arguments + ["--predecessor", capsule.name]),
                patch("sys.stderr"),
                self.assertRaises(SystemExit) as error,
            ):
                release.main()
            self.assertEqual(error.exception.code, 2)
            self.assertEqual(prepare.call_count, 1)

    def test_working_capsule_detects_changed_payload_and_fences_production(self):
        capsule = release.stage(self.repo, self.output, None, working=True)
        with self.assertRaisesRegex(ValueError, "frozen"):
            release.validate(capsule)
        module = capsule / "scripts/retrace_companion/server.py"
        module.write_bytes(b"# different payload")
        with self.assertRaisesRegex(ValueError, "differ"):
            release.validate(capsule, allow_working=True)

    def test_only_owned_exact_versioned_launch_agent_link_is_accepted(self):
        service = self.private(self.root / "service")
        releases = self.private(service / "launchd")
        old = self.private(releases / release.OLD_RELEASE)
        agent = self.private(self.root / "agents") / "com.retrace.companion-worker.plist"
        managed = old / agent.name
        managed.write_bytes(b"pinned configuration")
        agent.symlink_to(managed)
        self.assertEqual(release.installed_configuration(agent, service), managed.read_bytes())
        agent.unlink()
        other = self.root / "same-bytes-elsewhere"
        other.write_bytes(managed.read_bytes())
        agent.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "Unexpected launch agent link"):
            release.installed_configuration(agent, service)
        agent.unlink()
        agent.symlink_to(managed)
        managed.unlink()
        managed.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "Unexpected launch agent link"):
            release.installed_configuration(agent, service)

    def test_launch_agent_inode_substitution_before_open_is_refused(self):
        agent = self.root / "agent.plist"
        other = self.root / "new.plist"
        agent.write_bytes(b"original")
        other.write_bytes(b"original")
        open_file = os.open

        def substitute(path, flags):
            other.replace(path)
            return open_file(path, flags)

        with patch.object(release.os, "open", side_effect=substitute):
            with self.assertRaisesRegex(ValueError, "changed before reading"):
                release.installed_configuration(agent, self.root)

    def test_link_replaced_during_read_is_refused(self):
        service = self.private(self.root / "service")
        managed = self.private(self.private(service / "launchd") / release.OLD_RELEASE)
        agent = self.root / "agent.plist"
        file = managed / agent.name
        file.write_bytes(b"original")
        agent.symlink_to(file)
        wrong = self.root / "other.plist"
        wrong.write_bytes(b"original")
        replacement = self.root / "different-link"
        replacement.symlink_to(wrong)
        real_fstat = os.fstat
        calls = 0

        def change_link(fd):
            nonlocal calls
            calls += 1
            if calls == 2:
                replacement.replace(agent)
            return real_fstat(fd)

        with patch.object(release.os, "fstat", side_effect=change_link):
            with self.assertRaisesRegex(ValueError, "changed while reading"):
                release.installed_configuration(agent, service)

    def test_excessively_large_writable_and_multiply_linked_files_are_refused(self):
        agent = self.root / "agent.plist"
        agent.write_bytes(b"x" * 65537)
        with self.assertRaisesRegex(ValueError, "Unexpected launch agent file"):
            release.installed_configuration(agent, self.root)
        agent.write_bytes(b"x")
        agent.chmod(0o620)
        with self.assertRaisesRegex(ValueError, "Unexpected launch agent file"):
            release.installed_configuration(agent, self.root)
        agent.chmod(0o600)
        os.link(agent, self.root / "another-link")
        with self.assertRaisesRegex(ValueError, "Unexpected launch agent file"):
            release.installed_configuration(agent, self.root)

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
            commit = "5b2083c1000ffd249ed9f9a6076fab45a105b96f"
            if not self.has_commit(commit):
                commit = subprocess.check_output(
                    ["git", "-C", self.repo, "rev-parse", "HEAD"], text=True
                ).strip()
            capsule = release.stage(self.repo, self.output, commit)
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


class CompanionHandoffTests(TestCase):
    def setUp(self):
        workspace = TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.service = Path(workspace.name).resolve()
        data = self.service / "data"
        data.mkdir(mode=0o700)
        self.lock = data / ".inference.lock"
        self.lock.touch(mode=0o600)
        self.db = sqlite3.connect(data / "delivery.sqlite", isolation_level=None)
        self.addCleanup(self.db.close)
        (data / "delivery.sqlite").chmod(0o600)
        self.db.executescript("""
            PRAGMA application_id=1381253968;
            PRAGMA user_version=2;
            CREATE TABLE jobs(state TEXT);
            CREATE TABLE execution_grants(job_id TEXT);
            INSERT INTO jobs VALUES ('acknowledged');
        """)

    def test_forward_handoff_refuses_running_legacy_work_and_locks_out_another_handoff(self):
        for state in ("running", "pending", "complete"):
            self.db.execute("UPDATE jobs SET state=?", (state,))
            with self.assertRaisesRegex(ValueError, "drained"), release.drained_service(self.service):
                self.fail("A launch agent would be switched while a job remained")
        self.db.execute("UPDATE jobs SET state='acknowledged'")
        self.db.execute("INSERT INTO execution_grants VALUES ('abc')")
        with self.assertRaisesRegex(ValueError, "drained"), release.drained_service(self.service):
            self.fail("Lease survived the handoff")
        self.db.execute("DELETE FROM execution_grants")
        with release.drained_service(self.service):
            with self.assertRaises(BlockingIOError), release.drained_service(self.service):
                self.fail("Two switches acquired the sole worker lock")

    def test_rollback_requires_new_owner_table_and_no_unjoined_group(self):
        with self.assertRaisesRegex(ValueError, "owner"), release.drained_service(self.service, rollback=True):
            self.fail("Missing proof was accepted")
        self.db.execute("CREATE TABLE execution_owner(pgid INTEGER)")
        self.db.execute("INSERT INTO execution_owner VALUES(123)")
        for rollback in (False, True):
            with self.assertRaisesRegex(ValueError, "owner"), release.drained_service(self.service, rollback=rollback):
                self.fail("Would have launched a predecessor that ignores the owner record")
        self.db.execute("DELETE FROM execution_owner")
        with release.drained_service(self.service, rollback=True):
            pass

    def test_foreign_database_or_replaced_lock_is_never_a_drain_receipt(self):
        self.db.execute("PRAGMA application_id=1")
        with self.assertRaisesRegex(ValueError, "ledger"), release.drained_service(self.service):
            self.fail("Foreign queue")
        self.db.execute("PRAGMA application_id=1381253968")
        self.lock.unlink()
        self.lock.symlink_to(self.lock.with_name("delivery.sqlite"))
        with self.assertRaises((ValueError, OSError)), release.drained_service(self.service):
            self.fail("Replaced lock")


class ManagedCompanionReleaseTests(TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.account = self.directory(self.root / "account")
        self.service = self.directory(self.account / "retrace-services/companion")
        self.releases = self.directory(self.service / "releases")
        self.receipts = self.directory(self.service / "receipts")
        self.output = self.directory(self.root / "output")
        self.launcher = b"# retained launcher\n"
        self.worker = "scripts/audio_worker/outlook_backend.py"
        self.lock = "scripts/audio_worker/runtime-lock.json"
        self.server = "scripts/retrace_companion/server.py"
        self.worker_contract = "scripts/audio_worker/contract.py"
        self.companion_contract = "scripts/retrace_companion/contract.py"
        self.repair = "scripts/retrace_companion/repair.py"
        self.orchestration = "scripts/retrace_companion/worker.py"
        self.queue = "scripts/retrace_companion/queue.py"
        self.readiness = "scripts/audio_worker/readiness.py"
        self.local_job = "scripts/retrace_companion/local_job.py"
        self.execution = "scripts/retrace_companion/execution.py"
        self.watchdog = "scripts/retrace_companion/lease_watchdog.py"
        self.files = {
            self.worker: b"# predecessor worker\n",
            self.lock: b"{}\n",
            self.server: b"# receiver\n",
            self.worker_contract: b"# original audio contract\n",
            self.companion_contract: b"# original companion contract\n",
            "scripts/audio_worker/readiness.wav": b"synthetic audio",
            self.orchestration: b"# predecessor orchestration\n",
            self.repair: b"# predecessor repair\n",
            self.queue: b"# predecessor queue\n",
            self.readiness: b"# predecessor readiness\n",
            self.local_job: b"# predecessor local job\n",
            self.execution: b"# predecessor execution\n",
            self.watchdog: b"# predecessor watchdog\n",
            "scripts/retrace_companion/worker_health.py": b"# predecessor health\n",
        }
        self.old = self.capsule(self.releases, self.files, installed=True)
        self.runtime = self.directory(
            self.account
            / "Library/Application Support/Retrace Workers/runtimes"
            / release.sha(self.files[self.lock])
        )
        (self.runtime / ".retrace-ready").write_text(self.runtime.name + "\n")
        self.python = self.directory(self.runtime / "bin") / "python"
        self.python.write_bytes(b"synthetic interpreter")
        self.python.chmod(0o700)
        self.launchd = self.directory(self.directory(self.service / "launchd") / self.old.name)
        self.agents = self.directory(self.account / "Library/LaunchAgents")
        pins = {}
        for suffix, mode in (("receiver", "serve"), ("worker", "worker")):
            label = "com.retrace.companion-" + suffix
            data = plistlib.dumps(
                {
                    "Label": label,
                    "KeepAlive": True,
                    "ProgramArguments": [
                        str(self.python), "-I", str(self.old / "launcher.py"), mode
                    ],
                }
            )
            managed = self.launchd / (label + ".plist")
            managed.write_bytes(data)
            (self.agents / managed.name).symlink_to(managed)
            pins[suffix] = (mode, release.sha(data))
        for name, value in {
            "MANAGED_PREDECESSOR": self.old.name,
            "MANAGED_AGENTS": pins,
            "OLD_LAUNCHER": release.sha(self.launcher),
        }.items():
            override = patch.object(release, name, value)
            override.start()
            self.addCleanup(override.stop)
        self.new_files = self.files | {
            self.worker: b"# updated worker\n",
            self.orchestration: b"# updated orchestration\n",
            self.repair: b"# updated repair\n",
        }
        self.tail_recovery_files = self.new_files | {
            self.worker_contract: b"# tail recovery audio contract\n",
            self.companion_contract: b"# tail recovery companion contract\n",
            self.orchestration: b"# tail recovery orchestration\n",
            self.repair: b"# tail recovery repair\n",
        }
        self.remote_speech_retry_changes = {
            self.worker: b"# remote speech worker\n",
            self.readiness: b"# remote speech readiness\n",
            self.local_job: b"# remote speech local job\n",
            self.execution: b"# remote speech execution\n",
            self.watchdog: b"# remote speech watchdog\n",
            self.orchestration: b"# unresolved exit cleanup\n",
            self.queue: b"# cleanup queue guard\n",
        }

    def directory(self, path):
        path.mkdir(parents=True, mode=0o700)
        return path

    def capsule(self, parent, files, *, installed=False, provisional=False, commit=None):
        data = release.encoded(
            {
                "version": 1,
                "commit": commit or ("1" if installed else "2") * 40,
                "provisional": provisional,
                "originalLauncherSHA256": release.sha(self.launcher),
                "files": {name: release.sha(content) for name, content in files.items()},
            }
        )
        target = self.directory(parent / release.sha(data))
        (target / "manifest.json").write_bytes(data)
        if installed:
            (target / "launcher.py").write_bytes(self.launcher)
        for name, content in files.items():
            path = target / name
            path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            path.write_bytes(content)
        return target

    def prepare(self, new, predecessor=None):
        return release.prepare_on_host(
            new, new.name, self.account, minimum_free=0,
            predecessor=self.old.name if predecessor is None else predecessor,
        )

    def configure_mixed_predecessors(self, worker_files=None):
        worker = self.capsule(
            self.releases, self.new_files if worker_files is None else worker_files,
            installed=True,
        )
        worker_launchd = self.directory(self.launchd.parent / worker.name)
        for name, value in {
            "MANAGED_WORKER_PREDECESSOR": worker.name,
            "MANAGED_WORKER_PLIST_SHA256": self.point_agent_at_release("worker", worker_launchd),
        }.items():
            override = patch.object(release, name, value)
            override.start()
            self.addCleanup(override.stop)
        return worker

    def configure_tail_recovery_predecessor(self):
        predecessor = self.capsule(self.releases, self.tail_recovery_files, installed=True)
        launchd = self.directory(self.launchd.parent / predecessor.name)
        pins = {
            suffix: (mode, self.point_agent_at_release(suffix, launchd))
            for suffix, mode in (("receiver", "serve"), ("worker", "worker"))
        }
        for name, value in {
            "MANAGED_TAIL_RECOVERY_PREDECESSOR": predecessor.name,
            "MANAGED_TAIL_RECOVERY_AGENTS": pins,
        }.items():
            override = patch.object(release, name, value)
            override.start()
            self.addCleanup(override.stop)
        return predecessor

    def configure_worker_priority_predecessor(self):
        files = self.tail_recovery_files | self.remote_speech_retry_changes
        predecessor = self.capsule(self.releases, files, installed=True)
        launchd = self.directory(self.launchd.parent / predecessor.name)
        pins = {}
        for suffix, mode in (("receiver", "serve"), ("worker", "worker")):
            self.point_agent_at_release(suffix, launchd)
            managed = launchd / f"com.retrace.companion-{suffix}.plist"
            configuration = plistlib.loads(managed.read_bytes())
            if suffix == "worker":
                configuration.update(ProcessType="Background", Nice=10, LowPriorityIO=True)
            data = plistlib.dumps(configuration) + b"\n"
            managed.write_bytes(data)
            pins[suffix] = (mode, release.sha(data))
        for name, value in {
            "MANAGED_WORKER_PRIORITY_PREDECESSOR": predecessor.name,
            "MANAGED_WORKER_PRIORITY_AGENTS": pins,
        }.items():
            override = patch.object(release, name, value)
            override.start()
            self.addCleanup(override.stop)
        return predecessor, files

    def configure_worker_repair_scoring_predecessors(self, *, worker_changes=None):
        receiver, files = self.configure_worker_priority_predecessor()
        worker = self.capsule(
            self.releases, files | (worker_changes or {}), installed=True,
            commit=release.WORKER_PRIORITY_COMMIT,
        )
        launchd = self.directory(self.launchd.parent / worker.name)
        self.point_agent_at_release("worker", launchd)
        managed = launchd / "com.retrace.companion-worker.plist"
        configuration = plistlib.loads(managed.read_bytes())
        configuration["ProgramArguments"] = [
            "/usr/sbin/taskpolicy", "-c", "utility", "-d", "throttle", *configuration["ProgramArguments"],
        ]
        configuration["ProcessType"] = "Standard"
        data = plistlib.dumps(configuration) + b"\n"
        managed.write_bytes(data)
        for name, value in {
            "WORKER_PRIORITY_RELEASE": worker.name,
            "WORKER_PRIORITY_PLIST_SHA256": release.sha(data),
        }.items():
            override = patch.object(release, name, value)
            override.start()
            self.addCleanup(override.stop)
        updated = files | {self.orchestration: b"# repair scoring worker\n"}
        candidate = self.capsule(self.output, updated, commit=release.WORKER_REPAIR_SCORING_COMMIT)
        override = patch.object(release, "WORKER_REPAIR_SCORING_RELEASE", candidate.name)
        override.start()
        self.addCleanup(override.stop)
        return receiver, worker, candidate, updated

    def point_agent_at_release(self, suffix, launchd):
        active = self.agents / f"com.retrace.companion-{suffix}.plist"
        configuration = plistlib.loads(active.read_bytes())
        configuration["ProgramArguments"][2] = str(self.releases / launchd.name / "launcher.py")
        data = plistlib.dumps(configuration)
        managed = launchd / active.name
        managed.write_bytes(data)
        active.unlink()
        active.symlink_to(managed)
        return release.sha(data)

    def cache(self, capsule, name):
        source = capsule / name
        target = Path(importlib.util.cache_from_source(str(source), optimization=""))
        target.parent.mkdir(mode=0o700, exist_ok=True)
        py_compile.compile(
            str(source), cfile=str(target), doraise=True, optimize=0,
            invalidation_mode=py_compile.PycInvalidationMode.TIMESTAMP,
        )
        target.chmod(0o600)
        return target

    def assert_unpublished(self, *other_releases):
        self.assertEqual(set(self.releases.iterdir()), {self.old, *other_releases})
        self.assertEqual(list(self.receipts.iterdir()), [])

    def test_verified_predecessor_caches_are_preserved_and_omitted_from_stage(self):
        caches = [self.cache(self.old, name) for name in (self.worker, self.server)]
        before = {cache: cache.read_bytes() for cache in caches}
        candidate = self.capsule(self.output, self.new_files)
        receipt = self.prepare(candidate)
        self.assertEqual(self.prepare(candidate), receipt)
        ready = self.releases / candidate.name
        self.assertEqual(list(ready.rglob("__pycache__")), [])
        self.assertEqual({cache: cache.read_bytes() for cache in caches}, before)

    def test_managed_predecessor_rejects_unreproducible_cache_bytes(self):
        candidate = self.capsule(self.output, self.new_files)
        cache = self.cache(self.old, self.worker)
        data = cache.read_bytes()
        for offset in (0, 4, 8, 12, 16, len(data) // 2, len(data) - 1):
            with self.subTest(offset=offset):
                damaged = bytearray(data)
                damaged[offset] ^= 1
                cache.write_bytes(damaged)
                with self.assertRaisesRegex(ValueError, "cache"):
                    self.prepare(candidate)
                self.assert_unpublished()

    def test_managed_predecessor_rejects_unexpected_cache_entries_and_permissions(self):
        candidate = self.capsule(self.output, self.new_files)
        cache = self.cache(self.old, self.worker)
        unknown = cache.with_name("unknown." + cache.name)
        unknown.write_bytes(cache.read_bytes())
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.prepare(candidate)
        unknown.unlink()
        for path, normal_mode, bad_mode in (
            (cache, 0o600, 0o640),
            (cache.parent, 0o700, 0o750),
        ):
            with self.subTest(path=path):
                path.chmod(bad_mode)
                with self.assertRaisesRegex(ValueError, "private"):
                    self.prepare(candidate)
                path.chmod(normal_mode)
        data = cache.read_bytes()
        outside = self.root / "outside.pyc"
        outside.write_bytes(data)
        outside.chmod(0o600)
        cache.unlink()
        cache.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "entry"):
            self.prepare(candidate)
        cache.unlink()
        os.link(outside, cache)
        with self.assertRaisesRegex(ValueError, "entry"):
            self.prepare(candidate)
        self.assert_unpublished()

    def test_candidate_and_new_prepared_release_reject_even_valid_caches(self):
        candidate = self.capsule(self.output, self.new_files)
        cache = self.cache(candidate, self.worker)
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.prepare(candidate)
        self.assert_unpublished()
        cache.unlink()
        cache.parent.rmdir()
        self.prepare(candidate)
        self.cache(self.releases / candidate.name, self.worker)
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.prepare(candidate)

    def test_managed_worker_changes_prepare_and_retry_without_touching_predecessor(self):
        candidate = self.capsule(self.output, self.new_files)
        receipt = self.prepare(candidate)
        self.assertEqual(self.prepare(candidate), receipt)
        ready = self.releases / candidate.name
        self.assertEqual((ready / self.worker).read_bytes(), self.new_files[self.worker])
        self.assertEqual((self.old / self.worker).read_bytes(), self.files[self.worker])
        self.assertEqual((ready / "launcher.py").read_bytes(), self.launcher)
        for active in self.agents.iterdir():
            self.assertEqual(active.readlink(), self.launchd / active.name)
            original = (receipt / "original" / active.name).read_bytes()
            self.assertEqual(original, active.read_bytes())
            expected = plistlib.loads(original)
            if active.name.endswith("-worker.plist"):
                expected["ProgramArguments"][2] = str(ready / "launcher.py")
            else:
                self.assertEqual((receipt / "proposed" / active.name).read_bytes(), original)
            proposed = plistlib.loads((receipt / "proposed" / active.name).read_bytes())
            self.assertEqual(proposed, expected)

        (ready / self.worker).write_bytes(b"# tampered prepared code\n")
        with self.assertRaisesRegex(ValueError, "differ"):
            self.prepare(candidate)
        self.assertEqual((ready / self.worker).read_bytes(), b"# tampered prepared code\n")
        (ready / self.worker).write_bytes(self.new_files[self.worker])
        saved = receipt / "original/com.retrace.companion-worker.plist"
        saved.write_bytes(b"damaged rollback plist")
        with self.assertRaisesRegex(ValueError, "Unexpected saved launch configuration"):
            self.prepare(candidate)
        self.assertEqual(saved.read_bytes(), b"damaged rollback plist")

    def test_mixed_predecessors_prepare_both_services_and_retry(self):
        worker = self.configure_mixed_predecessors()
        caches = [self.cache(self.old, self.server), self.cache(worker, self.worker)]
        cache_bytes = {path: path.read_bytes() for path in caches}
        previous = {
            agent: (agent.readlink(), agent.read_bytes()) for agent in self.agents.iterdir()
        }
        candidate = self.capsule(self.output, self.tail_recovery_files)
        receipt = self.prepare(candidate, worker.name)
        self.assertEqual(self.prepare(candidate, worker.name), receipt)
        ready = self.releases / candidate.name
        self.assertEqual((ready / "launcher.py").read_bytes(), self.launcher)
        self.assertEqual(list(ready.rglob("__pycache__")), [])
        self.assertEqual({path: path.read_bytes() for path in caches}, cache_bytes)
        self.assertEqual(
            {agent: (agent.readlink(), agent.read_bytes()) for agent in self.agents.iterdir()},
            previous,
        )
        for agent, (_, original) in previous.items():
            self.assertEqual((receipt / "original" / agent.name).read_bytes(), original)
            expected = plistlib.loads(original)
            expected["ProgramArguments"][2] = str(ready / "launcher.py")
            self.assertEqual(
                plistlib.loads((receipt / "proposed" / agent.name).read_bytes()), expected
            )
        self.assertEqual(
            set(self.launchd.parent.iterdir()), {self.launchd, self.launchd.parent / worker.name}
        )
        proposed = receipt / "proposed/com.retrace.companion-receiver.plist"
        proposed.write_bytes(b"tampered proposal")
        with self.assertRaisesRegex(ValueError, "Unexpected saved launch configuration"):
            self.prepare(candidate, worker.name)
        self.assertEqual(proposed.read_bytes(), b"tampered proposal")

    def test_mixed_predecessors_reject_manifest_code_and_launcher_tampering(self):
        worker = self.configure_mixed_predecessors()
        candidate = self.capsule(self.output, self.tail_recovery_files)
        for predecessor in (self.old, worker):
            for name in ("manifest.json", self.server, "launcher.py"):
                with self.subTest(predecessor=predecessor, file=name):
                    path = predecessor / name
                    original = path.read_bytes()
                    path.write_bytes(original + b"\n")
                    with self.assertRaisesRegex(ValueError, "manifest hash|differ"):
                        self.prepare(candidate, worker.name)
                    path.write_bytes(original)
                    self.assert_unpublished(worker)

    def test_mixed_predecessors_require_exact_targets_and_configuration_bytes(self):
        worker = self.configure_mixed_predecessors()
        candidate = self.capsule(self.output, self.tail_recovery_files)
        for agent in self.agents.iterdir():
            with self.subTest(agent=agent.name):
                target = agent.readlink()
                original = target.read_bytes()
                elsewhere = self.root / agent.name
                elsewhere.write_bytes(original)
                agent.unlink()
                agent.symlink_to(elsewhere)
                with self.assertRaisesRegex(ValueError, "Unexpected launch agent link"):
                    self.prepare(candidate, worker.name)
                agent.unlink()
                agent.symlink_to(target)
                target.write_bytes(original + b"\n")
                with self.assertRaisesRegex(ValueError, "since the read-only inventory"):
                    self.prepare(candidate, worker.name)
                target.write_bytes(original)
                target.chmod(0o620)
                with self.assertRaisesRegex(ValueError, "Unexpected launch agent file"):
                    self.prepare(candidate, worker.name)
                target.chmod(0o600)
                self.assert_unpublished(worker)

    def test_mixed_predecessors_allow_only_the_previous_reviewed_worker_changes(self):
        changed_receiver = {self.server: b"changed receiver in the worker-only rollout"}
        worker = self.configure_mixed_predecessors(self.new_files | changed_receiver)
        candidate = self.capsule(self.output, self.tail_recovery_files | changed_receiver)
        with self.assertRaisesRegex(ValueError, "between the installed companion releases"):
            self.prepare(candidate, worker.name)
        self.assert_unpublished(worker)

    def test_mixed_predecessors_require_complete_recovery_change_and_reject_other_changes(self):
        worker = self.configure_mixed_predecessors()
        variations = (
            (self.worker_contract, self.files[self.worker_contract], "contract"),
            (self.companion_contract, self.files[self.companion_contract], "contract"),
            (self.orchestration, self.new_files[self.orchestration], "tail-recovery"),
            (self.repair, self.new_files[self.repair], "tail-recovery"),
            (self.worker, b"changed installed backend", "tail-recovery"),
            (self.server, b"changed receiver", "tail-recovery"),
            (self.lock, b"changed lock", "locked runtime"),
        )
        for name, data, error in variations:
            with self.subTest(file=name):
                candidate = self.capsule(self.output, self.tail_recovery_files | {name: data})
                with self.assertRaisesRegex(ValueError, error):
                    self.prepare(candidate, worker.name)
                self.assert_unpublished(worker)

    def test_tail_recovery_predecessor_prepares_both_agents_without_changing_installed_pair(self):
        predecessor = self.configure_tail_recovery_predecessor()
        cache = self.cache(predecessor, self.execution)
        cache_bytes = cache.read_bytes()
        originals = {
            agent: (agent.readlink(), agent.read_bytes()) for agent in self.agents.iterdir()
        }
        files = self.tail_recovery_files | self.remote_speech_retry_changes
        candidate = self.capsule(self.output, files)
        receipt = self.prepare(candidate, predecessor.name)
        self.assertEqual(self.prepare(candidate, predecessor.name), receipt)
        ready = self.releases / candidate.name
        self.assertEqual(release.read_release(ready, installed=True)[1], files | {
            "launcher.py": self.launcher,
            "manifest.json": (candidate / "manifest.json").read_bytes(),
        })
        self.assertEqual(cache.read_bytes(), cache_bytes)
        for agent, (link, original) in originals.items():
            self.assertEqual(agent.readlink(), link)
            self.assertEqual(agent.read_bytes(), original)
            self.assertEqual((receipt / "original" / agent.name).read_bytes(), original)
            expected = plistlib.loads(original)
            expected["ProgramArguments"][2] = str(ready / "launcher.py")
            self.assertEqual(
                plistlib.loads((receipt / "proposed" / agent.name).read_bytes()), expected
            )

    def test_tail_recovery_predecessor_requires_exact_remote_retry_changes(self):
        predecessor = self.configure_tail_recovery_predecessor()
        complete = self.tail_recovery_files | self.remote_speech_retry_changes
        for name in self.remote_speech_retry_changes:
            with self.subTest(unchanged=name):
                candidate = self.capsule(self.output, complete | {name: self.tail_recovery_files[name]})
                with self.assertRaisesRegex(ValueError, "remote-speech retry changes"):
                    self.prepare(candidate, predecessor.name)
        for changes in ({self.lock: b"changed runtime"}, {self.server: b"changed server"},
                        {"scripts/audio_worker/extra.py": b"unexpected module"}):
            with self.subTest(extra=changes.keys()):
                candidate = self.capsule(self.output, complete | changes)
                with self.assertRaisesRegex(ValueError, "remote-speech retry changes"):
                    self.prepare(candidate, predecessor.name)
        candidate = self.capsule(
            self.output, {name: data for name, data in complete.items() if name != self.lock}
        )
        with self.assertRaisesRegex(ValueError, "remote-speech retry changes"):
            self.prepare(candidate, predecessor.name)
        self.assert_unpublished(predecessor)

    def test_tail_recovery_predecessor_rejects_agent_and_launcher_drift(self):
        predecessor = self.configure_tail_recovery_predecessor()
        candidate = self.capsule(
            self.output, self.tail_recovery_files | self.remote_speech_retry_changes
        )
        for agent in self.agents.iterdir():
            with self.subTest(agent=agent.name):
                target = agent.readlink()
                original = target.read_bytes()
                target.write_bytes(original + b"\n")
                with self.assertRaisesRegex(ValueError, "since the read-only inventory"):
                    self.prepare(candidate, predecessor.name)
                target.write_bytes(original)
                agent.unlink()
                agent.symlink_to(self.launchd / agent.name)
                with self.assertRaisesRegex(ValueError, "Unexpected launch agent link"):
                    self.prepare(candidate, predecessor.name)
                agent.unlink()
                agent.symlink_to(target)
        launcher = predecessor / "launcher.py"
        launcher.write_bytes(b"# changed launcher\n")
        with self.assertRaisesRegex(ValueError, "differ"):
            self.prepare(candidate, predecessor.name)
        self.assert_unpublished(predecessor)

    def test_running_priority_release_only_accepts_reproducible_installed_caches(self):
        predecessor, files = self.configure_worker_priority_predecessor()
        candidate = self.capsule(self.output, files, commit=release.WORKER_PRIORITY_COMMIT)
        with patch.object(release, "WORKER_PRIORITY_RELEASE", candidate.name):
            self.prepare(candidate, predecessor=predecessor.name)
            installed = self.releases / candidate.name
            cache = self.cache(installed, self.worker)
            raw = cache.read_bytes()
            with self.assertRaises(ValueError):
                release.read_release(installed, installed=True)
            with self.assertRaises(ValueError):
                release.read_release(candidate, verify_caches=True)
            release.read_release(installed, installed=True, verify_caches=True)
            self.assertEqual(cache.read_bytes(), raw)
            cache.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
            with self.assertRaisesRegex(ValueError, "cache"):
                release.read_release(installed, installed=True, verify_caches=True)

    def test_worker_priority_changes_only_worker_arguments_and_process_type(self):
        predecessor, files = self.configure_worker_priority_predecessor()
        cache = self.cache(predecessor, self.execution)
        cached = cache.read_bytes()
        agents = {agent: (agent.readlink(), agent.read_bytes()) for agent in self.agents.iterdir()}
        candidate = self.capsule(self.output, files, commit=release.WORKER_PRIORITY_COMMIT)
        with patch.object(release, "WORKER_PRIORITY_RELEASE", candidate.name):
            receipt = self.prepare(candidate, predecessor.name)
            self.assertEqual(self.prepare(candidate, predecessor.name), receipt)
        ready = self.releases / candidate.name
        self.assertEqual(
            release.read_release(ready, installed=True)[1],
            files | {"launcher.py": self.launcher, "manifest.json": (candidate / "manifest.json").read_bytes()},
        )
        self.assertEqual(cache.read_bytes(), cached)
        self.assertEqual(list(ready.rglob("__pycache__")), [])
        for agent, (target, original) in agents.items():
            self.assertEqual(agent.readlink(), target)
            self.assertEqual(agent.read_bytes(), original)
            self.assertEqual((receipt / "original" / agent.name).read_bytes(), original)
            proposed = (receipt / "proposed" / agent.name).read_bytes()
            if agent.name.endswith("-receiver.plist"):
                self.assertEqual(proposed, original)
            else:
                expected = plistlib.loads(original)
                expected["ProcessType"] = "Standard"
                expected["ProgramArguments"] = [
                    "/usr/sbin/taskpolicy", "-c", "utility", "-d", "throttle",
                    str(self.python), "-I", str(ready / "launcher.py"), "worker",
                ]
                self.assertEqual(plistlib.loads(proposed), expected)

    def test_worker_priority_refuses_an_unpinned_or_reused_release(self):
        predecessor, files = self.configure_worker_priority_predecessor()
        candidate = self.capsule(self.output, files, commit=release.WORKER_PRIORITY_COMMIT)
        with self.assertRaisesRegex(ValueError, "frozen worker priority release"):
            self.prepare(candidate, predecessor.name)
        for wrong_commit in ("1" * 40, "3" * 40):
            with self.subTest(commit=wrong_commit):
                candidate = self.capsule(self.output, files, commit=wrong_commit)
                with (
                    patch.object(release, "WORKER_PRIORITY_RELEASE", candidate.name),
                    self.assertRaisesRegex(ValueError, "frozen worker priority release"),
                ):
                    self.prepare(candidate, predecessor.name)
        self.assert_unpublished(predecessor)

    def test_worker_priority_refuses_any_payload_change(self):
        predecessor, files = self.configure_worker_priority_predecessor()
        variations = (
            files | {self.worker: b"changed worker"},
            files | {self.server: b"changed receiver"},
            files | {self.lock: b"changed runtime lock"},
            files | {"scripts/audio_worker/extra.py": b"extra module"},
            {name: data for name, data in files.items() if name != self.execution},
        )
        for variant in variations:
            candidate = self.capsule(self.output, variant, commit=release.WORKER_PRIORITY_COMMIT)
            with (
                patch.object(release, "WORKER_PRIORITY_RELEASE", candidate.name),
                self.assertRaisesRegex(ValueError, "preserve the installed companion payload"),
            ):
                self.prepare(candidate, predecessor.name)
        self.assert_unpublished(predecessor)

    def test_worker_priority_refuses_drift_in_both_services_and_original_launcher(self):
        predecessor, files = self.configure_worker_priority_predecessor()
        candidate = self.capsule(self.output, files, commit=release.WORKER_PRIORITY_COMMIT)
        with patch.object(release, "WORKER_PRIORITY_RELEASE", candidate.name):
            for agent in self.agents.iterdir():
                with self.subTest(agent=agent.name):
                    linked = agent.readlink()
                    data = linked.read_bytes()
                    agent.unlink()
                    agent.symlink_to(self.launchd / agent.name)
                    with self.assertRaisesRegex(ValueError, "Unexpected launch agent link"):
                        self.prepare(candidate, predecessor.name)
                    agent.unlink()
                    agent.symlink_to(linked)
                    linked.write_bytes(data + b"\n")
                    with self.assertRaisesRegex(ValueError, "since the read-only inventory"):
                        self.prepare(candidate, predecessor.name)
                    linked.write_bytes(data)
            launcher = predecessor / "launcher.py"
            launcher.write_bytes(b"# changed launcher\n")
            with self.assertRaisesRegex(ValueError, "differ"):
                self.prepare(candidate, predecessor.name)
            launcher.write_bytes(self.launcher)
            (self.runtime / ".retrace-ready").write_text("wrong\n")
            with self.assertRaisesRegex(ValueError, "locked runtime"):
                self.prepare(candidate, predecessor.name)
        self.assert_unpublished(predecessor)

    def test_worker_repair_accepts_exact_bytes_emitted_by_previous_preparation(self):
        receiver, files = self.configure_worker_priority_predecessor()
        worker = self.capsule(self.output, files, commit=release.WORKER_PRIORITY_COMMIT)
        active = self.agents / "com.retrace.companion-worker.plist"
        with patch.object(release, "WORKER_PRIORITY_RELEASE", worker.name):
            previous = self.prepare(worker, receiver.name)
            data = (previous / "proposed" / active.name).read_bytes()
            installed = self.directory(self.launchd.parent / worker.name) / active.name
            installed.write_bytes(data)
            active.unlink()
            active.symlink_to(installed)
            candidate = self.capsule(
                self.output, files | {self.orchestration: b"# scoring repair\n"},
                commit=release.WORKER_REPAIR_SCORING_COMMIT,
            )
            with (
                patch.object(release, "WORKER_PRIORITY_PLIST_SHA256", release.sha(data)),
                patch.object(release, "WORKER_REPAIR_SCORING_RELEASE", candidate.name),
            ):
                receipt = self.prepare(candidate, worker.name)
            self.assertEqual((receipt / "original" / active.name).read_bytes(), data)
            self.assertEqual(active.read_bytes(), data)
            new = plistlib.loads((receipt / "proposed" / active.name).read_bytes())
            expected = plistlib.loads(data)
            expected["ProgramArguments"][-2] = str(self.releases / candidate.name / "launcher.py")
            self.assertEqual(new, expected)

    def test_running_scoring_release_proves_only_its_own_installed_caches(self):
        _, worker, candidate, _ = self.configure_worker_repair_scoring_predecessors()
        self.prepare(candidate, worker.name)
        installed = self.releases / candidate.name
        cache = self.cache(installed, self.orchestration)
        raw = cache.read_bytes()
        with self.assertRaises(ValueError):
            release.read_release(installed, installed=True)
        with self.assertRaises(ValueError):
            release.read_release(candidate, verify_caches=True)
        release.read_release(installed, installed=True, verify_caches=True)
        self.assertEqual(cache.read_bytes(), raw)
        cache.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, "cache"):
            release.read_release(installed, installed=True, verify_caches=True)
        with self.assertRaisesRegex(ValueError, "Unknown companion release predecessor"):
            self.prepare(candidate, candidate.name)

    def test_worker_repair_scoring_stages_only_worker_code_and_preserves_both_agents(self):
        receiver, worker, candidate, files = self.configure_worker_repair_scoring_predecessors()
        caches = [self.cache(receiver, self.server), self.cache(worker, self.orchestration)]
        cached = {cache: cache.read_bytes() for cache in caches}
        agents = {agent: (agent.readlink(), agent.read_bytes()) for agent in self.agents.iterdir()}
        receipt = self.prepare(candidate, worker.name)
        self.assertEqual(self.prepare(candidate, worker.name), receipt)
        ready = self.releases / candidate.name
        self.assertEqual(
            release.read_release(ready, installed=True)[1],
            files | {"launcher.py": self.launcher, "manifest.json": (candidate / "manifest.json").read_bytes()},
        )
        self.assertEqual(list(ready.rglob("__pycache__")), [])
        self.assertEqual({cache: cache.read_bytes() for cache in caches}, cached)
        for agent, (link, original) in agents.items():
            self.assertEqual(agent.readlink(), link)
            self.assertEqual(agent.read_bytes(), original)
            saved = receipt / "original" / agent.name
            proposed = receipt / "proposed" / agent.name
            self.assertEqual(saved.read_bytes(), original)
            if agent.name.endswith("-receiver.plist"):
                self.assertEqual(proposed.read_bytes(), original)
            else:
                expected = plistlib.loads(original)
                expected["ProgramArguments"][-2] = str(ready / "launcher.py")
                self.assertEqual(plistlib.loads(proposed.read_bytes()), expected)
            for path in (saved, proposed):
                data = path.read_bytes()
                path.write_bytes(data + b"\n")
                with self.assertRaisesRegex(ValueError, "Unexpected saved launch configuration"):
                    self.prepare(candidate, worker.name)
                path.write_bytes(data)

    def test_worker_repair_scoring_requires_the_frozen_candidate_and_predecessor_pair(self):
        receiver, worker, candidate, files = self.configure_worker_repair_scoring_predecessors()
        with self.assertRaisesRegex(ValueError, "frozen worker priority release"):
            self.prepare(candidate, receiver.name)
        with self.assertRaisesRegex(ValueError, "frozen worker repair scoring"):
            self.prepare(candidate, self.old.name)
        wrong_commit = self.capsule(self.output, files, commit="3" * 40)
        with self.assertRaisesRegex(ValueError, "frozen worker repair scoring"):
            self.prepare(wrong_commit, worker.name)
        with (
            patch.object(release, "WORKER_REPAIR_SCORING_RELEASE", wrong_commit.name),
            self.assertRaisesRegex(ValueError, "frozen worker repair scoring"),
        ):
            self.prepare(wrong_commit, worker.name)
        self.assert_unpublished(receiver, worker)

    def test_worker_repair_scoring_rejects_missing_or_extra_changes(self):
        receiver, worker, _, files = self.configure_worker_repair_scoring_predecessors()
        variations = (
            files | {self.orchestration: (worker / self.orchestration).read_bytes()},
            files | {self.worker: b"changed second worker module"},
            files | {self.server: b"changed receiver"},
            files | {self.lock: b"changed runtime lock"},
            files | {"scripts/retrace_companion/extra.py": b"extra module"},
            {name: data for name, data in files.items() if name != self.execution},
        )
        for variant in variations:
            candidate = self.capsule(self.output, variant, commit=release.WORKER_REPAIR_SCORING_COMMIT)
            with (
                patch.object(release, "WORKER_REPAIR_SCORING_RELEASE", candidate.name),
                self.assertRaisesRegex(ValueError, "only the companion worker repair scoring"),
            ):
                self.prepare(candidate, worker.name)
        self.assert_unpublished(receiver, worker)

    def test_worker_repair_scoring_requires_matching_installed_payloads(self):
        receiver, worker, candidate, _ = self.configure_worker_repair_scoring_predecessors(
            worker_changes={self.lock: b"different installed runtime lock"},
        )
        with self.assertRaisesRegex(ValueError, "share the verified launcher, payload and locked runtime"):
            self.prepare(candidate, worker.name)
        self.assert_unpublished(receiver, worker)

    def test_worker_repair_scoring_verifies_both_installed_packages_and_caches(self):
        receiver, worker, candidate, _ = self.configure_worker_repair_scoring_predecessors()
        for installed, module in ((receiver, self.server), (worker, self.orchestration)):
            with self.subTest(installed=installed.name):
                cache = self.cache(installed, module)
                cached = cache.read_bytes()
                cache.write_bytes(cached[:-1] + bytes([cached[-1] ^ 1]))
                with self.assertRaisesRegex(ValueError, "cache"):
                    self.prepare(candidate, worker.name)
                cache.write_bytes(cached)
                launcher = installed / "launcher.py"
                launcher.write_bytes(b"# changed launcher\n")
                with self.assertRaisesRegex(ValueError, "differ"):
                    self.prepare(candidate, worker.name)
                launcher.write_bytes(self.launcher)
        (self.runtime / ".retrace-ready").write_text("wrong\n")
        with self.assertRaisesRegex(ValueError, "locked runtime"):
            self.prepare(candidate, worker.name)
        self.assert_unpublished(receiver, worker)

    def test_worker_repair_scoring_requires_both_exact_managed_launch_agents(self):
        receiver, worker, candidate, _ = self.configure_worker_repair_scoring_predecessors()
        for agent in self.agents.iterdir():
            with self.subTest(agent=agent.name):
                linked = agent.readlink()
                data = linked.read_bytes()
                agent.unlink()
                agent.write_bytes(data)
                with self.assertRaisesRegex(ValueError, "Expected an installed managed launch agent link"):
                    self.prepare(candidate, worker.name)
                agent.unlink()
                agent.symlink_to(self.launchd / agent.name)
                with self.assertRaisesRegex(ValueError, "Unexpected launch agent link"):
                    self.prepare(candidate, worker.name)
                agent.unlink()
                agent.symlink_to(linked)
                linked.write_bytes(data + b"\n")
                with self.assertRaisesRegex(ValueError, "since the read-only inventory"):
                    self.prepare(candidate, worker.name)
                linked.write_bytes(data)
        self.assert_unpublished(receiver, worker)

    def test_worker_repair_scoring_checks_worker_arguments_and_scheduling_after_digest(self):
        receiver, worker, candidate, _ = self.configure_worker_repair_scoring_predecessors()
        link = (self.agents / "com.retrace.companion-worker.plist").readlink()
        original = plistlib.loads(link.read_bytes())
        variations = (
            ({"ProgramArguments": original["ProgramArguments"][5:]}, "Unexpected managed service configuration"),
            ({"Program": "/usr/bin/true"}, "Unexpected installed worker scheduling configuration"),
            ({"ProcessType": "Background"}, "Unexpected installed worker scheduling configuration"),
            ({"Nice": 0}, "Unexpected installed worker scheduling configuration"),
            ({"LowPriorityIO": False}, "Unexpected installed worker scheduling configuration"),
        )
        for change, message in variations:
            with self.subTest(change=change):
                data = plistlib.dumps(original | change)
                link.write_bytes(data)
                with (
                    patch.object(release, "WORKER_PRIORITY_PLIST_SHA256", release.sha(data)),
                    self.assertRaisesRegex(ValueError, message),
                ):
                    self.prepare(candidate, worker.name)
        self.assert_unpublished(receiver, worker)

    def test_unknown_predecessor_and_provisional_candidate_are_refused(self):
        candidate = self.capsule(self.output, self.new_files)
        with self.assertRaisesRegex(ValueError, "predecessor"):
            self.prepare(candidate, "3" * 64)
        working = self.capsule(self.output, self.new_files, provisional=True)
        with self.assertRaisesRegex(ValueError, "frozen"):
            self.prepare(working)
        self.assert_unpublished()

    def test_managed_predecessor_must_also_be_frozen(self):
        candidate = self.capsule(self.output, self.new_files)
        provisional = self.capsule(self.releases, self.files, installed=True, provisional=True)
        with (
            patch.object(release, "MANAGED_PREDECESSOR", provisional.name),
            self.assertRaisesRegex(ValueError, "frozen"),
        ):
            self.prepare(candidate, provisional.name)
        self.assertFalse((self.releases / candidate.name).exists())
        self.assertEqual(list(self.receipts.iterdir()), [])

    def test_unrelated_changes_and_inventory_changes_are_refused(self):
        variations = (
            self.new_files | {self.server: b"changed server"},
            self.new_files | {self.lock: b"changed lock"},
            self.new_files | {"scripts/audio_worker/extra.py": b"extra file"},
            {name: value for name, value in self.new_files.items() if name != self.server},
        )
        for files in variations:
            with self.subTest(files=files), self.assertRaisesRegex(ValueError, "worker-only"):
                self.prepare(self.capsule(self.output, files))
        self.assert_unpublished()

    def test_predecessor_manifest_and_shipped_files_are_verified(self):
        candidate = self.capsule(self.output, self.new_files)
        manifest = self.old / "manifest.json"
        raw = manifest.read_bytes()
        manifest.write_bytes(raw + b"\n")
        with self.assertRaisesRegex(ValueError, "manifest hash"):
            self.prepare(candidate)
        manifest.write_bytes(raw)
        (self.old / self.worker).write_bytes(b"# tampered original worker")
        self.cache(self.old, self.worker)
        with self.assertRaisesRegex(ValueError, "differ"):
            self.prepare(candidate)
        self.assert_unpublished()

    def test_predecessor_rejects_unlisted_entries_and_symlinked_package_directory(self):
        candidate = self.capsule(self.output, self.new_files)
        unknown = self.directory(self.old / "unlisted")
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.prepare(candidate)
        unknown.rmdir()
        packages = self.old / "scripts/audio_worker"
        outside = self.root / "outside"
        packages.rename(outside)
        packages.symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "entry"):
            self.prepare(candidate)
        self.assert_unpublished()

    def test_managed_predecessor_requires_locked_marker_and_executable_file(self):
        candidate = self.capsule(self.output, self.new_files)
        marker = self.runtime / ".retrace-ready"
        marker.write_text("wrong\n")
        with self.assertRaisesRegex(ValueError, "runtime"):
            self.prepare(candidate)
        marker.write_text(self.runtime.name + "\n")
        self.python.unlink()
        self.python.mkdir()
        with self.assertRaisesRegex(ValueError, "runtime"):
            self.prepare(candidate)
        self.assertFalse((self.releases / candidate.name).exists())

    def test_managed_predecessor_requires_the_exact_installed_links_and_plists(self):
        candidate = self.capsule(self.output, self.new_files)
        agent = self.agents / "com.retrace.companion-worker.plist"
        managed = agent.readlink()
        original = managed.read_bytes()
        agent.unlink()
        agent.write_bytes(original)
        with self.assertRaisesRegex(ValueError, "managed launch agent link"):
            self.prepare(candidate)
        agent.unlink()
        agent.symlink_to(managed)
        managed.write_bytes(original + b"\n")
        with self.assertRaisesRegex(ValueError, "since the read-only inventory"):
            self.prepare(candidate)
        self.assert_unpublished()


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
