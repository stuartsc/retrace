"""Join independently timed readings, without granting access or publishing text.

The caller owns media and consent. Only use read jobs already admitted together
and retain their content, permission and revision checks through publication.
An uncertain boundary invalidates the proposal, never the source transcript.
"""

from __future__ import annotations

from dataclasses import dataclass
import struct
from typing import Any

from audio_worker.contract import RATE, Job, JobError
from .word_placement import PlacedWord, place_reading

_OVERLAP = 5 * RATE
_BLOCK = RATE // 50
_LIMIT = 96
_UNPROVEN = "unproven_word_join"


@dataclass(frozen=True)
class Read:
    job: Job
    pcm: bytes
    keep_start: int
    keep_end: int
    value: dict[str, Any]


@dataclass(frozen=True)
class Part:
    media_id: str
    sha256: str
    offset: int
    count: int


@dataclass(frozen=True)
class MappedWord:
    word: PlacedWord
    job_id: str
    parts: tuple[Part, ...]


@dataclass(frozen=True)
class Seam:
    sample: int
    kind: str
    left_count: int
    right_start: int


@dataclass(frozen=True)
class Proposal:
    words: tuple[MappedWord, ...]
    seams: tuple[Seam, ...]
    unplaced_in_context: int
    disputed_edge_labels: int
    uncertain_time_matches: int

    @property
    def boundaries_fully_accounted_for(self) -> bool:
        return not (
            self.disputed_edge_labels
            or self.unplaced_in_context
            or self.uncertain_time_matches
        )


def _validate(reads: list[Read] | tuple[Read, ...]) -> None:
    # Do not infer a shared recording clock from time of day or matching words.
    if not 2 <= len(reads) <= 16:
        raise JobError(_UNPROVEN)
    common = None
    prior_end = None
    identifiers, sources = set(), set()
    for i, read in enumerate(reads):
        job = read.job
        start = job.start_sample
        if (
            type(start) is not int
            or start < 0
            or not job.continuity_id
            or not job.recording_generation
            or not 1 <= len(job.media) <= 2
            or job.identifier in identifiers
            or not isinstance(read.pcm, bytes)
            or len(read.pcm) != job.sample_count * 2
            or not _OVERLAP < job.sample_count <= 60 * RATE
        ):
            raise JobError(_UNPROVEN)
        identifiers.add(job.identifier)
        scope = (
            job.store_id,
            job.source,
            job.recording_generation,
            job.continuity_id,
            job.start_ms - start * 1000 // RATE,
        )
        if common is not None and common != scope:
            raise JobError(_UNPROVEN)
        common = scope
        end = start + job.sample_count
        if (
            (prior_end is not None and prior_end - start != _OVERLAP)
            or read.keep_start != start + (_OVERLAP // 2 if i else 0)
            or read.keep_end != end - (_OVERLAP // 2 if i + 1 < len(reads) else 0)
        ):
            raise JobError(_UNPROVEN)
        prior_end = end
        for media in job.media:
            if media.media_id in sources:
                raise JobError(_UNPROVEN)
            sources.add(media.media_id)


def _label(word: PlacedWord) -> str:
    # Exclude prose punctuation, preserving signs, currency, internal apostrophes and digits.
    return word.text.strip().strip('.,!?"“”').casefold()


def _matches(a: PlacedWord, b: PlacedWord) -> bool:
    if (
        abs(a.start - b.start) > RATE * 4 // 25
        or abs(a.end - b.end) > RATE * 4 // 25
        or min(a.probability or 0, b.probability or 0) < 0.8
    ):
        return False
    overlap = min(a.end, b.end) - max(a.start, b.start)
    return (
        5 * overlap >= 2 * min(a.end - a.start, b.end - b.start)
        and any(c.isalnum() for c in a.text)
        and _label(a) == _label(b)
    )


def _run_positions(words: tuple[PlacedWord, ...]) -> list[tuple[int, int]]:
    # A single matched "yes" cannot account for two consecutive turns.
    # Compute this once even if all candidate anchors use the same word.
    labels = [_label(w) for w in words]
    result = []
    lo = 0
    while lo < len(labels):
        hi = lo + 1
        while hi < len(labels) and labels[hi] == labels[lo]:
            hi += 1
        result.extend((i - lo, hi - i) for i in range(lo, hi))
        lo = hi
    return result


def _support(unselected, retained, *, edge, at_end):
    # Prove every discarded timed word in order. A neighbouring recording's
    # second "yes" cannot answer for both repetitions. Keep the hypotheses at
    # the outer decoder edge as disputes, never evidence for automatic saving.
    if max(len(unselected), len(retained)) > _LIMIT:
        return None
    cursor = 0
    conflicts = uncertain = 0
    for i, word in enumerate(unselected):
        matches = [
            j
            for j in range(cursor, len(retained))
            if _label(word) == _label(retained[j])
            and min(word.end, retained[j].end) > max(word.start, retained[j].start)
        ]
        if len(matches) == 1:
            kept = retained[matches[0]]
            shared = min(kept.end, word.end) - max(kept.start, word.start)
            if 5 * shared >= 2 * min(kept.end - kept.start, word.end - word.start):
                if (
                    max(abs(kept.start - word.start), abs(kept.end - word.end))
                    > RATE * 4 // 25
                ):
                    uncertain += 1
                cursor = matches[0] + 1
                continue
            # A sliver of shared time can be two adjacent repetitions.
            # Only a clipped low-confidence edge can remain as a dispute.

        clipped = (
            i == len(unselected) - 1 and edge - word.end <= 2 * _BLOCK
            if at_end
            else i == 0 and word.start - edge <= 2 * _BLOCK
        )
        if (
            len(matches) > 1
            or not clipped
            or word.probability is None
            or word.probability >= 0.90
        ):
            return None
        conflicts += 1
    return conflicts, uncertain


def _verify_edges(a, b, entry, left_end, right_start):
    left_cut, right_cut = entry.left_count, entry.right_start
    # The entire suffix and prefix lie in the overlap. Look into the other
    # window only as far as its samples are present in both inputs.
    extra_left = _support(
        a[left_cut:],
        [w for w in b[right_cut:] if w.start < left_end],
        edge=left_end,
        at_end=True,
    )
    extra_right = _support(
        b[:right_cut],
        [w for w in a[:left_cut] if w.end > right_start],
        edge=right_start,
        at_end=False,
    )
    if extra_left is None or extra_right is None:
        raise JobError(_UNPROVEN)
    return (extra_left[0] + extra_right[0], extra_left[1] + extra_right[1])


def _energy(pcm: bytes, offset: int) -> int:
    return sum(x * x for x in struct.unpack_from(f"<{_BLOCK}h", pcm, offset * 2))


def _joint(left, a, right, b) -> Seam:
    middle = left.keep_end
    lower, upper = middle - RATE, middle + RATE
    # Bound work before comparing all possible adjacent anchor pairs.
    left_indices = [
        i for i in range(1, len(a)) if a[i - 1].end <= upper and a[i].start >= lower
    ]
    right_indices = [
        j for j in range(1, len(b)) if b[j - 1].end <= upper and b[j].start >= lower
    ]
    if max(len(left_indices), len(right_indices)) > _LIMIT:
        raise JobError(_UNPROVEN)
    positions_a, positions_b = _run_positions(a), _run_positions(b)
    choices = []
    for i in left_indices:
        for j in right_indices:
            if (
                a[i - 1].end > b[j].start
                or not _matches(a[i - 1], b[j - 1])
                or not _matches(a[i], b[j])
                or positions_a[i - 1] != positions_b[j - 1]
                or positions_a[i] != positions_b[j]
            ):
                continue
            # Cut only between two matching, consecutive observations, never
            # at a rounded word centre. Both reads must agree on a pause.
            start = max(a[i - 1].end, b[j - 1].end, lower)
            stop = min(a[i].start, b[j].start, upper)
            safety = 2 * _BLOCK
            for sample in range(start + safety, stop - safety - _BLOCK + 1, _BLOCK):
                earlier = _energy(left.pcm, sample - left.job.start_sample)
                later = _energy(right.pcm, sample - right.job.start_sample)
                # Below -45 dBFS RMS in both copies for a 20 ms cut only.
                # Never use this threshold to classify or remove recordings.
                if max(earlier, later) > _BLOCK * 184**2:
                    continue
                e = earlier + later
                cut = sample + _BLOCK // 2
                choices.append(
                    ((0, e, abs(cut - middle), cut), Seam(cut, "pause", i, j))
                )
            cut = (a[i - 1].end + b[j].start) // 2
            if lower <= cut <= upper:
                choices.append(
                    ((1, 0, abs(cut - middle), cut), Seam(cut, "words", i, j))
                )
    if not choices:
        raise JobError(_UNPROVEN)
    return min(choices, key=lambda item: item[0])[1]


def _mapped(job: Job, word: PlacedWord) -> MappedWord:
    # A word can cross the cut between two original AAC objects. Preserve
    # each file-local range instead of seeking into the wrong recording.
    cursor = job.start_sample
    parts = []
    for item in job.media:
        lo, hi = max(word.start, cursor), min(word.end, cursor + item.count)
        if hi > lo:
            parts.append(
                Part(item.media_id, item.sha256, item.offset + lo - cursor, hi - lo)
            )
        cursor += item.count
    if not parts or sum(p.count for p in parts) != word.end - word.start:
        raise JobError(_UNPROVEN)
    return MappedWord(word, job.identifier, tuple(parts))


def assemble(reads: list[Read] | tuple[Read, ...]) -> Proposal:
    """Keep source-linked words for the entire supplied sequence, or no proposal."""
    _validate(reads)
    placed = [
        place_reading(
            r.value,
            start=r.job.start_sample,
            end=r.job.start_sample + r.job.sample_count,
            keep_start=r.keep_start,
            keep_end=r.keep_end,
        )
        for r in reads
    ]
    seams = tuple(
        _joint(reads[i - 1], placed[i - 1].words, reads[i], placed[i].words)
        for i in range(1, len(reads))
    )
    edges = tuple(
        _verify_edges(
            placed[i].words,
            placed[i + 1].words,
            seam,
            reads[i].job.start_sample + reads[i].job.sample_count,
            reads[i + 1].job.start_sample,
        )
        for i, seam in enumerate(seams)
    )
    words = []
    for i, capture in enumerate(placed):
        first = seams[i - 1].right_start if i else 0
        last = seams[i].left_count if i < len(seams) else len(capture.words)
        if first >= last:
            raise JobError(_UNPROVEN)
        words.extend(_mapped(reads[i].job, w) for w in capture.words[first:last])
    if any(a.word.end > b.word.start for a, b in zip(words, words[1:])):
        raise JobError(_UNPROVEN)
    return Proposal(
        tuple(words),
        seams,
        sum(p.discarded_prefix + p.discarded_suffix for p in placed),
        sum(edge[0] for edge in edges),
        sum(edge[1] for edge in edges),
    )
