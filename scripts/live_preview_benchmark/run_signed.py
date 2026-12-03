"""Run the authored preview fixture in an isolated, signed background bundle."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
LIBS = ROOT / "Vendors/whisper/lib"
ORACLE = ROOT / "docs/fixtures/live-preview-onset/oracle.json"


def run(args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--binary", type=Path, help="Compiled RetraceLivePreviewBenchmark executable")
    mode.add_argument("--inventory-only", action="store_true", help="Inspect Apple speech assets and existing permission. No audio is submitted.")
    parser.add_argument("--identity", required=True, help="Code-signing identity available to the current account")
    parser.add_argument("--output", required=True, type=Path, help="Directory for new JSON receipts")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="retrace-preview-fixture-") as tmp:
        app = Path(tmp) / "LivePreviewBenchmark.app"
        contents = app / "Contents"
        binary = contents / "MacOS/LivePreviewBenchmark"
        binary.parent.mkdir(parents=True)
        if args.inventory_only:
            source = Path(__file__).with_name("asset_inventory.swift")
            run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-target",
                 f"{os.uname().machine}-apple-macosx26.0", source, "-o", binary])
        else:
            shutil.copy2(args.binary, binary)
            # The ordinary package executable uses ../lib. Package code in a conventional
            # macOS Frameworks directory, then update only this disposable executable.
            dylibs = contents / "Frameworks"
            shutil.copytree(LIBS, dylibs, symlinks=True)
            commands = run(["/usr/bin/otool", "-l", binary], capture_output=True, text=True).stdout
            old_path = "@executable_path/../lib"
            new_path = "@executable_path/../Frameworks"
            if f"path {old_path} " in commands and f"path {new_path} " not in commands:
                run(["/usr/bin/install_name_tool", "-rpath", old_path, new_path, binary])
            elif f"path {new_path} " not in commands:
                run(["/usr/bin/install_name_tool", "-add_rpath", new_path, binary])
            # No source-tree fallback for the signed run.
            if f"path {LIBS} " in commands:
                run(["/usr/bin/install_name_tool", "-delete_rpath", LIBS, binary])
        info = {"CFBundleIdentifier": "io.retrace.validation.live-preview", "CFBundleExecutable": binary.name,
                "CFBundleName": "Retrace preview fixture", "CFBundleVersion": "1", "CFBundlePackageType": "APPL",
                "LSBackgroundOnly": True}
        with (contents / "Info.plist").open("wb") as fh:
            plistlib.dump(info, fh)
        sign = ["/usr/bin/codesign", "--force", "--timestamp=none", "--options", "runtime", "--sign", args.identity]
        if not args.inventory_only:
            for path in sorted(dylibs.glob("*.dylib")):
                if not path.is_symlink():
                    run([*sign, path], capture_output=True)
        run([*sign, app], capture_output=True)
        run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app])
        signing = run(["/usr/bin/codesign", "-dv", "--verbose=4", app], capture_output=True, text=True).stderr
        team = next((line.partition("=")[2] for line in signing.splitlines() if line.startswith("TeamIdentifier=")), None)
        for mode_name in (("inventory",) if args.inventory_only else ("native", "windowed")):
            report = args.output / f"{mode_name}.json"
            if report.exists():
                raise FileExistsError(report)
            if args.inventory_only:
                result = run([binary], capture_output=True, text=True, timeout=50)
                receipt = json.loads(result.stdout)
            else:
                generated = Path(tmp) / f"{mode_name}.json"
                env = {**os.environ, "RETRACE_TEST_DISABLE_FILE_LOGGING": "1",
                       "RETRACE_LIVE_PREVIEW_FIXTURE_REPORT": str(generated)}
                command = ["/usr/bin/nice", "-n", "15", str(binary), str(ORACLE)]
                if mode_name == "windowed":
                    command.append("--windowed")
                run(command, env=env, stdout=subprocess.DEVNULL, timeout=95)
                receipt = json.loads(generated.read_text())
            receipt["signing"] = {"teamIdentifier": team, "binarySHA256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                                  "bundleVerifiedDeepStrict": True}
            with report.open("x") as fh:
                json.dump(receipt, fh, indent=2, sort_keys=True)
                fh.write("\n")
            print(f"{mode_name}: {report}")


if __name__ == "__main__":
    main()
