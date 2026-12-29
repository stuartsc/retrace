#!/usr/bin/env python3
"""Run isolated, low-concurrency validation without interactive opt-ins."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys


def validation_environment(source):
    # Native/visible/focus/input tests and benchmark exports require their own
    # scheduled session. Never inherit those switches from an agent shell.
    result = {
        key: value
        for key, value in source.items()
        if not key.startswith(("RETRACE_", "RUN_INTERACTIVE_"))
        and key not in {"AX_VERBOSE", "TEST_SCREENSHOT_PATH"}
    }
    result["RETRACE_TEST_DISABLE_FILE_LOGGING"] = "1"
    result["RETRACE_TEST_NONINTERACTIVE"] = "1"
    result.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("debug", "release"))
    parser.add_argument("--filter", help="Swift test filter (debug only)")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument(
        "--native-draft",
        action="store_true",
        help="Silent authored PCM replay using installed speech assets",
    )
    parser.add_argument(
        "--native-coverage",
        action="store_true",
        help="Also verify finalised coverage while authored input remains open",
    )
    parser.add_argument("--spelling-comparison", action="store_true",
                        help="Compare authored Australian speech using installed on-device assets")
    parser.add_argument("--room-tone-model", type=Path,
                        help="Compare AAC, Opus and HE-AAC on authored audio with this local Whisper model")
    parser.add_argument("--sustained-preview-model", type=Path,
                        help="Replay sustained authored speech on both Live tracks with the pinned local tiny model")
    parser.add_argument("--sustained-preview-fixtures", type=Path,
                        help="Use the pinned authored microphone.wav and system.wav when local synthesis is unavailable")
    args = parser.parse_args()
    if args.sustained_preview_fixtures and not args.sustained_preview_model:
        parser.error("--sustained-preview-fixtures requires --sustained-preview-model")
    if sum((args.native_draft or args.native_coverage, args.spelling_comparison,
            args.room_tone_model is not None, args.sustained_preview_model is not None)) > 1:
        parser.error("Run each native benchmark separately")
    if args.filter and (args.spelling_comparison or args.room_tone_model or args.sustained_preview_model):
        parser.error("Each native benchmark selects its own filter")
    if args.mode == "release" and (
        args.filter or args.skip_build or args.native_draft or args.native_coverage or args.spelling_comparison or args.room_tone_model
        or args.sustained_preview_model
    ):
        parser.error("release builds do not accept test-only arguments")
    root = Path(__file__).resolve().parent.parent
    if shutil.disk_usage(root).free < 20 * 1024**3:
        parser.error("Less than 20 GiB free; preserve recording headroom")
    command = ["/usr/bin/nice", "-n", "15", "/usr/bin/swift"]
    command += ["test"] if args.mode == "debug" else ["build", "-c", "release"]
    command += [
        "--jobs",
        "2",
        "--scratch-path",
        str(root / ".build-validation" / args.mode),
    ]
    if args.filter:
        command += ["--filter", args.filter]
    if args.skip_build:
        command += ["--skip-build"]
    environment = validation_environment(os.environ)
    if args.native_draft or args.native_coverage:
        if args.filter:
            parser.error("--native-draft selects its own isolated test filter")
        command += ["--filter", "LiveTranscriptionNativeTests"]
        environment["RETRACE_LIVE_DRAFT_NATIVE_TEST"] = "1"
        if args.native_coverage:
            environment["RETRACE_NATIVE_FIRST_PASS_COVERAGE_TEST"] = "1"
    if args.spelling_comparison:
        command += ["--filter", "LiveTranscriptionNativeTests.testAuthoredVocabulary"]
        environment["RETRACE_SPELLING_COMPARISON"] = "1"
    if args.room_tone_model:
        if not args.room_tone_model.is_file():
            parser.error("The local Whisper model must already exist")
        command += ["--filter", "RoomToneCodecBenchmarkTests"]
        environment["RETRACE_CODEC_EVALUATION"] = "1"
        environment["RETRACE_CODEC_TEST_MODEL"] = str(args.room_tone_model.resolve())
    if args.sustained_preview_model:
        if not args.sustained_preview_model.is_file():
            parser.error("The pinned tiny model must already exist")
        command += ["--filter", "SustainedLivePreviewTests"]
        environment["RETRACE_SUSTAINED_PREVIEW_MODEL"] = str(args.sustained_preview_model.resolve())
        if args.sustained_preview_fixtures:
            environment["RETRACE_SUSTAINED_PREVIEW_FIXTURES"] = str(args.sustained_preview_fixtures.resolve())
    return subprocess.call(command, cwd=root, env=environment)


if __name__ == "__main__":
    sys.exit(main())
