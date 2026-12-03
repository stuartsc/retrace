import base64
import hashlib
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from audio_worker.prepare_runtime import prepare


def author_wheel(directory: Path, version: str) -> Path:
    name = "retrace_fixture"
    metadata = f"{name}-{version}.dist-info"
    files = {
        f"{name}.py": f'VERSION = "{version}"\n'.encode(),
        f"{metadata}/METADATA": (
            f"Metadata-Version: 2.1\nName: retrace-fixture\nVersion: {version}\n"
        ).encode(),
        f"{metadata}/WHEEL": b"Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    }
    records = []
    for filename, data in files.items():
        digest = (
            base64.urlsafe_b64encode(hashlib.sha256(data).digest())
            .rstrip(b"=")
            .decode()
        )
        records.append(f"{filename},sha256={digest},{len(data)}\n")
    records.append(f"{metadata}/RECORD,,\n")
    files[f"{metadata}/RECORD"] = "".join(records).encode()
    wheel = directory / f"{name}-{version}-py3-none-any.whl"
    with zipfile.ZipFile(wheel, "w") as archive:
        for filename, data in files.items():
            archive.writestr(filename, data)
    return wheel


@unittest.skipUnless(shutil.which("uv"), "offline runtime installer requires uv")
class PrepareRuntimeTests(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.wheelhouse = root / "wheels"
        self.wheelhouse.mkdir()
        wheel = author_wheel(self.wheelhouse, "1.0")
        self.dest = root / "runtimes" / ("a" * 64)
        lock = {
            "platform": platform.machine() + "-" + sys.platform,
            "python": platform.python_version(),
            "packages": {
                "retrace-fixture": {
                    "version": "1.0",
                    "wheels": [hashlib.sha256(wheel.read_bytes()).hexdigest()],
                }
            },
        }
        self.enterContext(
            patch(
                "audio_worker.prepare_runtime.locked_runtime",
                return_value=(self.dest, lock),
            )
        )
        self.enterContext(
            patch.dict(
                os.environ, {"UV_CACHE_DIR": str(root / "uv-cache"), "UV_OFFLINE": "1"}
            )
        )

    def test_repairs_missing_interpreter_and_drifted_distribution(self) -> None:
        base = Path(sys.executable)
        python = prepare(base, self.wheelhouse)
        python.unlink()
        self.assertEqual(prepare(base, self.wheelhouse), python)
        wrong = author_wheel(self.wheelhouse, "0.9")
        subprocess.run(
            [
                "uv",
                "--offline",
                "pip",
                "install",
                "--no-index",
                "--python",
                str(python),
                str(wrong),
            ],
            check=True,
        )
        self.assertEqual(prepare(base, self.wheelhouse), python)
        self.assertEqual(
            subprocess.check_output(
                [
                    str(python),
                    "-IB",
                    "-c",
                    "import retrace_fixture; print(retrace_fixture.VERSION)",
                ],
                text=True,
            ).strip(),
            "1.0",
        )
        # A verified, healthy environment is reusable without rewriting its marker.
        marker = self.dest / ".retrace-ready"
        published = marker.stat().st_mtime_ns
        self.assertEqual(prepare(base, self.wheelhouse), python)
        self.assertEqual(marker.stat().st_mtime_ns, published)

    def test_failed_repair_withdraws_readiness_and_can_be_retried(self) -> None:
        base = Path(sys.executable)
        python = prepare(base, self.wheelhouse)
        wrong = author_wheel(self.wheelhouse, "0.9")
        subprocess.run(
            [
                "uv",
                "--offline",
                "pip",
                "install",
                "--no-index",
                "--python",
                str(python),
                str(wrong),
            ],
            check=True,
        )
        empty = self.wheelhouse / "empty"
        empty.mkdir()
        with self.assertRaises(subprocess.CalledProcessError):
            prepare(base, empty)
        self.assertFalse((self.dest / ".retrace-ready").exists())
        self.assertEqual(prepare(base, self.wheelhouse), python)
        self.assertTrue((self.dest / ".retrace-ready").is_file())
        self.assertFalse((self.dest / ".retrace-installing").exists())
