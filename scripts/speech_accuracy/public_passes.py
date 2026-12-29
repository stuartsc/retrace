"""Prepare the pinned public XCTest replay and score its private output offline."""

from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
import math
import os
from pathlib import Path
import re
from statistics import median
import struct
import subprocess
from tempfile import TemporaryDirectory

from speech_accuracy import public_audio_eval as public
from speech_accuracy.score import lexical_distance, tokens

HERE = Path(__file__).resolve().parent

# Canonical JSON pins the ordered cohort, speaker, reference, filename and f32 hash.
INVENTORY_SHA256 = "50cdc35aea3bcf141153bcc31c8522a6a0db42166b099082d1803e62ab3a3396"
SOURCE_SHA256 = "f08870945d45b91a171f86baeb7edc5c04522a9c04c0025115fba74e92956670"
PCM_SHA256 = "e0dd61f0d59fc52f3a83ec466dae7a66123c88820a5d210acecf317096331b06"
PREVIEW_MODEL_SHA256 = "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b"
QUALITY_MODEL_SHA256 = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"
SAMPLE_COUNTS = (
    40987, 61471, 112000, 82548, 104971, 100480, 75957, 53234, 120167, 67851, 45121,
    42775, 67754, 133440, 98928, 133544, 100006, 83839, 56785, 122305, 49850, 43040,
    49882, 40987, 40987, 53234, 53234, 42775, 42775, 56785, 56785,
)
PASSES = ("baseline", "draft", "quality", "selected")
TIMED_PASSES = PASSES[:3]
COHORTS = ("vctk_sentences", "attenuated_45dbfs", "attenuated_55dbfs")
CASE = "-[ProcessingTests.PublicTranscriptReplayTests testShortAndFullReadingsOnPinnedPublicAudio]"
CASE_MARKER = re.escape(f"Test Case '{CASE}'")
PREFIX = "PUBLIC_REPLAY "
RECEIPT_PREFIX = "PUBLIC_REPLAY_RECEIPT "
SUITES = ("Selected tests", "RetracePackageTests.xctest", "PublicTranscriptReplayTests")
XCTEST_MARKER = re.compile(r"(?:Test (?:Suite|Case) |\s*Executed )")
ELAPSED = r"[0-9]+(?:\.[0-9]+)?"
DATE = r"[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}\."
SUMMARY = rf"\s*Executed 1 test, with 0 failures \(0 unexpected\) in {ELAPSED} \({ELAPSED}\) seconds"
XCTEST_EVENTS = (
    *(rf"Test Suite '{re.escape(suite)}' started at {DATE}" for suite in SUITES),
    rf"{CASE_MARKER} started\.",
    rf"{CASE_MARKER} passed \({ELAPSED} seconds\)\.",
    *(event for suite in reversed(SUITES)
      for event in (rf"Test Suite '{re.escape(suite)}' passed at {DATE}", SUMMARY)),
)
CASE_STARTED = len(SUITES) + 1
DECISION = re.compile(r"stage=quality reason=[A-Za-z]+ before=[0-9]+ after=[0-9]+ matched=[0-9]+ "
                      r"coveragePct=(?:[0-9]+|na) modelConfidencePct=(?:[0-9]+|na) gate=(eligible|keep)")
ROW_KEYS = {*PASSES, *(name + "_ms" for name in TIMED_PASSES),
            "corpus", "index", "samples", "decision", "changes_words"}


def canonical_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def digest_file(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def validate_inventory(rows):
    public.fail_unless(
        isinstance(rows, list) and len(rows) == len(SAMPLE_COUNTS)
        and all(isinstance(row, list) and len(row) == 5 and all(isinstance(field, str) for field in row)
                for row in rows)
        and digest(canonical_json(rows)) == INVENTORY_SHA256,
        "Replay inventory differs from the pinned references or order",
    )
    return rows


def pcm_clip(raw, count):
    public.fail_unless(len(raw) == count * 4, "Unexpected float PCM size")
    samples = []
    for (value,) in struct.iter_unpack("<f", raw):
        public.fail_unless(math.isfinite(value), "Non-finite PCM sample")
        samples.append(int(max(-1.0, min(1.0, value)) * 32767))
    return struct.pack(f"<I{count}h", count, *samples)


def read_bounded(path, limit):
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    public.fail_unless(len(data) <= limit, "Replay input exceeds its expected size")
    return data


def load_inventory(path):
    return validate_inventory(json.loads(read_bounded(path, 64 * 1024)))


def build_pcm(rows, folder):
    chunks = []
    for (_, _, _, name, expected), count in zip(rows, SAMPLE_COUNTS):
        raw = read_bounded(folder / name, count * 4)
        public.fail_unless(digest(raw) == expected, "Float PCM differs from the pinned inventory")
        chunks.append(pcm_clip(raw, count))
    data = b"".join(chunks)
    public.fail_unless(digest(data) == PCM_SHA256, "PCM differs from the pinned Swift replay")
    return data


def download_inventory(scratch):
    source = (HERE / "public_audio_sources.json").read_bytes()
    public.fail_unless(digest(source) == SOURCE_SHA256, "Public download pins changed")
    manifest = json.loads(source)
    manifest["commons"] = []
    clips = public.prepare(manifest, scratch)
    clips, inputs = public.with_quiet_probes(clips, public.convert(clips))
    return validate_inventory([
        [cohort, speaker, reference, path.name, digest(path.read_bytes())]
        for (cohort, speaker, reference, _), path in zip(clips, inputs)
    ])


def write_private(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)


def unique_fields(pairs):
    fields = dict(pairs)
    public.fail_unless(len(fields) == len(pairs), "Duplicate field in replay log")
    return fields


def validate_receipt(receipt, test_executable_sha256):
    expected = {
        "version": 1,
        "corpus_sha256": PCM_SHA256,
        "preview_model_sha256": PREVIEW_MODEL_SHA256,
        "quality_model_sha256": QUALITY_MODEL_SHA256,
        "test_executable_sha256": test_executable_sha256,
        "use_gpu": False,
        "threads": 1,
    }
    public.fail_unless(
        isinstance(receipt, dict) and receipt.keys() == expected.keys()
        and all(type(receipt[key]) is type(value) and receipt[key] == value for key, value in expected.items())
        and re.fullmatch(r"[0-9a-f]{64}", test_executable_sha256),
        "Replay receipt differs from the pinned models, CPU settings or XCTest executable",
    )


def parse_log(text, test_executable_sha256):
    rows = []
    receipt = None
    event_index = 0
    for line in text.split("\n"):
        if XCTEST_MARKER.match(line):
            public.fail_unless(
                event_index < len(XCTEST_EVENTS) and re.fullmatch(XCTEST_EVENTS[event_index], line),
                "XCTest replay has unexpected or out-of-order completion markers",
            )
            event_index += 1
        elif line.startswith(RECEIPT_PREFIX):
            public.fail_unless(event_index >= CASE_STARTED and receipt is None and len(line) <= 4096,
                               "Unexpected replay receipt count, order or size")
            receipt = json.loads(line[len(RECEIPT_PREFIX):], object_pairs_hook=unique_fields)
            validate_receipt(receipt, test_executable_sha256)
        elif line.startswith(PREFIX):
            public.fail_unless(receipt is not None and len(rows) < len(SAMPLE_COUNTS) and len(line) <= 32_768,
                               "Unexpected replay row count, order or size")
            rows.append(json.loads(line[len(PREFIX):], object_pairs_hook=unique_fields))
    public.fail_unless(
        event_index == len(XCTEST_EVENTS),
        "XCTest replay did not complete successfully",
    )
    public.fail_unless(receipt is not None, "Missing replay receipt")
    public.fail_unless(len(rows) == len(SAMPLE_COUNTS), "Missing replay rows")
    for index, (row, count) in enumerate(zip(rows, SAMPLE_COUNTS)):
        public.fail_unless(
            isinstance(row, dict) and row.keys() == ROW_KEYS and row["corpus"] == PCM_SHA256
            and type(row["index"]) is int and row["index"] == index
            and type(row["samples"]) is int and row["samples"] == count,
            "Unexpected replay identity, order or sample count",
        )
        decision = DECISION.fullmatch(row["decision"]) if isinstance(row["decision"], str) else None
        public.fail_unless(
            all(isinstance(row[name], str) for name in PASSES)
            and decision is not None and type(row["changes_words"]) is bool
            and (not row["changes_words"] or row["quality"] != row["draft"])
            and row["selected"] == row["quality" if decision[1] == "eligible" and row["changes_words"] else "draft"],
            "Invalid transcript pass or selection result",
        )
        for name in TIMED_PASSES:
            elapsed = row.get(name + "_ms")
            public.fail_unless(type(elapsed) in (int, float) and 0 <= elapsed <= 3_600_000,
                               "Invalid inference elapsed time")
    return receipt, rows


def timing(rows, indices):
    warm = [rows[i] for i in indices if i != 0]
    subsequent = {}
    for name in TIMED_PASSES:
        if warm:
            elapsed = [row[name + "_ms"] for row in warm]
            subsequent[name] = {"median": round(median(elapsed), 2), "max": round(max(elapsed), 2)}
    return {
        "first_clip_ms": {name: round(rows[0][name + "_ms"], 2) for name in TIMED_PASSES}
        if 0 in indices else None,
        "subsequent_clips": len(warm),
        "subsequent_clips_ms": subsequent,
    }


def compare_errors(errors, alternatives, originals, indices):
    difference = [errors[alternatives][i] - errors[originals][i] for i in indices]
    return {
        "improved": sum(value < 0 for value in difference),
        "regressed": sum(value > 0 for value in difference),
        "tied": sum(value == 0 for value in difference),
        "edit_error_delta": sum(difference),
    }


def selection_outcome(row):
    if row["selected"] != row["draft"]:
        return "quality_selected"
    if row["decision"].endswith(" gate=eligible"):
        return "draft_retained_eligible"
    return "draft_retained_by_gate"


def report(rows, replay, receipt):
    clips = [(cohort, speaker, reference, None) for cohort, speaker, reference, _, _ in rows]
    errors = {
        name: [
            lexical_distance(tokens(clip[2]), tokens(row[name]))
            for clip, row in zip(clips, replay)
        ] for name in PASSES
    }
    groups = {}
    for cohort in COHORTS:
        indices = [i for i, clip in enumerate(clips) if clip[0] == cohort]
        if not indices:
            continue
        selected = [replay[i] for i in indices]
        groups[cohort] = {
            "passes": {
                name: public.scores([clips[i] for i in indices], [row[name] for row in selected])
                for name in PASSES
            },
            "comparisons": {
                f"{alternative}_vs_{original}": compare_errors(errors, alternative, original, indices)
                for alternative, original in (
                    ("draft", "baseline"), ("quality", "baseline"), ("quality", "draft"),
                    ("selected", "baseline"), ("selected", "draft"),
                )
            },
            "selection": dict(Counter(map(selection_outcome, selected))),
            "timing": timing(replay, indices),
        }
    return {"corpus_sha256": PCM_SHA256, "inventory_sha256": INVENTORY_SHA256,
            "replay_receipt": receipt, "cohorts": groups}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare = commands.add_parser("prepare")
    prepare.add_argument("--inventory", required=True, type=Path)
    prepare.add_argument("--pcm", required=True, type=Path)
    prepare.add_argument("--fetch-public", action="store_true",
                         help="fetch the pinned VCTK slices and write a new inventory")
    score = commands.add_parser("score")
    score.add_argument("--inventory", required=True, type=Path)
    score.add_argument("--log", required=True, type=Path)
    score.add_argument("--test-executable", required=True, type=Path,
                       help="executable within the same XCTest bundle used for replay")
    args = parser.parse_args()
    try:
        if args.command == "score":
            rows = load_inventory(args.inventory)
            receipt, replay = parse_log(read_bounded(args.log, 16 * 1024 * 1024).decode("utf-8"),
                                        digest_file(args.test_executable))
            print(json.dumps(report(rows, replay, receipt), indent=2))
        elif args.fetch_public:
            public.fail_unless(not args.pcm.exists() and not args.inventory.exists()
                               and args.pcm.resolve() != args.inventory.resolve(),
                               "Supply distinct new PCM and inventory output paths")
            with TemporaryDirectory(prefix="retrace-public-passes-") as folder:
                scratch = Path(folder)
                rows = download_inventory(scratch)
                data = build_pcm(rows, scratch)
                write_private(args.pcm, data)
                write_private(args.inventory, canonical_json(rows) + b"\n")
        else:
            rows = load_inventory(args.inventory)
            write_private(args.pcm, build_pcm(rows, args.inventory.parent))
    except (OSError, UnicodeError, json.JSONDecodeError, subprocess.SubprocessError):
        parser.exit(1, "Could not read, prepare or parse the public replay inputs.\n")
    except ValueError as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
