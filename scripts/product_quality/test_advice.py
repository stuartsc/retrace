"""Fixture-only tests for the advisory checkpoint."""

import io
import json
from pathlib import Path
import subprocess
from types import SimpleNamespace
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

import advice


_HOME = Path("/fixture/account")
_EXECUTABLE = _HOME / ".local/bin/claude"
_PRO_STATUS = {
    "loggedIn": True,
    "authMethod": "claude.ai",
    "apiProvider": "firstParty",
    "subscriptionType": "pro",
    "email": "private-fixture@example.invalid",
    "apiKey": "fixture-secret",
}


class AdvicePolicyTests(unittest.TestCase):
    def test_default_and_no_trigger_never_check_auth(self):
        with patch.object(advice, "_check_auth") as check_auth:
            no_trigger = advice.evaluate_advice(advice.AdviceTrigger.NONE, check_auth=True)
            relevant = advice.evaluate_advice(advice.AdviceTrigger.REPEATED_FAILURE)
            check_auth.assert_not_called()
        self.assertEqual(no_trigger, {"decision": "not_needed", "reason": "no_advisory_trigger"})
        self.assertEqual(relevant["reason"], "auth_check_disabled")

    def test_every_trigger_has_one_fixed_question_and_test(self):
        for trigger in advice.AdviceTrigger:
            if trigger is advice.AdviceTrigger.NONE:
                continue
            with self.subTest(trigger=trigger):
                result = advice.evaluate_advice(trigger)
                self.assertEqual(
                    set(result), {"decision", "reason", "question", "falsifying_test"}
                )
                self.assertEqual(result["decision"], "blocked")
                self.assertEqual(result["question"].count("?"), 1)
                self.assertTrue(result["falsifying_test"].endswith("."))

    def test_arbitrary_trigger_is_neither_echoed_nor_checked(self):
        with patch.object(advice, "_check_auth") as check_auth:
            result = advice.evaluate_advice("sensitive text", check_auth=True)
            check_auth.assert_not_called()
        self.assertEqual(result, {"decision": "blocked", "reason": "invalid_trigger"})

    def test_cli_rejects_unrecognised_arguments_without_echoing_them(self):
        out, error = io.StringIO(), io.StringIO()
        with (
            patch("sys.argv", ["advice.py", "private-argument"]),
            patch.object(advice.subprocess, "Popen") as popen,
            redirect_stdout(out),
            redirect_stderr(error),
            self.assertRaises(SystemExit) as exit_error,
        ):
            advice.main()
        popen.assert_not_called()
        self.assertEqual(exit_error.exception.code, 2)
        self.assertEqual(json.loads(out.getvalue())["reason"], "invalid_arguments")
        self.assertEqual(error.getvalue(), "")

    def test_credential_or_gateway_environment_prevents_status_call(self):
        for variable in (
            "ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_USE_BEDROCK",
            "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "https_proxy",
        ):
            with self.subTest(variable=variable), (
                patch.dict(advice.os.environ, {variable: "synthetic-private-value"}, clear=True)
            ), patch.object(advice.subprocess, "Popen") as popen:
                result = advice.evaluate_advice(advice.AdviceTrigger.RELEASE_RISK, check_auth=True)
                popen.assert_not_called()
                self.assertEqual(result["reason"], "alternate_auth_environment")
                self.assertNotIn("synthetic-private-value", json.dumps(result))

    def test_unavailable_cli_uninitialised_auth_and_managed_policy_stop_before_start(self):
        account = SimpleNamespace(pw_dir=str(_HOME), pw_name="fixture")
        with (
            patch.dict(advice.os.environ, {}, clear=True),
            patch.object(advice.pwd, "getpwuid", return_value=account),
            patch.object(advice.os, "access", return_value=True),
            patch.object(advice.subprocess, "Popen") as popen,
        ):
            with patch.object(Path, "is_file", return_value=False):
                self.assertEqual(advice._check_auth(), "cli_unavailable")
            with patch.object(Path, "is_file", side_effect=[True, False]):
                self.assertEqual(advice._check_auth(), "auth_check_unavailable")
            with (
                patch.object(Path, "is_file", return_value=True),
                patch.object(advice, "_path_present", return_value=True),
            ):
                self.assertEqual(advice._check_auth(), "managed_configuration")
            popen.assert_not_called()

    def test_optional_status_runs_once_and_never_prints_auth_details(self):
        account = SimpleNamespace(pw_dir=str(_HOME), pw_name="fixture")
        out, error = io.StringIO(), io.StringIO()
        with (
            patch.dict(advice.os.environ, {"SESSION_SECRET": "fixture-secret"}, clear=True),
            patch.object(advice.pwd, "getpwuid", return_value=account),
            patch.object(advice.os, "access", return_value=True),
            patch.object(Path, "is_file", return_value=True),
            patch.object(advice, "_path_present", return_value=False),
            patch.object(advice.subprocess, "Popen") as popen,
            patch.object(advice.select, "select", return_value=([True], [], [])),
            patch.object(advice.os, "read", side_effect=[json.dumps(_PRO_STATUS).encode(), b""]),
            patch("sys.argv", ["advice.py", "release_risk", "--check-auth"]),
            redirect_stdout(out),
            redirect_stderr(error),
        ):
            process = popen.return_value.__enter__.return_value
            process.wait.return_value = 0
            process.poll.return_value = 0
            advice.main()

        popen.assert_called_once()
        self.assertEqual(popen.call_args.args, ([str(_EXECUTABLE), "auth", "status"],))
        launch = popen.call_args.kwargs
        self.assertEqual(launch["cwd"], "/")
        self.assertEqual(launch["stdin"], subprocess.DEVNULL)
        self.assertEqual(launch["stderr"], subprocess.DEVNULL)
        self.assertTrue(launch["start_new_session"])
        self.assertEqual(launch["env"]["CLAUDE_CODE_SAFE_MODE"], "1")
        self.assertEqual(launch["env"]["DISABLE_UPDATES"], "1")
        self.assertNotIn("SESSION_SECRET", launch["env"])
        self.assertEqual(error.getvalue(), "")
        self.assertNotIn(_PRO_STATUS["email"], out.getvalue())
        self.assertNotIn(_PRO_STATUS["apiKey"], out.getvalue())
        self.assertEqual(json.loads(out.getvalue())["reason"], "included_usage_unverified")


class AuthStatusFixtures(unittest.TestCase):
    def status_result(self, payload, *, return_code=0):
        with (
            patch.object(advice.subprocess, "Popen") as popen,
            patch.object(advice.select, "select", return_value=([True], [], [])),
            patch.object(advice.os, "read", side_effect=[payload, b""]),
        ):
            process = popen.return_value.__enter__.return_value
            process.wait.return_value = return_code
            process.poll.return_value = return_code
            result = advice._status_once(_EXECUTABLE, _HOME)
            popen.assert_called_once()
            return result

    def test_pro_status_cannot_prove_billing(self):
        payload = {**_PRO_STATUS, "extraUsageEnabled": False, "includedOnly": True}
        self.assertEqual(
            self.status_result(json.dumps(payload).encode()), "included_usage_unverified"
        )

    def test_unapproved_auth_method_provider_and_plan(self):
        cases = (
            ({"authMethod": "api_key"}, "auth_route_unverified"),
            ({"authMethod": "oauth_token"}, "auth_route_unverified"),
            ({"apiProvider": "thirdParty"}, "auth_route_unverified"),
            ({"subscriptionType": "max"}, "pro_subscription_unverified"),
            ({"subscriptionType": None}, "pro_subscription_unverified"),
        )
        for changes, expected in cases:
            with self.subTest(changes=changes):
                self.assertEqual(
                    self.status_result(json.dumps({**_PRO_STATUS, **changes}).encode()),
                    expected,
                )

    def test_bad_status_signals_are_categorical(self):
        for payload in (
            b"not JSON",
            b"[]",
            b'{"loggedIn":true,"loggedIn":false}',
            b'{"loggedIn":NaN}',
            b'{"loggedIn":1}',
            b"\xff",
        ):
            with self.subTest(payload=payload):
                self.assertEqual(self.status_result(payload), "auth_status_invalid")
        self.assertEqual(
            self.status_result(b'{"loggedIn":false}', return_code=1), "not_signed_in"
        )
        self.assertEqual(
            self.status_result(b'{"loggedIn":true}', return_code=1), "auth_status_invalid"
        )
        self.assertEqual(
            self.status_result(b"unavailable", return_code=2), "auth_check_unavailable"
        )

    def test_status_times_out_without_reading_or_retrying(self):
        with (
            patch.object(advice.subprocess, "Popen") as popen,
            patch.object(advice.select, "select", return_value=([], [], [])),
            patch.object(advice.os, "killpg") as kill,
            patch.object(advice.os, "read") as read,
        ):
            process = popen.return_value.__enter__.return_value
            process.poll.return_value = None
            self.assertEqual(advice._status_once(_EXECUTABLE, _HOME), "auth_timeout")
            kill.assert_called_once_with(process.pid, advice.signal.SIGKILL)
            popen.assert_called_once()
            read.assert_not_called()

    def test_output_is_bounded_before_json_parse(self):
        payload = b"a" * (advice._STATUS_LIMIT + 1)
        with (
            patch.object(advice.subprocess, "Popen") as popen,
            patch.object(advice.select, "select", return_value=([True], [], [])),
            patch.object(advice.os, "read", side_effect=[payload[:-1], payload[-1:]]) as read,
            patch.object(advice.os, "killpg") as kill,
        ):
            process = popen.return_value.__enter__.return_value
            process.poll.return_value = None
            self.assertEqual(advice._status_once(_EXECUTABLE, _HOME), "auth_output_too_large")
            self.assertEqual([call.args[1] for call in read.call_args_list], [len(payload), 1])
            kill.assert_called_once_with(process.pid, advice.signal.SIGKILL)
            popen.assert_called_once()


if __name__ == "__main__":
    unittest.main()
