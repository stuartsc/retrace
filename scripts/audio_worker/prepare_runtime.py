"""Install the locked Retrace runtime from a pre-supplied wheelhouse, offline."""

import argparse
import fcntl
import os
from pathlib import Path
import subprocess
import tempfile

from .readiness import locked_runtime


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--python", type=Path, required=True, help="Existing locked CPython interpreter"
    )
    parser.add_argument("--wheelhouse", type=Path, required=True)
    args = parser.parse_args()
    dest, lock = locked_runtime()
    actual = subprocess.check_output(
        [
            str(args.python),
            "-I",
            "-c",
            "import platform,sys; print(platform.python_version(),platform.machine()+'-'+sys.platform)",
        ],
        text=True,
    ).strip()
    if actual != lock["python"] + " " + lock["platform"]:
        parser.error(
            "Python version or host architecture differs from runtime-lock.json"
        )
    dest.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW
    with os.fdopen(
        os.open(dest.parent / (dest.name + ".lock"), flags, 0o600), "r+"
    ) as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        if dest.is_symlink() or (dest.exists() and not (dest / "pyvenv.cfg").is_file()):
            parser.error("Unexpected runtime directory")
        if (dest / ".retrace-ready").is_file():
            print(dest / "bin/python")
            return
        if not dest.exists():
            subprocess.run(
                [
                    "uv",
                    "--offline",
                    "venv",
                    "--python",
                    str(args.python),
                    "--no-python-downloads",
                    str(dest),
                ],
                check=True,
            )
        with tempfile.NamedTemporaryFile(mode="w", suffix=".txt") as requirements:
            for name, pin in lock["packages"].items():
                hashes = " ".join("--hash=sha256:" + sha for sha in pin["wheels"])
                requirements.write(f"{name}=={pin['version']} {hashes}\n")
            requirements.flush()
            subprocess.run(
                [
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
                    str(args.wheelhouse),
                    requirements.name,
                ],
                check=True,
            )
        (dest / ".retrace-ready").write_text(dest.name + "\n", encoding="ascii")
        print(dest / "bin/python")


if __name__ == "__main__":
    main()
