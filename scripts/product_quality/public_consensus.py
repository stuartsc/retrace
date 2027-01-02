"""Offline audit of local corrections on three fixed public AAC playbacks.

The model is identical for both contexts. Agreement is not independent evidence
of truth. This module never authorises a revision, opens a library or runs ASR.
"""

from collections import Counter
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from audio_worker.contract import JobError
from product_quality import paced_report as paced, public_second_pack as second, public_windows as windows
from product_quality.word_placement import place_reading
from speech_accuracy.saved_sentences import decode_json
from speech_accuracy.score import InputError, require, tokens

# Public lab receipts. The three replays and six compact word-time arrays are
# intentionally external to git. Hash before parsing, including the old replay
# without a PCM member. Each pair covers exactly the adjacent native files.
CASES = {
    "vctk24_adjacent": (
        ("pacedadj255/replay.log", "56d27bfd10a69a6f03fc361001949273500c12d17952f2fc66176c8f3dfe2b5e"),
        ("oneadjacent272.json", "babbd5e275d6618c7aab04718e3693935d2bf82152db24cbdc523d48491befc1"),
        ("pairedadjacent272.json", "b74b02f475f3b8747760be9e18ef1c02a8845e174687af63be22595e610b72c6"),
    ),
    "vctk24_room": (
        ("paced259/replay.log", "c1d39285653120b1ffd8c9d743e9e554aab7cbb00192c6ba3045991de5acfa5a"),
        ("oneroom272.json", "50fb5607e8c7241e30967bf1efde6b375b15cab040bb702d044bbaeef101936b"),
        ("pairedroom272.json", "eb6388c06245966ff62d5cca608f19f78f5d99c93208875f29d40025febc3937"),
    ),
    "vctk23_room": (
        ("paced261/replay.log", second.REPLAY_SHA256),
        ("confirm271.json", "9c3ca469a70afda7737df2453ac852baaf92ebd0b7804c7a569de38a2d75c180"),
        ("emissions270.json", "42e6ec7ecd4387173bfd046603e03feecbb5bf84179243317fae6b62381de7c1"),
    ),
}

FIELD = re.compile(r"([A-Za-z]+(?:['’][A-Za-z]+)*)([.,!?]*)")
TOLERANCE = windows.RATE // 20  # 50 ms


def _frames(fields):
    """Index a two-word anchor on each side, retaining duplicate occurrences."""
    labels = [match[1].casefold() if (match := FIELD.fullmatch(t.strip())) else None for t in fields]
    for i in range(2, len(labels) - 2):
        phrase = labels[i - 2:i + 3]
        if all(phrase):
            yield (*phrase[:2], *phrase[3:]), i, labels[i]


def _evidence(words, start, end):
    indexed = {}
    for anchors, i, label in _frames([word.text for word in words]):
        span = words[i - 2:i + 3]
        if span[0].start < start or span[-1].end > end:
            continue
        # Veto duplicate anchors even when only one sounds confident.
        if anchors in indexed or any(w.probability is None or w.probability < 0.85 for w in span) \
                or span[2].probability < 0.95:
            indexed[anchors] = None
        else:
            indexed[anchors] = (label, span)
    return indexed


def compare_fields(text, individual, paired, start, end, *, coverage=None):
    """Compute a hypothetical score input while preserving all unedited bytes."""
    first, other = (_evidence(words, start, end) for words in (individual, paired))
    fields = tuple(re.finditer(r"\S+", text))
    candidates = list(_frames([field[0] for field in fields]))
    counts = Counter(anchor for anchor, _, _ in candidates)
    changes = {}
    for key, i, old in candidates:
        a, b = first.get(key), other.get(key)
        if counts[key] != 1 or not a or not b or a[0] != b[0] or a[0] == old:
            continue
        if any(max(abs(x.start - y.start), abs(x.end - y.end)) > TOLERANCE
               or min(x.end, y.end) <= max(x.start, y.start) for x, y in zip(a[1], b[1], strict=True)):
            continue
        if coverage is not None and any(
            word.start < lo or word.end > hi
            for vote in (a, b)
            for word, (lo, hi) in zip(vote[1], coverage[i - 2:i + 3], strict=True)
        ):
            continue
        changes[i] = FIELD.fullmatch(a[1][2].text.strip())[1]
    # Never use a changed word as an anchor for another change.
    changed = 0
    for i in reversed(changes):
        if any(j in changes for j in (i - 2, i - 1, i + 1, i + 2)):
            continue
        offset = fields[i].start()
        end_word = offset + FIELD.fullmatch(fields[i][0]).end(1)
        text = text[:offset] + changes[i] + text[end_word:]
        changed += 1
    return text, changed


def _draft_coverage(row, text):
    """Locate the displayed fields in their unique recorded input windows."""
    excerpt = row.get("excerpt")
    require(excerpt is not None and len(excerpt["windows"]) == len(excerpt["lengths"]), "missing_excerpt")
    chunks = paced.draft_windows(row["text"], excerpt["windows"], excerpt["lengths"], excerpt["grant"])
    fields = [(word, (chunk.start, chunk.end)) for chunk in chunks for word in chunk.words]
    draft = text.split()
    hits = [i for i in range(len(fields) - len(draft) + 1)
            if [w for w, _ in fields[i:i + len(draft)]] == draft]
    require(len(hits) == 1 and draft, "ambiguous_draft_phrase")
    return [bounds for _, bounds in fields[hits[0]:hits[0] + len(draft)]]


def reconcile(lines, draft_bounds, aac_bounds, single, pairs, *, rows=None):
    def place(values, plan):
        return [place_reading(value, start=r.start, end=r.end, keep_start=r.keep_start,
                              keep_end=r.keep_end).words for r, value in zip(plan, values, strict=True)]

    one = windows.read_plan(aac_bounds, "overlap_midpoint")
    two = windows.read_plan(aac_bounds, "pair_midpoint")
    originals, joined = place(single, one), place(pairs, two)
    require(len(draft_bounds) == len(one), "recording_count")
    result, total = [], 0
    for row, text in lines:
        require(1 <= row <= len(one), "recording_link")
        i = row - 1
        r, group = one[i], two[i // 2]
        # The last unpaired recording supplies just one hypothesis. Words in
        # the other half of a paired crop cannot vouch for this recording.
        if (r.start, r.end) != (group.start, group.end):
            lower = r.keep_start if i % 2 else r.start
            upper = r.end if i % 2 else r.keep_end
            text, changed = compare_fields(text, originals[i], joined[i // 2],
                                           max(lower, draft_bounds[i][0]), min(upper, draft_bounds[i][1]),
                                           coverage=_draft_coverage(rows[i], text) if rows is not None else None)
            total += changed
        result.append(text)
    return result, total


def measure(reference, original, trial):
    before, after = [windows.accuracy(reference, [w for line in lineset for w in tokens(line)])
                     for lineset in (original, trial)]
    edits = windows.paired_positions(before, after)
    baseline, current = before.counts(len(reference)), after.counts(len(reference))
    lost_certain = len(before.definite - after.definite)
    regressed = (current["errors"] > baseline["errors"] or lost_certain > 0
                 or edits["alignment_dependent_losses"] > 0 or edits["definite_losses"] > 0)
    return {"before": baseline, "after": current, **edits,
            "lost_certain_matches": lost_certain, "regressed": regressed}


def run(root):
    _, primary = windows.load_pack(root / "holdout23")
    _, extra = second.load_pack()
    report = {}
    for key, inputs in CASES.items():
        replay, single, pairs = [windows.file_bytes(root / name, 512_000, digest, "public_receipt")
                                 for name, digest in inputs]
        records = paced.replay_records(replay)
        payload = paced.wire(records["PRESENTATION_INPUT"][0])
        geometry = second.BOUNDS if key == "vctk23_room" else windows.WINDOWS[payload["spacing"]]
        rows = sorted(payload["rows"], key=lambda x: x["id"])
        require([r["id"] for r in rows] == list(range(1, len(geometry) + 1)), "row_order")
        bounds = [(r["original"]["startSample"], r["original"]["startSample"] + r["original"]["sampleCount"])
                  for r in rows]
        readings, _ = paced.review_reading(records["REVIEW"][0], "draft", payload["sequenceSHA256"], len(rows))
        lines = [(index, text) for index, text, _ in readings]
        trial, count = reconcile(lines, bounds, geometry, decode_json(single), decode_json(pairs), rows=rows)
        # The reference is never an input to selecting edits.
        reference = [w for clip in (extra if key == "vctk23_room" else primary) for w in clip]
        report[key] = {"reference_words": len(reference), "hypothetical_changes": count,
                       "scope": "frozen_replay_comparison_only", "same_audio_verified": False,
                       "max_recording_edge_difference_samples": max(
                           abs(x - y) for a, b in zip(bounds, geometry, strict=True)
                           for x, y in zip(a, b, strict=True)),
                       "replay_has_pcm_digest": "pcmSHA256" in payload,
                       **measure(reference, [text for _, text in lines], trial)}
    return report


if __name__ == "__main__":
    try:
        result = run(Path(__file__).resolve().parents[3])
        print(json.dumps(result, indent=2, allow_nan=False))
        if any(x["regressed"] for x in result.values()):
            sys.exit(3)
    except (InputError, JobError, OSError, ValueError, TypeError, KeyError, IndexError):
        print('{"error":"public_receipt_check_failed"}', file=sys.stderr)
        sys.exit(2)
