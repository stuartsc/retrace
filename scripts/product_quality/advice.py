"""Classify one advisory checkpoint. This module cannot run an advisory model."""

import argparse
import json
import os
from pathlib import Path
import pwd
import select
import signal
import subprocess
import time
from enum import Enum


class AdviceTrigger(str, Enum):
    NONE = "none"
    REPEATED_FAILURE = "repeated_failure"
    CONFLICTING_OBSERVATIONS = "conflicting_observations"
    RELEASE_RISK = "release_risk"
    ARCHITECTURE_RISK = "architecture_risk"
    PRIVACY_RISK = "privacy_risk"


# Fixed, synthetic descriptions keep live evidence and free-form input out of output.
_FALLBACK = {
    AdviceTrigger.REPEATED_FAILURE: (
        "What shared precondition could make the same check fail twice on synthetic input?",
        "Hold the input and build fixed, vary the suspected precondition, and reject the hypothesis if the failure persists.",
    ),
    AdviceTrigger.CONFLICTING_OBSERVATIONS: (
        "Could two apparently conflicting checks be measuring different stages of the same synthetic operation?",
        "Measure both stages in one controlled run and reject that explanation if both checks still disagree about the same stage.",
    ),
    AdviceTrigger.RELEASE_RISK: (
        "Could a candidate pass its local check while an installed build takes a different execution path?",
        "Exercise the installed candidate with the same synthetic fixture and reject the expected release behaviour if the observed result differs.",
    ),
    AdviceTrigger.ARCHITECTURE_RISK: (
        "Could a cancelled operation publish after its owner has changed?",
        "Hold a synthetic operation just before publication, cancel or replace its owner, and reject the ownership design if the stale result becomes visible.",
    ),
    AdviceTrigger.PRIVACY_RISK: (
        "Could a synthetic record become visible after its access permission is revoked?",
        "Revoke access during a held synthetic read, resume it, and reject the privacy guarantee if any record contents are exposed.",
    ),
}

_STATUS_TIMEOUT = 5
_STATUS_LIMIT = 8192
_MANAGED_DIR = Path("/Library/Application Support/ClaudeCode")
_MANAGED_PREFS = Path("/Library/Managed Preferences")
_POLICY_NAME = "com.anthropic.claudecode.plist"


def _strict_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError
        result[key] = value
    return result


def _reject_constant(_):
    raise ValueError


def _read_object(raw):
    value = json.loads(
        raw.decode("utf-8"),
        object_pairs_hook=_strict_object,
        parse_constant=_reject_constant,
    )
    if not isinstance(value, dict):
        raise ValueError
    return value


def _path_present(path):
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    return True


def _alternate_environment():
    # Test key names only. The child never inherits the caller's environment.
    prefixes = (
        "ANTHROPIC_", "CLAUDE_CODE_USE_", "CLAUDE_CODE_OAUTH_",
        "CLAUDE_CODE_GATEWAY_", "CLAUDE_CODE_API_", "CLAUDE_CODE_PROVIDER_",
    )
    keys = {
        "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_ACCESS_TOKEN", "HTTP_PROXY",
        "HTTPS_PROXY", "ALL_PROXY", "NODE_EXTRA_CA_CERTS",
    }
    return any(key.upper().startswith(prefixes) or key.upper() in keys for key in os.environ)


def _status_once(executable, home):
    # Use the auth subcommand's JSON default. Safe mode leaves native auth available.
    environment = {
        "HOME": str(home),
        "PATH": "/usr/bin:/bin",
        "LANG": "C",
        "CLAUDE_CODE_SAFE_MODE": "1",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL": "1",
        "DISABLE_UPDATES": "1",
        "ENABLE_CLAUDEAI_MCP_SERVERS": "false",
    }
    deadline = time.monotonic() + _STATUS_TIMEOUT
    raw = bytearray()
    with subprocess.Popen(
        [str(executable), "auth", "status"],
        cwd="/",
        env=environment,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    ) as status:
        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([status.stdout], [], [], remaining)[0]:
                    return "auth_timeout"
                chunk = os.read(status.stdout.fileno(), _STATUS_LIMIT + 1 - len(raw))
                if not chunk:
                    break
                raw.extend(chunk)
                if len(raw) > _STATUS_LIMIT:
                    return "auth_output_too_large"
            return_code = status.wait(timeout=max(0, deadline - time.monotonic()))
        finally:
            if status.poll() is None:
                try:
                    os.killpg(status.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

    if return_code not in (0, 1):
        return "auth_check_unavailable"
    try:
        identity = _read_object(raw)
    except (ValueError, RecursionError):
        return "auth_status_invalid"
    if return_code == 1 and identity.get("loggedIn") is False:
        return "not_signed_in"
    if return_code != 0 or identity.get("loggedIn") is not True:
        return "auth_status_invalid"
    if identity.get("authMethod") != "claude.ai" or identity.get("apiProvider") != "firstParty":
        return "auth_route_unverified"
    if identity.get("subscriptionType") != "pro":
        return "pro_subscription_unverified"

    # Auth status does not attest to usage credits or the billing route for a request.
    # An undocumented field or manual assertion is not an included-usage receipt.
    return "included_usage_unverified"


def _check_auth():
    if _alternate_environment():
        return "alternate_auth_environment"
    try:
        account = pwd.getpwuid(os.getuid())
        home = Path(account.pw_dir)
        executable = home / ".local/bin/claude"
        if not home.is_absolute() or not executable.is_file() or not os.access(executable, os.X_OK):
            return "cli_unavailable"
        if not (home / ".claude.json").is_file():
            # The auth subcommand creates this file if it is missing.
            return "auth_check_unavailable"

        # Safe mode leaves some managed policy active, so skip known managed sources.
        if any(_path_present(path) for path in (
            _MANAGED_DIR / "managed-settings.json",
            _MANAGED_DIR / "managed-settings.d",
            _MANAGED_DIR / "managed-mcp.json",
            _MANAGED_PREFS / _POLICY_NAME,
            _MANAGED_PREFS / account.pw_name / _POLICY_NAME,
            home / ".claude/remote-settings.json",
        )):
            return "managed_configuration"
        return _status_once(executable, home)
    except subprocess.TimeoutExpired:
        return "auth_timeout"
    except (OSError, KeyError, subprocess.SubprocessError):
        return "auth_check_unavailable"


def evaluate_advice(trigger: AdviceTrigger, *, check_auth: bool = False) -> dict[str, str]:
    """Return fixed output, optionally performing one read-only identity check."""
    if not isinstance(trigger, AdviceTrigger):
        return {"decision": "blocked", "reason": "invalid_trigger"}
    if trigger is AdviceTrigger.NONE:
        return {"decision": "not_needed", "reason": "no_advisory_trigger"}
    question, falsifying_test = _FALLBACK[trigger]
    return {
        "decision": "blocked",
        "reason": _check_auth() if check_auth is True else "auth_check_disabled",
        "question": question,
        "falsifying_test": falsifying_test,
    }


class _ArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        print(json.dumps({"decision": "blocked", "reason": "invalid_arguments"}))
        self.exit(2)


def main():
    parser = _ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("trigger", choices=[trigger.value for trigger in AdviceTrigger])
    parser.add_argument(
        "--check-auth", action="store_true", help="perform one local CLI status check"
    )
    options = parser.parse_args()
    print(json.dumps(evaluate_advice(AdviceTrigger(options.trigger), check_auth=options.check_auth)))


if __name__ == "__main__":
    main()
