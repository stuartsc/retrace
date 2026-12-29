#!/usr/bin/env python3
"""Run isolated, low-concurrency validation without interactive opt-ins."""

import argparse
import json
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


def run_clean_transcription_validation(root, mode, output):
    # An ordinary CLI invocation must leave even ignored inputs pristine.
    previous = sys.dont_write_bytecode
    try:
        sys.dont_write_bytecode = True
        from release_validation import verify_signed_bundle as evidence
    finally:
        sys.dont_write_bytecode = previous

    output = output.resolve()
    scratch = evidence.clean_transcription_scratch(root, mode)
    evidence.require(not output.is_relative_to(root) and not os.path.lexists(output),
                     "Provide a new clean receipt path outside the frozen worktree")
    evidence.require(not os.path.lexists(scratch), "The isolated SwiftPM scratch directory must be fresh")
    commit = evidence.run("/usr/bin/git", "-C", root, "rev-parse", "HEAD")
    before = evidence.clean_transcription_snapshot(root, commit, evidence.verified_transcription_source(root, commit))
    host = evidence.clean_transcription_host()
    environment = validation_environment({key: value for key, value in os.environ.items()
                                          if key in {"HOME", "TMPDIR", "USER", "LOGNAME", "DEVELOPER_DIR"}})
    environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    recorded = bytearray()
    with subprocess.Popen(evidence.clean_transcription_command(root, mode), cwd=root, env=environment,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        for line in process.stdout:
            recorded.extend(line)
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
        status = process.wait()
    if status != 0:
        return status
    after = evidence.clean_transcription_snapshot(root, commit, evidence.verified_transcription_source(root, commit))
    evidence.require(after == before, "The transcription source changed during the SwiftPM run")
    dependencies = evidence.clean_transcription_dependencies(root, scratch)
    binary = None
    if mode == "release":
        raw = scratch / "release" / "Retrace"
        evidence.require(raw.is_file() and not raw.is_symlink() and raw.resolve().is_relative_to(scratch)
                         and evidence.run("/usr/bin/lipo", "-archs", raw) == "arm64",
                         "Expected a native arm64 release executable from the isolated SwiftPM build")
        binary = evidence.digest(raw)
    receipt = evidence.clean_transcription_receipt(root, mode, after, bytes(recorded), host, dependencies, binary)
    with output.open("x") as destination:
        json.dump(receipt, destination, indent=2, sort_keys=True)
        destination.write("\n")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("debug", "release"))
    parser.add_argument("--filter", help="Swift test filter (debug only)")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--clean-receipt", type=Path,
                        help="Run isolated transcription validation and write a new receipt. Save stdout as the SwiftPM transcript.")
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
    parser.add_argument("--cold-preview", action="store_true",
                        help="Start both preview tracks without decoder priming, using the pinned model and WAVs")
    args = parser.parse_args()
    if args.cold_preview and not (args.sustained_preview_model and args.sustained_preview_fixtures):
        parser.error("--cold-preview requires --sustained-preview-model and --sustained-preview-fixtures")
    if args.clean_receipt and (args.filter or args.skip_build or args.native_draft or args.native_coverage
                               or args.spelling_comparison or args.room_tone_model or args.sustained_preview_model
                               or args.sustained_preview_fixtures):
        parser.error("--clean-receipt requires the full build or test command without test opt-ins")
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
    if args.clean_receipt:
        try:
            return run_clean_transcription_validation(root, args.mode, args.clean_receipt)
        except (OSError, RuntimeError, ValueError) as error:
            parser.error(str(error))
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
        command += ["--filter", "ColdLivePreviewTests" if args.cold_preview else "SustainedLivePreviewTests"]
        if args.cold_preview:
            environment["RETRACE_COLD_PREVIEW"] = "1"
        environment["RETRACE_SUSTAINED_PREVIEW_MODEL"] = str(args.sustained_preview_model.resolve())
        if args.sustained_preview_fixtures:
            environment["RETRACE_SUSTAINED_PREVIEW_FIXTURES"] = str(args.sustained_preview_fixtures.resolve())
    return subprocess.call(command, cwd=root, env=environment)


if __name__ == "__main__":
    sys.exit(main())
