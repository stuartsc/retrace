"""Scoped anonymous acoustic links. Only IDs and display labels leave the worker."""

from collections import Counter, OrderedDict, defaultdict
from dataclasses import dataclass
import hashlib
import json
import math
import re

from .contract import JobError

RATE = 16_000
MIN_CLEAN = 24_000
MAX_CLIP = 64_000
MODEL = "pyannote/wespeaker-voxceleb-resnet34-LM"


def clean_clips(turns, sample_count):
    """One contiguous exclusive span per label; never pad with overlapped or quiet gaps."""
    events = defaultdict(Counter)
    if len(turns) > 4096:
        raise JobError("alignment_limit")
    for start, end, label in turns:
        if not 0 <= start < end <= sample_count / RATE + 0.1:
            raise JobError("invalid_diarization_turn")
        lo, hi = math.ceil(start * RATE), min(sample_count, math.floor(end * RATE))
        if lo < hi:
            events[lo][label] += 1
            events[hi][label] -= 1
    counts, spans = Counter(), []
    previous = 0
    for index, changes in sorted(events.items()):
        if len(counts) == 1 and previous < index:
            label = next(iter(counts))
            if spans and spans[-1][0] == label and spans[-1][2] == previous:
                spans[-1] = (label, spans[-1][1], index)
            else:
                spans.append((label, previous, index))
        counts.update(changes)
        counts = +counts
        previous = index
    best = {}
    for label, lo, hi in spans:
        if hi - lo >= MIN_CLEAN and (
            label not in best or hi - lo > best[label][1] - best[label][0]
        ):
            best[label] = (lo, hi)
    return {
        label: (
            lo + max(0, hi - lo - MAX_CLIP) // 2,
            hi - (max(0, hi - lo - MAX_CLIP) + 1) // 2,
        )
        for label, (lo, hi) in best.items()
    }


def unit(values):
    if len(values) != 256 or any(not math.isfinite(n) for n in values):
        raise JobError("invalid_speaker_embeddings")
    length = math.sqrt(sum(n * n for n in values))
    if length < 1e-6:
        raise JobError("invalid_speaker_embeddings")
    return tuple(n / length for n in values)


def scope_for(job, pins):
    if job.recording_generation is None:
        return None
    return hashlib.sha256(
        json.dumps(
            [
                job.store_id,
                job.source,
                job.recording_generation,
                job.continuity_id,
                RATE,
                MODEL,
                pins["models"][MODEL]["files"]["pytorch_model.bin"],
            ],
            separators=(",", ":"),
        ).encode()
    ).hexdigest()


def display_letters(index):
    return (
        chr(65 + index) if index < 26 else chr(64 + index // 26) + chr(65 + index % 26)
    )


@dataclass(frozen=True)
class Voice:
    identity: str
    label: str
    centroid: tuple
    weight: int
    sample_start: int
    sample_end: int


@dataclass(frozen=True)
class Window:
    start: int
    end: int
    voices: dict


class SpeakerContinuity:
    """Transient process-owned centroids. Recent and reverse backlog each get exact neighbours."""

    def __init__(self):
        self.scopes = OrderedDict()

    def trial(self):
        # Values are immutable after insertion. Copy only the bounded indexes.
        candidate = SpeakerContinuity()
        candidate.scopes = OrderedDict(
            (key, windows.copy()) for key, windows in self.scopes.items()
        )
        return candidate

    def resolve(self, scope, start, end, observations):
        if scope is None or not observations:
            return {}
        if (
            not re.fullmatch(r"[0-9a-f]{64}", scope)
            or not 0 <= start < end <= 2**63 - 1
            or end - start > 960_000
            or len(observations) > 32
        ):
            raise JobError("invalid_speaker_scope")
        candidates = {}
        for cluster, (lo, hi, vector) in observations.items():
            if (
                not re.fullmatch(r"[A-Z]{1,2}", cluster)
                or not start <= lo <= hi - MIN_CLEAN
                or hi > end
            ):
                raise JobError("invalid_speaker_span")
            candidates[cluster] = (lo, hi, unit(vector))
        windows = self.scopes.setdefault(scope, OrderedDict())
        self.scopes.move_to_end(scope)
        if len(self.scopes) > 8:
            self.scopes.popitem(last=False)
        key = (start, end)
        eligible = [
            w
            for w in windows.values()
            if (w.start < start <= w.end < end or start < w.start <= end < w.end)
            and min(end, w.end) - max(start, w.start) <= 5 * RATE
        ]
        if key in windows:
            eligible.insert(0, windows[key])
        # Prefer direct acoustic evidence from the nearest genuinely adjacent
        # window. Two previous voices with the same label still compete by ID.
        known = {}
        for window in sorted(eligible, key=lambda w: (abs(w.start - start), w.start)):
            for voice in window.voices.values():
                known.setdefault(voice.identity, voice)
        scores = {
            cluster: {
                identity: sum(a * b for a, b in zip(vector, voice.centroid))
                for identity, voice in known.items()
            }
            for cluster, (_, _, vector) in candidates.items()
        }
        linked = {}
        for cluster, row in scores.items():
            ranked = sorted(row, key=row.get, reverse=True)
            if not ranked:
                continue
            top = ranked[0]
            score = row[top]
            other = max(
                (other_row[top] for c, other_row in scores.items() if c != cluster),
                default=-1,
            )
            runner_up = row[ranked[1]] if len(ranked) > 1 else -1
            if score >= 0.85 and score - max(other, runner_up) >= 0.12:
                linked[cluster] = known[top]
        # If independent chains join, preserve distinct identities without
        # advertising conflicting anonymous letters for this window.
        used = set()
        voices = {}
        for cluster in sorted(candidates, key=lambda c: (c not in linked, c)):
            lo, hi, vector = candidates[cluster]
            prior = linked.get(cluster)
            identity = (
                prior.identity
                if prior
                else hashlib.sha256(f"{scope}:{lo}:{hi}:{cluster}".encode()).hexdigest()
            )
            label = prior.label if prior else None
            if label is None or label in used:
                reserved = {v.label for v in known.values()}
                label = next(
                    display_letters(i)
                    for i in range(676)
                    if display_letters(i) not in reserved | used
                )
            used.add(label)
            # Never count the same original samples twice when 15s windows
            # share 5s. Overlapped evidence can identify, but does not train.
            if prior and lo < prior.sample_end and hi > prior.sample_start:
                voice = Voice(
                    identity,
                    label,
                    prior.centroid,
                    prior.weight,
                    prior.sample_start,
                    prior.sample_end,
                )
            elif prior:
                weight = min(4, prior.weight)
                vector = unit([a * weight + b for a, b in zip(prior.centroid, vector)])
                voice = Voice(identity, label, vector, weight + 1, lo, hi)
            else:
                voice = Voice(identity, label, vector, 1, lo, hi)
            voices[cluster] = voice
        windows[key] = Window(start, end, voices)
        if len(windows) > 12:
            windows.popitem(last=False)
        return self.labels(voices)

    @staticmethod
    def labels(voices):
        return {
            cluster: {
                "continuitySpeakerID": voice.identity,
                "continuitySpeakerLabel": "Speaker " + voice.label,
            }
            for cluster, voice in voices.items()
        }
