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

def snapshot_model(source_path, destination):
    """All replays in this comparison use the exact bytes counted by this digest."""
    checksum = hashlib.sha256()
    with source_path.open("rb") as source, destination.open("xb") as snapshot:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            snapshot.write(chunk)
            checksum.update(chunk)
    return checksum.hexdigest()


def checked_receipt(receipt, mode, metal, model_digest):
    engines = {"native": "nativeStreaming", "windowed": "localWindowedWhisperForcedRefusal",
               "conversation": "productionDualSource"}
    if (not isinstance(receipt, dict) or {"previewModelSHA256", "requestedPreviewModelSHA256", "signing"} & receipt.keys()
            or receipt.get("schemaVersion") != 3 or receipt.get("engine") != engines[mode]
            or receipt.get("windowedMetalRequested") is not metal):
        raise ValueError("Replay receipt does not match the requested controls")
    decoder = receipt.get("windowedDecoder")
    if decoder is not None:
        route = "fixtureOverride" if model_digest and not metal else "audioSettings"
        if (not isinstance(decoder, dict) or mode == "native" or decoder.get("requestsMetal") is not metal or decoder.get("route") != route
                or decoder.get("state") not in {"selected", "decoded", "unavailable"}):
            raise ValueError("Decoder receipt does not match the requested controls")
    if model_digest:
        receipt["requestedPreviewModelSHA256"] = model_digest
        if decoder and decoder.get("state") == "decoded" and decoder.get("requestedFileDecoded") is True:
            receipt["previewModelSHA256"] = model_digest
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--binary", type=Path, help="Compiled RetraceLivePreviewBenchmark executable")
    mode.add_argument("--inventory-only", action="store_true", help="Inspect Apple speech assets and existing permission. No audio is submitted.")
    parser.add_argument("--identity", required=True, help="Code-signing identity available to the current account")
    parser.add_argument("--output", required=True, type=Path, help="Directory for new JSON receipts")
    parser.add_argument("--only", choices=("native", "windowed", "conversation"),
                        help="Run one replay instead of all three")
    parser.add_argument("--metal-preview", action="store_true",
                        help="Opt the isolated windowed recogniser into its native Metal trial")
    parser.add_argument("--preview-model", type=Path, help="Existing local GGML file for the fallback comparison")
    args = parser.parse_args()
    if args.inventory_only and (args.only or args.metal_preview or args.preview_model):
        parser.error("Replay options require --binary")
    if args.only == "native" and (args.preview_model or args.metal_preview):
        parser.error("Native Apple recognition does not use a Whisper model or the Metal trial")
    if args.preview_model and not args.preview_model.is_file():
        parser.error("The preview model must be an existing regular file")
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="retrace-preview-fixture-") as tmp:
        model_snapshot = Path(tmp) / "preview-model.bin"
        model_digest = snapshot_model(args.preview_model, model_snapshot) if args.preview_model else None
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
        modes = ("inventory",) if args.inventory_only else ((args.only,) if args.only else ("native", "windowed", "conversation"))
        for mode_name in modes:
            report = args.output / f"{mode_name}.json"
            if report.exists():
                raise FileExistsError(report)
            if args.inventory_only:
                result = run([binary], capture_output=True, text=True, timeout=50)
                receipt = json.loads(result.stdout)
            else:
                generated = Path(tmp) / f"{mode_name}.json"
                env = {key: value for key, value in os.environ.items() if not key.startswith("RETRACE_")}
                env.update(RETRACE_TEST_DISABLE_FILE_LOGGING="1",
                           RETRACE_LIVE_PREVIEW_FIXTURE_REPORT=str(generated),
                           RETRACE_LIVE_PREVIEW_FIXTURE_METAL="1" if args.metal_preview and mode_name != "native" else "0")
                if model_digest and mode_name != "native":
                    env["RETRACE_LIVE_PREVIEW_FIXTURE_MODEL"] = str(model_snapshot)
                command = ["/usr/bin/nice", "-n", "15", str(binary), str(ORACLE)]
                if mode_name != "native":
                    command.append("--" + mode_name)
                try:
                    run(command, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=95)
                except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                    raise SystemExit(f"{mode_name} replay failed to finish") from None
                receipt = checked_receipt(json.loads(generated.read_bytes()), mode_name,
                                          args.metal_preview and mode_name != "native",
                                          model_digest if mode_name != "native" else None)
            receipt["signing"] = {"teamIdentifier": team, "binarySHA256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                                  "bundleVerifiedDeepStrict": True}
            with report.open("x") as fh:
                json.dump(receipt, fh, indent=2, sort_keys=True)
                fh.write("\n")
            print(f"{mode_name}: {report}")


if __name__ == "__main__":
    main()
