"""Run the authored preview fixture in an isolated, signed background bundle."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
LIBS = ROOT / "Vendors/whisper/lib"
ORACLE = ROOT / "docs/fixtures/live-preview-onset/oracle.json"
INCLUDED_TINY_SHA256 = "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b"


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

def finite(value):
    return type(value) in (float, int) and math.isfinite(value)


def check_excerpt_track(track, frames, stopped):
    fields = {"search", "outcome", "decodedAudioMatch", "nonemptyWindowsReturnedAfterLookup", "firstLateWindowMilliseconds"}
    fields |= {"initialSnapshotHadWords", "acceptedLateReservation", "stopRequestedAfterLookupMilliseconds",
               "savedBeforeStopObserved", "matchingNativeReturnToExactSearchMilliseconds"}
    if not isinstance(track, dict) or track.keys() - fields:
        raise ValueError("Invalid excerpt result")
    search, audio = track.get("search"), track.get("decodedAudioMatch")
    allowed = {"source", "rawRecordingID", "recordedFrames", "encodedSHA256", "actualSearchTerm", "matchedReferenceTerm",
               "savedText", "passStage", "provisional", "lastCaptureOfferToPostCommitLookupMilliseconds",
               "rawInsertToPostCommitLookupMilliseconds", "commitToExactSearchMilliseconds",
               "commitToExactSearchLowerMilliseconds", "commitToExactSearchUpperMilliseconds"}
    if (not isinstance(search, dict) or search.keys() - allowed or search.get("recordedFrames") != frames
            or type(search.get("rawRecordingID")) is not int or search["rawRecordingID"] <= 0
            or not re.fullmatch(r"[0-9a-f]{64}", str(search.get("encodedSHA256", "")))):
        raise ValueError("Invalid recording excerpt identity")
    lookup = search.get("lastCaptureOfferToPostCommitLookupMilliseconds")
    post_insert = search.get("rawInsertToPostCommitLookupMilliseconds")
    if not (finite(lookup) and finite(post_insert) and 0 <= post_insert <= lookup):
        raise ValueError("Invalid capture-to-lookup timing")
    if not isinstance(audio, dict) or audio.keys() != {"sourceCosine", "otherTrackCosine"}:
        raise ValueError("Recording excerpt requires decoded audio confirmation")
    actual, peer = audio["sourceCosine"], audio["otherTrackCosine"]
    if not (finite(actual) and finite(peer) and 0.85 <= actual <= 1 + 1e-10 and -1 - 1e-10 <= peer <= 1 + 1e-10
            and actual - peer >= 0.20):
        raise ValueError("Decoded recording does not match its authored track")
    count, first = track.get("nonemptyWindowsReturnedAfterLookup"), track.get("firstLateWindowMilliseconds")
    if (type(count) is not int or not 0 <= count <= 16
            or (count == 0 and first is not None) or (count > 0 and not (finite(first) and first > 0))):
        raise ValueError("Late-window evidence is inconsistent")
    text, term, reference = search.get("savedText"), search.get("actualSearchTerm"), search.get("matchedReferenceTerm")
    lower, upper = search.get("commitToExactSearchLowerMilliseconds"), search.get("commitToExactSearchUpperMilliseconds")
    initial, reserved = track.get("initialSnapshotHadWords"), track.get("acceptedLateReservation")
    stop_time, already_saved = track.get("stopRequestedAfterLookupMilliseconds"), track.get("savedBeforeStopObserved")
    returned_to_search = track.get("matchingNativeReturnToExactSearchMilliseconds")
    commit_to_search = search.get("commitToExactSearchMilliseconds")
    if type(initial) is not bool or type(reserved) is not bool or (initial and reserved):
        raise ValueError("Inconsistent recording and reservation decisions")
    if stopped:
        if not finite(stop_time) or stop_time < 0 or type(already_saved) is not bool:
            raise ValueError("Capture stop requires both measurement and pre-stop state")
    elif stop_time is not None or already_saved is not None:
        raise ValueError("Live capture unexpectedly reports a stop")
    positives = {"correctSourceSearchAndRecording", "confirmedLateWordsBecameSearchable",
                 "reservedWordsSearchableWithoutUniqueNativeReturn", "publicationOrderAtStopUnresolved"}
    outcome = track.get("outcome")
    if outcome not in positives | {"savedTextMissingFromIndex", "lateWordsStayedLiveOnly", "noEligibleOrObservedLateWindow",
                                 "stoppedWithReservedWindowAndEmptySearch"}:
        raise ValueError("Unknown excerpt outcome")
    if outcome in positives or outcome == "savedTextMissingFromIndex":
        if (not isinstance(text, str) or not text.strip() or len(text.encode()) > 16_384 or "\x00" in text
                or search.get("passStage") != "preview" or search.get("provisional") is not True or not (initial or reserved)):
            raise ValueError("Saved excerpts must be provisional recording text")
    elif (text is not None or search.get("passStage") is not None or search.get("provisional") is not False
          or initial or already_saved is True):
        raise ValueError("Unsaved excerpt claims unsupported evidence")
    if term is not None:
        if stopped and not already_saved:
            expected = "publicationOrderAtStopUnresolved"
        elif initial:
            expected = "correctSourceSearchAndRecording"
        elif returned_to_search is not None:
            expected = "confirmedLateWordsBecameSearchable"
        else:
            expected = "reservedWordsSearchableWithoutUniqueNativeReturn"
    elif text is not None:
        expected = "savedTextMissingFromIndex"
    elif stopped and reserved:
        expected = "stoppedWithReservedWindowAndEmptySearch"
    elif count:
        expected = "lateWordsStayedLiveOnly"
    else:
        expected = "noEligibleOrObservedLateWindow"
    if outcome != expected:
        raise ValueError("Outcome conflicts with the recording, stop or search observation")
    if returned_to_search is not None:
        if (not reserved or not count or term is None or not finite(lower)
                or not finite(returned_to_search) or not 0 <= returned_to_search <= lower):
            raise ValueError("A measured decoder return needs a reserved window and a matching search hit")
        # Both differences end at the same exact selection. Allow one nanosecond
        # when comparing the Swift clock values represented in milliseconds.
        matched_after_lookup = lower - returned_to_search
        if matched_after_lookup + 0.000001 < first or (count == 1 and abs(matched_after_lookup - first) > 0.000001):
            raise ValueError("The matching return does not agree with the observed late windows")
    if outcome in positives:
        reference_terms = ({"approve", "purple", "banana", "courier"} if search.get("source") == "microphone"
                           else {"disapprove", "invoice", "seven", "7", "dollars", "keira"})
        if (not isinstance(term, str) or not term or term not in re.findall(r"[^\W_]+", text.lower())
                or reference != (term if term in reference_terms else None)
                or not (finite(lower) and finite(upper) and 0 <= lower <= upper
                        and math.isclose(upper - lower, lookup, rel_tol=1e-8, abs_tol=1e-5)
                        and finite(commit_to_search)
                        and math.isclose(commit_to_search - lower, post_insert, rel_tol=1e-8, abs_tol=1e-5))):
            raise ValueError("Successful search requires a recognised term and valid timing bounds")
    elif any(value is not None for value in (term, reference, lower, upper, commit_to_search)):
        raise ValueError("Missing search results cannot have successful search timings")
    return search


def check_saved_permit_contention(held):
    fields = {"permitKind", "realPermitAcquired", "cancellationObserved", "syntheticUnwindSeconds",
              "cancelAfterPacingStartSeconds", "releaseAfterPacingStartSeconds"}
    if (not isinstance(held, dict) or held.keys() != fields or held["permitKind"] != "freshTranscription"
            or held["realPermitAcquired"] is not True or held["cancellationObserved"] is not True):
        raise ValueError("A cancelled automatic saved-transcription permit is required")
    unwind, cancelled, returned = (held[key] for key in ("syntheticUnwindSeconds", "cancelAfterPacingStartSeconds",
                                                         "releaseAfterPacingStartSeconds"))
    if not (all(map(finite, (unwind, cancelled, returned)))
            and 0.4 <= unwind <= 0.65 and 0 <= cancelled < returned and returned - cancelled + 1e-9 >= unwind):
        raise ValueError("Invalid held-permit timing")


def checked_receipt(receipt, mode, metal, model_digest, excerpt_mode=None, *, bundled_defaults=False, held_saved_permit=False):
    engines = {"native": "nativeStreaming", "windowed": "localWindowedWhisperForcedRefusal",
               "conversation": "productionDualSource"}
    expected_engine = "dualSourceWindowedExcerptReplay" if excerpt_mode else engines[mode]
    if (not isinstance(receipt, dict) or {"previewModelSHA256", "requestedPreviewModelSHA256", "bundledPreviewModelSHA256", "signing"} & receipt.keys()
            or receipt.get("schemaVersion") != 3 or receipt.get("engine") != expected_engine
            or receipt.get("windowedMetalRequested") is not metal):
        raise ValueError("Replay receipt does not match the requested controls")
    workload = receipt.get("workload") or {}
    if not isinstance(workload, dict):
        raise ValueError("Invalid recording workload")
    excerpts = workload.get("savedExcerpts")
    if excerpt_mode:
        frames = {"full-recording": 240_000, "stop-at-first-window": 19_200, "revoke-at-first-window": 19_200}[excerpt_mode]
        oracle = json.loads(ORACLE.read_bytes())
        if (mode != "conversation" or not isinstance(excerpts, dict) or excerpts.get("mode") != excerpt_mode
                or excerpts.keys() != {"mode", "searchPath", "tracks"}
                or excerpts["searchPath"] != "Timeline native full-text search and exact selection"
                or receipt.get("visibleDraws") != 0 or receipt.get("fixtureSHA256") != oracle["fileSHA256"]
                or receipt.get("sampleRate") != 16_000 or workload.get("initialPending") != 500
                or workload.get("finalPending") != 502 or workload.get("qualityModelLoad") != "modelLoadFailed"
                or workload.get("recordedFrames") != {"microphone": frames, "system": frames}):
            raise ValueError("Recording excerpt controls do not match the workload")
        tracks = excerpts.get("tracks")
        if not isinstance(tracks, list) or len(tracks) != 2:
            raise ValueError("Both recording excerpt results are required")
        searches = [check_excerpt_track(track, frames, excerpt_mode == "revoke-at-first-window") for track in tracks]
        if ({result.get("source") for result in searches} != {"microphone", "system"}
                or len({result["rawRecordingID"] for result in searches}) != 2
                or len({result["encodedSHA256"] for result in searches}) != 2):
            raise ValueError("Recording excerpt results must identify the two saved sources")
    elif excerpts is not None:
        raise ValueError("Unrequested recording excerpt workload")
    if held_saved_permit:
        if mode != "conversation" or excerpt_mode != "full-recording" or not bundled_defaults:
            raise ValueError("Held-permit comparison requires the bundled full-recording replay")
        check_saved_permit_contention(receipt.get("heldSavedPermit"))
    elif "heldSavedPermit" in receipt:
        raise ValueError("Unrequested held-permit workload")
    decoder = receipt.get("windowedDecoder")
    if bundled_defaults and (model_digest != INCLUDED_TINY_SHA256 or not metal or not isinstance(decoder, dict)
                             or decoder.get("state") != "decoded" or decoder.get("requestedFileDecoded") is not True):
        raise ValueError("The default path did not decode with the sealed preview model")
    if decoder is not None:
        route = "fixtureOverride" if model_digest and not metal else "audioSettings"
        if bundled_defaults:
            route = "bundledDefaults"
        if (not isinstance(decoder, dict) or mode == "native" or decoder.get("requestsMetal") is not metal or decoder.get("route") != route
                or decoder.get("state") not in {"selected", "decoded", "unavailable"}):
            raise ValueError("Decoder receipt does not match the requested controls")
    if model_digest:
        receipt["bundledPreviewModelSHA256" if bundled_defaults else "requestedPreviewModelSHA256"] = model_digest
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
    parser.add_argument("--bundled-default", type=Path, metavar="MODEL", help="Bundle the shipped tiny model and exercise untouched decoder preferences")
    parser.add_argument("--recording-excerpts", choices=("full-recording", "stop-at-first-window", "revoke-at-first-window"),
                        help="Measure provisional search after a full recording, an authorised tail flush, or explicit capture stop")
    parser.add_argument("--held-saved-permit", action="store_true",
                        help="Hold automatic saved transcription during the bundled full-recording replay")
    args = parser.parse_args()
    if args.inventory_only and (args.only or args.metal_preview or args.preview_model):
        parser.error("Replay options require --binary")
    if args.recording_excerpts and (args.inventory_only or args.only != "conversation"):
        parser.error("Recording excerpt workloads require --binary and --only conversation")
    if args.only == "native" and (args.preview_model or args.metal_preview):
        parser.error("Native Apple recognition does not use a Whisper model or the Metal trial")
    if args.preview_model and not args.preview_model.is_file():
        parser.error("The preview model must be an existing regular file")
    if args.bundled_default and (not args.recording_excerpts or args.metal_preview or args.preview_model or not args.bundled_default.is_file()):
        parser.error("The default comparison requires an existing shipped model and a recording excerpt workload without decoder overrides")
    if args.held_saved_permit and (args.only != "conversation" or args.recording_excerpts != "full-recording" or not args.bundled_default):
        parser.error("--held-saved-permit requires --only conversation, --recording-excerpts full-recording and --bundled-default")
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="retrace-preview-fixture-") as tmp:
        model_snapshot = Path(tmp) / "preview-model.bin"
        model_digest = snapshot_model(args.preview_model, model_snapshot) if args.preview_model else None
        app = Path(tmp) / "LivePreviewBenchmark.app"
        contents = app / "Contents"
        binary = contents / "MacOS/LivePreviewBenchmark"
        binary.parent.mkdir(parents=True)
        if args.bundled_default:
            included = contents / "Resources/LivePreview/ggml-tiny.bin"
            included.parent.mkdir(parents=True)
            model_digest = snapshot_model(args.bundled_default, included)
            if model_digest != INCLUDED_TINY_SHA256:
                raise ValueError("The bundled default must match the model shipped with Retrace")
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
                if args.bundled_default:
                    env["RETRACE_LIVE_PREVIEW_BUNDLED_DEFAULTS"] = "1"
                elif model_digest and mode_name != "native":
                    env["RETRACE_LIVE_PREVIEW_FIXTURE_MODEL"] = str(model_snapshot)
                if args.recording_excerpts:
                    env["RETRACE_LIVE_PREVIEW_FIXTURE_EXCERPTS"] = args.recording_excerpts
                if args.held_saved_permit:
                    env["RETRACE_LIVE_PREVIEW_FIXTURE_HOLD_SAVED_PERMIT"] = "1"
                command = ["/usr/bin/nice", "-n", "15", str(binary), str(ORACLE)]
                if mode_name != "native":
                    command.append("--" + mode_name)
                try:
                    run(command, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=95)
                except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                    raise SystemExit(f"{mode_name} replay failed to finish") from None
                receipt = checked_receipt(json.loads(generated.read_bytes()), mode_name,
                                          bool(args.bundled_default or args.metal_preview) and mode_name != "native",
                                          model_digest if mode_name != "native" else None, args.recording_excerpts,
                                          bundled_defaults=bool(args.bundled_default), held_saved_permit=args.held_saved_permit)
            receipt["signing"] = {"teamIdentifier": team, "binarySHA256": hashlib.sha256(binary.read_bytes()).hexdigest(),
                                  "bundleVerifiedDeepStrict": True}
            with report.open("x") as fh:
                json.dump(receipt, fh, indent=2, sort_keys=True)
                fh.write("\n")
            print(f"{mode_name}: {report}")


if __name__ == "__main__":
    main()
