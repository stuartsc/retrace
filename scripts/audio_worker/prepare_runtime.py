"""Install the locked Retrace runtime from a pre-supplied wheelhouse, offline."""

import argparse
import fcntl
import os
from pathlib import Path
import subprocess
import tempfile

from .readiness import locked_runtime


def interpreter_identity(python: Path) -> list[str]:
    """Read the interpreter's identity without using user site or PYTHONPATH."""
    try:
        result = subprocess.run(
            [
                str(python),
                "-IB",
                "-c",
                "import platform,sys; print(sys.implementation.name, "
                "platform.python_version(), platform.machine()+'-'+sys.platform, "
                "sys.prefix, sys.base_prefix, sep='\\n')",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return []
    return result.stdout.splitlines()


def isolated_runtime(dest: Path, expected: list[str]) -> bool:
    identity = interpreter_identity(dest / "bin/python")
    if len(identity) != 5 or identity[:3] != expected:
        return False
    if Path(identity[3]).resolve() != dest.resolve() or identity[3] == identity[4]:
        return False
    try:
        lines = (dest / "pyvenv.cfg").read_text().lower().splitlines()
    except (OSError, UnicodeError):
        return False
    return any(
        line.replace(" ", "") == "include-system-site-packages=false" for line in lines
    )


def prepare(python: Path, wheelhouse: Path) -> Path:
    dest, lock = locked_runtime()
    expected = ["cpython", lock["python"], lock["platform"]]
    if interpreter_identity(python)[:3] != expected:
        raise ValueError(
            "Python implementation, version or host differs from runtime-lock.json"
        )
    dest.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW
    with os.fdopen(
        os.open(dest.parent / (dest.name + ".lock"), flags, 0o600), "r+"
    ) as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        marker = dest / ".retrace-ready"
        installing = dest / ".retrace-installing"
        config = dest / "pyvenv.cfg"
        if any(
            path.is_symlink()
            for path in (dest, marker, installing, config, dest / "bin", dest / "lib")
        ) or (
            dest.exists()
            and not any(path.is_file() for path in (config, marker, installing))
        ):
            raise ValueError("Unexpected runtime directory")
        with tempfile.NamedTemporaryFile(mode="w", suffix=".txt") as requirements:
            for name, pin in lock["packages"].items():
                hashes = " ".join("--hash=sha256:" + sha for sha in pin["wheels"])
                requirements.write(f"{name}=={pin['version']} {hashes}\n")
            requirements.flush()
            sync = [
                "uv",
                "--offline",
                "pip",
                "sync",
                "--python",
                str(dest / "bin/python"),
                "--require-hashes",
                "--only-binary",
                ":all:",
                "--no-index",
                "--find-links",
                str(wheelhouse),
                requirements.name,
            ]
            usable = isolated_runtime(dest, expected)
            if (
                marker.is_file()
                and usable
                and subprocess.run([*sync, "--check"]).returncode == 0
            ):
                return dest / "bin/python"

            # Keep a recoverable ownership marker if an offline install is interrupted.
            # Workers only recognise the completion marker, which is published last.
            dest.mkdir(mode=0o700, exist_ok=True)
            installing.write_text(dest.name + "\n", encoding="ascii")
            marker.unlink(missing_ok=True)
            if not usable:
                subprocess.run(
                    [
                        "uv",
                        "--offline",
                        "venv",
                        "--allow-existing",
                        "--python",
                        str(python),
                        "--no-python-downloads",
                        str(dest),
                    ],
                    check=True,
                )
                if not isolated_runtime(dest, expected):
                    raise ValueError(
                        "Prepared interpreter does not belong to the locked runtime"
                    )
            subprocess.run([*sync, "--reinstall"], check=True)
            subprocess.run([*sync, "--check"], check=True)
        installing.replace(marker)
        return dest / "bin/python"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--python", type=Path, required=True, help="Existing locked CPython interpreter"
    )
    parser.add_argument("--wheelhouse", type=Path, required=True)
    args = parser.parse_args()
    try:
        print(prepare(args.python, args.wheelhouse))
    except ValueError as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
