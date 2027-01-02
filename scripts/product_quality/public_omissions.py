"""Measure missing-word evidence in two pinned readings of public utterances.

The omissions are synthetic, specified by positions in the published reference.
This diagnostic does not run a model or produce a replacement transcript.
"""

from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from audio_worker.contract import JobError
from product_quality import paced_report as paced, public_aac as aac, public_windows as windows
from product_quality.word_placement import PlacedWord, place_reading
from speech_accuracy.saved_sentences import decode_json
from speech_accuracy.score import InputError, require, tokens

AAC_SHA256 = "05bff404ab39edb2feec8c23eab3932a4f404101d5300e3368b0627652ec7494"
READINGS_SHA256 = "e2f18478a15c98d209812f12cb0d5953d9fa753c98335ad89ba46f81ad4295f5"
MODEL_REVISION = "49e6aa286ad60c14352c404340ded53710378a11"
CLIPS = 24
JOIN_FRAMES = 6400
OMISSIONS = ((0, 0), (0, 5), (3, 0), (3, 3), (9, 0), (9, 2))
CONTROL = (16, 2)


@dataclass(frozen=True)
class Reading:
    labels: tuple[str, ...]
    timing: tuple[PlacedWord | None, ...]


@dataclass(frozen=True)
class Match:
    lexical: str
    span: tuple[int, int] | None = None
    probability: float | None = None


def local_artifact(root, row, role, name, limit, size=None):
    """An absent copy limits the evidence. A present corrupt copy fails the run."""
    try:
        (root / name).lstat()
    except FileNotFoundError:
        return None
    return aac._artifact(root, row, role, name, limit, exact_size=size)[1]


def load_media(root, originals):
    ranges, start = [], 0
    for clip in originals:
        end = start + len(clip) // aac.FRAME_BYTES
        ranges.append((start, end))
        start = end
    inventory = aac._inventory(root, AAC_SHA256, windows.PCM_SHA256, {"utterance": ranges})
    rows = [inventory["utterance", index] for index in range(CLIPS)]
    decoded, verified_media = [], 0
    for index, (row, clip) in enumerate(zip(rows, originals, strict=True)):
        name = f"utterance-{index:02}"
        require(row["pcm"]["bytes"] == len(clip), "utterance_pcm_size")
        decoded.append(local_artifact(root, row, "pcm", name + ".pcm", len(clip), len(clip)))
        verified_media += local_artifact(root, row, "media", name + ".m4a", aac.MEDIA_LIMIT) is not None
    return rows, decoded, verified_media


def load_reading(raw, frames):
    row = paced.fields(raw, {"text", "words", "elapsed", "sample_count", "sha256"})
    require(paced.integer(row["sample_count"]) == frames, "reading_samples")
    require(isinstance(row["sha256"], str) and paced.SHA256.fullmatch(row["sha256"]), "reading_digest")
    rows = row["words"]
    require(isinstance(rows, list) and len(rows) <= windows.MODEL_OUTPUT_WORD_LIMIT, "reading_words")
    words = []
    for entry in rows:
        require(isinstance(entry, list) and len(entry) == 4, "reading_timing")
        words.append(dict(zip(("word", "start", "end", "probability"), entry, strict=True)))
    placed = place_reading({"text": row["text"], "segments": [{"words": words}]},
                           start=0, end=frames, keep_start=0, keep_end=frames)
    labels, timing = [], []
    for word in placed.words:
        parts = tokens(word.text)
        labels.extend(parts)
        timing.extend([word if len(parts) == 1 else None] * len(parts))
    require(labels == tokens(row["text"]), "reading_token_order")
    return Reading(tuple(labels), tuple(timing))


def verify_pair(first, second, digest):
    if first is None or second is None:
        return False
    pair = first + bytes(JOIN_FRAMES * aac.FRAME_BYTES) + second
    require(hashlib.sha256(pair).hexdigest() == digest, "pair_pcm_digest")
    return True


def occurrence(reference, reading, index, start, end):
    """A definite lexical match can still lack an unambiguous word span."""
    certainty, possibility = paced.minimum_edit_matches(reference, reading.labels)
    if index not in certainty:
        return Match("ambiguous" if index in possibility else "missing")
    label = reference[index]
    # The lexical match does not identify which timed token supplied it, even
    # when only one of the duplicate tokens falls within the expected clip.
    if reading.labels.count(label) != 1:
        return Match("definite")
    word = reading.timing[reading.labels.index(label)]
    if word is None or not start <= word.start < word.end <= end:
        return Match("definite")
    return Match("definite", (word.start - start, word.end - start), word.probability)


def evidence_for(targets, references, isolated, paired, frames, paired_verified):
    measurements = []
    for clip, word in targets:
        left = clip - clip % 2
        shift = frames[left] + JOIN_FRAMES if clip % 2 else 0
        pair_word = word + (len(references[left]) if clip % 2 else 0)
        solo = occurrence(references[clip], isolated[clip], word, 0, frames[clip])
        joined = occurrence(references[left] + references[left + 1], paired[left // 2],
                            pair_word, shift, shift + frames[clip])
        measurements.append((solo, joined, paired_verified[left // 2]))
    return measurements


def confidence_bounds(matches):
    values = [match.probability for match in matches if match.probability is not None]
    return [min(values), max(values)] if values else None


def _metrics(measurements):
    both = [(solo, joined) for solo, joined, _ in measurements if solo.lexical == joined.lexical == "definite"]
    timed = [(solo.span, joined.span) for solo, joined in both if solo.span is not None and joined.span is not None]
    return {
        "cases": len(measurements),
        "isolated_definite_matches": sum(solo.lexical == "definite" for solo, _, _ in measurements),
        "paired_definite_matches": sum(joined.lexical == "definite" for _, joined, _ in measurements),
        "same_model_definite_matches": len(both),
        "same_model_clip_contained_spans": len(timed),
        "same_model_overlapping_spans": sum(max(a[0], b[0]) < min(a[1], b[1]) for a, b in timed),
        "max_start_difference_frames": max((abs(a[0] - b[0]) for a, b in timed), default=None),
        "max_end_difference_frames": max((abs(a[1] - b[1]) for a, b in timed), default=None),
        "isolated_probability_range": confidence_bounds(solo for solo, _, _ in measurements),
        "paired_probability_range": confidence_bounds(joined for _, joined, _ in measurements),
    }


def summarize(measurements):
    return {
        "supplied_readings": _metrics(measurements),
        "pair_pcm_reverified": _metrics([entry for entry in measurements if entry[2]]),
    }


def run(root):
    originals, references = windows.load_pack(root / "holdout23")
    require(len(originals) == CLIPS, "reference_clips")
    frames = [len(clip) // aac.FRAME_BYTES for clip in originals]
    reference = [word for clip in references for word in clip]
    receipt, decoded, verified_media = load_media(root / "public213a", originals)
    model = paced.fields(decode_json(windows.file_bytes(
        root / "modelOmission287.json", 32_000, READINGS_SHA256, "reading_receipt_digest")),
        {"scope", "receipt", "model", "isolated", "paired"})
    require(model["scope"] == "published_speech_laboratory_only" and model["receipt"] == AAC_SHA256
            and model["model"] == MODEL_REVISION, "reading_receipt_scope")
    require(isinstance(model["isolated"], list) and len(model["isolated"]) == CLIPS
            and isinstance(model["paired"], list) and len(model["paired"]) == CLIPS // 2, "reading_count")

    isolated = []
    for row, raw, length in zip(receipt, model["isolated"], frames, strict=True):
        reading = load_reading(raw, length)
        require(raw["sha256"] == row["pcm"]["sha256"], "isolated_pcm_receipt")
        isolated.append(reading)
    paired, paired_verified = [], []
    for left, raw in zip(range(0, CLIPS, 2), model["paired"], strict=True):
        paired.append(load_reading(raw, frames[left] + JOIN_FRAMES + frames[left + 1]))
        paired_verified.append(verify_pair(decoded[left], decoded[left + 1], raw["sha256"]))

    def score(readings):
        accuracy = windows.accuracy(reference, [label for reading in readings for label in reading.labels])
        return accuracy.counts(len(reference))

    omissions = evidence_for(OMISSIONS, references, isolated, paired, frames, paired_verified)
    control = evidence_for((CONTROL,), references, isolated, paired, frames, paired_verified)
    synthetic = [word for clip, words in enumerate(references) for index, word in enumerate(words)
                 if (clip, index) not in OMISSIONS]
    return {
        "scope": "pinned_public_measurement",
        "independent_model_support": False,
        "publication_authorised": False,
        "reference_words": len(reference),
        "inputs": {
            "isolated_receipt_matches": len(isolated),
            "paired_receipt_geometries": len(paired),
            "aac_copies_verified": verified_media,
            "decoded_utterance_copies_verified": sum(clip is not None for clip in decoded),
            "paired_pcm_digests_verified": sum(paired_verified),
        },
        "isolated": score(isolated),
        "paired": score(paired),
        "synthetic_draft": windows.accuracy(reference, synthetic).counts(len(reference)),
        "synthetic_omissions": summarize(omissions),
        "intact_control": summarize(control),
    }


if __name__ == "__main__":
    try:
        print(json.dumps(run(Path(__file__).resolve().parents[3]), indent=2, allow_nan=False))
    except (InputError, JobError, OSError, ValueError, TypeError, KeyError, IndexError):
        print('{"error":"public_omissions_receipt_check_failed"}', file=sys.stderr)
        sys.exit(2)
