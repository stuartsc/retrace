"""Prepare the pinned public XCTest replay and score its private output offline."""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from dataclasses import asdict, dataclass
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
# Each speaker contributes a contiguous block of original clips. A quiet copy
# or the first original clip from either speaker has no independent prior clip.
CONTEXT_INDICES = {*range(1, 11), *range(12, 23)}
CONTEXT_KEYS = {"prior_index", "text", "decision", "prompt_safe", "context_ms", "selected"}
V2_DECISION = re.compile(
    r"stage=(?P<stage>quality|context) reason=(?P<reason>[A-Za-z]+) "
    r"before=(?P<before>0|[1-9][0-9]{0,3}) after=(?P<after>0|[1-9][0-9]{0,3}) "
    r"matched=(?P<matched>0|[1-9][0-9]{0,3}) coveragePct=(?P<coverage>[0-9]{1,3}|na) "
    r"modelConfidencePct=(?P<confidence>na|0|[1-9][0-9]{0,2}) gate=(?P<gate>eligible|keep)"
)
V2_REASONS = {
    "eligible": {"initial", "equivalent", "extensionAccepted", "correction"},
    "keep": {"bounds", "empty", "flagged", "confidence", "repetition", "protectedTerm", "loss", "unsupported", "masking"},
}
INVALID_PRIOR_READINGS = {"", "[silence]", "[hallucination]", "[decode_error]"}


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
    version = receipt.get("version") if isinstance(receipt, dict) else None
    expected = {
        "version": version,
        "corpus_sha256": PCM_SHA256,
        "preview_model_sha256": PREVIEW_MODEL_SHA256,
        "quality_model_sha256": QUALITY_MODEL_SHA256,
        "test_executable_sha256": test_executable_sha256,
        "use_gpu": False,
        "threads": 1,
    }
    public.fail_unless(
        type(version) is int and version in (1, 2) and receipt.keys() == expected.keys()
        and all(type(receipt[key]) is type(value) and receipt[key] == value for key, value in expected.items())
        and re.fullmatch(r"[0-9a-f]{64}", test_executable_sha256),
        "Replay receipt differs from the pinned models, CPU settings or XCTest executable",
    )


def context_eligible(row):
    return row["index"] in CONTEXT_INDICES and row["decision"].endswith(" gate=keep")


def valid_elapsed(elapsed):
    return type(elapsed) in (int, float) and 0 <= elapsed <= 3_600_000


def context_final(row):
    context = row["context"]
    return row["selected"] if context is None else context["selected"]


def context_qualified(context):
    return context["decision"].endswith(" gate=eligible") and context["prompt_safe"]


def confirmed_predecessor(row):
    final = context_final(row).strip().lower()
    context = row["context"]
    return final not in INVALID_PRIOR_READINGS and (
        row["decision"].endswith(" gate=eligible") or context is not None and context_qualified(context)
    )


def diagnostic_counts_valid(reason, before, after, matched, confidence):
    if reason == "bounds":
        return matched == 0 and (before == after == 0 or 256 < max(before, after) <= 4096)
    if max(before, after) > 256:
        return False
    if reason == "empty":
        return after == 0
    if after == 0:
        return False
    if reason == "flagged":
        return True
    if reason == "initial":
        return before == 0
    if before == 0:
        return False
    if reason == "equivalent":
        return before == after == matched
    if reason == "correction":
        return before >= 8 and before == after and matched == before - 1 and confidence >= 80
    if reason == "extensionAccepted":
        added = after - before
        return matched == before and (
            before >= 3 and added == 1 and confidence >= 80
            or 4 <= before <= 8 and 2 <= added <= min(12, before * 2) and confidence >= 85
        )
    return True


def validate_gate(text, saved, candidate, stage):
    decision = V2_DECISION.fullmatch(text)
    message = f"Invalid {stage} gate diagnostic"
    public.fail_unless(decision is not None and decision["stage"] == stage, message)
    before, after, matched = (int(decision[key]) for key in ("before", "after", "matched"))
    coverage = str(matched * 100 // before) if before else "na"
    confidence = -1 if decision["confidence"] == "na" else int(decision["confidence"])
    reason = decision["reason"]
    public.fail_unless(
        reason in V2_REASONS[decision["gate"]] and matched <= min(before, after)
        and decision["coverage"] == coverage and confidence <= 100
        and (not before or bool(saved.strip())) and (not after or bool(candidate.strip()))
        and diagnostic_counts_valid(reason, before, after, matched, confidence),
        message,
    )
    return before, after


def validate_context(row, rows):
    context = row["context"]
    independent_prompt = row["independent_prompt"]
    public.fail_unless(type(independent_prompt) is bool and independent_prompt == (context is not None),
                       "Invalid context independent prompt marker")
    if context is None:
        return
    public.fail_unless(
        context_eligible(row) and isinstance(context, dict) and context.keys() == CONTEXT_KEYS
        and type(context["prior_index"]) is int and context["prior_index"] == row["index"] - 1
        and confirmed_predecessor(rows[context["prior_index"]])
        and all(isinstance(context[key], str) for key in ("text", "decision", "selected"))
        and type(context["prompt_safe"]) is bool and valid_elapsed(context["context_ms"]),
        "Invalid context pass, prior clip or elapsed time",
    )
    before, after = validate_gate(context["decision"], row["selected"], context["text"], "context")
    public.fail_unless(not context["prompt_safe"] or before > 0 and after > 0, "Invalid context prompt safety")
    selected = context["text"] if context_qualified(context) else row["selected"]
    public.fail_unless(context["selected"] == selected, "Invalid context selection result")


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
    version = receipt["version"]
    row_keys = ROW_KEYS | {"context", "independent_prompt"} if version == 2 else ROW_KEYS
    for index, (row, count) in enumerate(zip(rows, SAMPLE_COUNTS)):
        public.fail_unless(
            isinstance(row, dict) and row.keys() == row_keys and row["corpus"] == PCM_SHA256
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
            public.fail_unless(valid_elapsed(row[name + "_ms"]), "Invalid inference elapsed time")
        if version == 2:
            validate_gate(row["decision"], row["draft"], row["quality"], "quality")
            validate_context(row, rows)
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


@dataclass
class DecisionCounts:
    attempted_clips: int = 0
    reference_words: int = 0
    comparator_edit_errors: int = 0
    candidate_edit_errors: int = 0
    selected_edit_errors: int = 0
    raw_candidate_better: int = 0
    raw_candidate_worse: int = 0
    raw_candidate_equal: int = 0
    potential_errors_saved: int = 0
    potential_errors_introduced: int = 0
    promoted_errors_saved: int = 0
    promoted_errors_introduced: int = 0
    prevented_errors: int = 0
    missed_improvement_errors: int = 0
    prompt_safety_failed_clips: int = 0

    def add(self, reference_words, before, candidate, selected, prompt_safe):
        raw_delta = candidate - before
        selected_delta = selected - before
        potential_saved = max(0, -raw_delta)
        potential_introduced = max(0, raw_delta)
        promoted_saved = max(0, -selected_delta)
        promoted_introduced = max(0, selected_delta)

        self.attempted_clips += 1
        self.reference_words += reference_words
        self.comparator_edit_errors += before
        self.candidate_edit_errors += candidate
        self.selected_edit_errors += selected
        self.raw_candidate_better += raw_delta < 0
        self.raw_candidate_worse += raw_delta > 0
        self.raw_candidate_equal += raw_delta == 0
        self.potential_errors_saved += potential_saved
        self.potential_errors_introduced += potential_introduced
        self.promoted_errors_saved += promoted_saved
        self.promoted_errors_introduced += promoted_introduced
        # A validated selection either kept the prior text or used the candidate.
        self.prevented_errors += potential_introduced - promoted_introduced
        self.missed_improvement_errors += potential_saved - promoted_saved
        self.prompt_safety_failed_clips += prompt_safe is False


def decision_effects(stage, replay, references, errors, indices):
    comparator, selected = ("draft", "selected") if stage == "quality" else ("selected", "final")
    totals = DecisionCounts()
    by_outcome = defaultdict(lambda: defaultdict(DecisionCounts))
    for i in indices:
        row = replay[i]
        if stage == "quality":
            attempt = row
            prompt_safe = None
            changed = row["changes_words"]
        else:
            attempt = row["context"]
            if attempt is None:
                continue
            prompt_safe = attempt["prompt_safe"]
            changed = (
                attempt["selected"] != row["selected"] or tokens(attempt["text"]) != tokens(row["selected"])
            )

        decision = V2_DECISION.fullmatch(attempt["decision"])
        if decision["gate"] == "keep":
            outcome = "gate_rejected"
        elif not changed:
            outcome = "unchanged"
        elif prompt_safe is False:
            outcome = "prompt_safety_rejected"
        else:
            outcome = "accepted"
        for counts in (totals, by_outcome[outcome][decision["reason"]]):
            counts.add(len(references[i]), errors[comparator][i], errors[stage][i], errors[selected][i], prompt_safe)

    return {
        "comparator": comparator,
        "totals": asdict(totals),
        "by_outcome": {
            outcome: {reason: asdict(counts) for reason, counts in reasons.items()}
            for outcome, reasons in by_outcome.items()
        },
    }


def context_report(clips, replay, errors, indices):
    finals = {i: context_final(replay[i]) for i in indices}
    ran = [i for i in indices if replay[i]["context"] is not None]
    eligible = sum(context_eligible(replay[i]) for i in indices)
    changed = sum(finals[i] != replay[i]["selected"] for i in ran)
    elapsed = [replay[i]["context"]["context_ms"] for i in ran]
    context_text = {i: replay[i]["context"]["text"] for i in ran}
    return {
        "final": public.scores([clips[i] for i in indices], [finals[i] for i in indices]),
        "final_vs_draft": compare_errors(errors, "final", "draft", indices),
        "final_vs_selected": compare_errors(errors, "final", "selected", indices),
        "context_vs_selected": {
            "context": public.scores([clips[i] for i in ran], [context_text[i] for i in ran]),
            "selected": public.scores([clips[i] for i in ran], [replay[i]["selected"] for i in ran]),
            "comparison": compare_errors(errors, "context", "selected", ran),
        } if ran else None,
        "counts": {
            "eligible": eligible, "ran": len(ran), "changed": changed, "retained": len(ran) - changed,
            "missing_independent_prompt": eligible - len(ran),
        },
        "timing_ms": {"median": round(median(elapsed), 2), "max": round(max(elapsed), 2)} if elapsed else None,
    }


def report(rows, replay, receipt):
    clips = [(cohort, speaker, reference, None) for cohort, speaker, reference, _, _ in rows]
    references = [tokens(clip[2]) for clip in clips]
    errors = {
        name: [lexical_distance(reference, tokens(row[name])) for reference, row in zip(references, replay)]
        for name in PASSES
    }
    if receipt["version"] == 2:
        errors["final"] = [
            lexical_distance(reference, tokens(context_final(row))) for reference, row in zip(references, replay)
        ]
        errors["context"] = {
            i: lexical_distance(references[i], tokens(row["context"]["text"]))
            for i, row in enumerate(replay) if row["context"] is not None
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
        if receipt["version"] == 2:
            groups[cohort]["context_replay"] = context_report(clips, replay, errors, indices)
            groups[cohort]["decision_effects"] = {
                stage: decision_effects(stage, replay, references, errors, indices) for stage in ("quality", "context")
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
