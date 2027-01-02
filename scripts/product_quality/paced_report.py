"""Score the public paced replay and its matching dashboard projection."""

from __future__ import annotations

import base64
from collections import Counter, defaultdict
from dataclasses import dataclass
import hashlib
from itertools import groupby
import json
import math
from pathlib import Path
import re
import struct
import sys
import unicodedata

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from speech_accuracy.prepare_sentences import PCM_SHA256, PCM_SIZE
from speech_accuracy.saved_sentences import (
    EDITS, XCTEST_INTERRUPTION, XCTEST_STAMP, XCTEST_SUMMARY, XCTEST_TIME,
    decode_json, load_inventory, read_bounded,
)
from speech_accuracy.score import InputError, PrivateArgumentParser, align, require, tokens

RATE = 16_000
REFERENCE_WORDS = 218
ADDITIONAL_PCM_SIZE = 3_693_962
ADDITIONAL_PCM_SHA256 = "75421b9c7b2d7172bd51ceff7d6d3fd483e7fc4d2bf2029f5d742f678eff1176"
ADDITIONAL_REFERENCE_SIZE = 2_160
ADDITIONAL_REFERENCE_SHA256 = "693d6eb850959ce24fd936bdb7d3a205db9112a8629c36bd8fb418c9788a49a1"
ADDITIONAL_REFERENCE_CLIPS = 23
ADDITIONAL_REFERENCE_WORDS = 283
LEADING_FRAMES = 6_400
TRAILING_FRAMES = 48_000
JOIN_FRAMES = {"adjacent": 0, "room": LEADING_FRAMES}
OPENING_PHRASE_WORDS = 3
MAX_FEED_DELAY_NS = 200_000_000
ONSET_WINDOW_FRAMES = RATE // 50
ONSET_SUSTAINED_WINDOWS = 3
ONSET_THRESHOLD_DBFS = (-48, -42, -36)
MAX_ONSET_SPREAD_FRAMES = 6 * ONSET_WINDOW_FRAMES
ONSET_PCM_WINDOW = struct.Struct(f"<{ONSET_WINDOW_FRAMES}h")
MARKER = re.compile(r"PACED_([A-Z_]+) ")
PROOF = re.compile(r"indexed=([0-9]+) verified=([0-9]+) recovery=([0-9]+) covered=([0-9]+)")
ROW_COUNTS = re.compile(r"([0-9]+) PENDING ([0-9]+)")
SHA256 = re.compile(r"[0-9a-f]{64}")
SEQUENCE = re.compile(rf"([1-9][0-9]{{0,3}}) ({SHA256.pattern})")
START_OF_LOG_LINE = re.compile(r"^\[\d{4}-\d\d-\d\dT[^\]]+\]")
OPTIONAL_PASSAGE = {"rowID", "trace", "originalRecordingWording", "earlierDraftEnding",
                    "earlierDraftFragment", "earlierDraftReadings"}
REPLAY_TEST = ("AppTests", "PublicStreamReplayTests", "testPublicContinuousStream")
REVIEW_REPLAY_TEST = ("RetraceTests", *REPLAY_TEST[1:])
PRESENTATION_TEST = ("RetraceTests", "PublicStreamPresentationTests", "testPublicConversationPresentation")
FIXTURE_LIMIT = 16
REPLAY_LIMIT = 8 * 1024 * 1024
WIRE_LIMIT = 64_000
RECOVERY_PATH = re.compile(
    r"audio/[0-9]{4}/[0-9]{2}/[0-9]{2}/batch_([1-9][0-9]{0,18})_(?:microphone|system)_"
    r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}_recovery\.wav"
)
REVIEW_PAGE_LIMIT = 200
REVIEW_COUNT = r"[0-9]{1,6}"
REVIEW_SELECTION = r"eligible|exhausted|scanIncomplete"
REVIEW_READING = "PUBLIC_REVIEW_READING "
REVIEW_EVIDENCE = "PUBLIC_REVIEW_EVIDENCE "
REVIEW_VERIFIED = "PUBLIC_REVIEW_VERIFIED "
REVIEW_FIRST_PAGE = "PUBLIC_REVIEW_FIRST_PAGE "
REVIEW_MARKERS = (REVIEW_READING, REVIEW_EVIDENCE, REVIEW_VERIFIED, "PUBLIC_REVIEW ")
REVIEW_FIRST = re.compile(
    rf"PUBLIC_REVIEW stage=first status=(?P<status>complete|incomplete) "
    rf"pending_before=(?P<pending_before>{REVIEW_COUNT}) pending_after=(?P<pending_after>{REVIEW_COUNT}) "
    rf"recovery_recordings=(?P<recovery_recordings>{REVIEW_COUNT}) "
    rf"small_readings=(?P<small_readings>{REVIEW_COUNT}) small_errors=(?P<small_errors>{REVIEW_COUNT})"
)
REVIEW_SAVED = re.compile(
    rf"PUBLIC_REVIEW stage=(?P<stage>processed|reviewed) first_pass=(?P<first_pass>{REVIEW_COUNT}) "
    rf"quality_checked=(?P<quality_checked>{REVIEW_COUNT}) context_checked=(?P<context_checked>{REVIEW_COUNT}) "
    rf"retained_excerpts=(?P<retained_excerpts>{REVIEW_COUNT})"
)
REVIEW_TURN = re.compile(
    rf"PUBLIC_REVIEW stage=automatic turn=(?P<turn>[1-9][0-9]?) turbo_unprompted=(?P<unprompted>{REVIEW_COUNT}) "
    rf"turbo_contextual=(?P<contextual>{REVIEW_COUNT}) turbo_errors=(?P<errors>{REVIEW_COUNT}) "
    rf"ready=(?P<ready>true|false) quality_remaining=(?P<quality_remaining>{REVIEW_SELECTION}) "
    rf"context_remaining=(?P<context_remaining>{REVIEW_SELECTION})"
)
REVIEW_END = re.compile(r"PUBLIC_REVIEW stage=automatic status=(?P<status>exhausted|deferred|timedOut)")


@dataclass(frozen=True)
class AcousticOnset:
    threshold_starts: tuple[int | None, ...]
    status: str
    bounds: tuple[int, int] | None = None


@dataclass(frozen=True)
class ReferenceClip:
    start: int
    end: int
    words: tuple[str, ...]
    onset: AcousticOnset | None = None


@dataclass(frozen=True)
class PacedReference:
    identity: str
    pcm_sha256: str
    words: list[str]
    totals: dict[str, int]
    clips: dict[str, list[ReferenceClip]]


def estimate_onset(pcm):
    require(len(pcm) % 2 == 0, "pcm_record")
    powers = []
    for offset in range(0, len(pcm) - ONSET_PCM_WINDOW.size + 1, ONSET_PCM_WINDOW.size):
        samples = ONSET_PCM_WINDOW.unpack_from(pcm, offset)
        mean = sum(samples) / ONSET_WINDOW_FRAMES
        powers.append(sum(sample * sample for sample in samples) / ONSET_WINDOW_FRAMES - mean ** 2)

    def first_sustained_frame(dbfs):
        minimum_power = 32768 ** 2 * 10 ** (dbfs / 10)
        run = 0
        for index, power in enumerate(powers):
            run = run + 1 if power >= minimum_power else 0
            if run == ONSET_SUSTAINED_WINDOWS:
                return (index + 1 - run) * ONSET_WINDOW_FRAMES
        return None

    starts = tuple(first_sustained_frame(dbfs) for dbfs in ONSET_THRESHOLD_DBFS)
    detected = [start for start in starts if start is not None]
    if not detected:
        return AcousticOnset(starts, "unavailable_no_sustained_energy")
    if 0 in detected:
        return AcousticOnset(starts, "ambiguous_clip_starts_active")
    first, last = min(detected), max(detected)
    if len(detected) != len(starts) or last - first > MAX_ONSET_SPREAD_FRAMES:
        return AcousticOnset(starts, "ambiguous_threshold_disagreement")
    # The first active window is located on a 20 ms grid. The main
    # uncertainty is the disagreement between thresholds, plus one window.
    return AcousticOnset(starts, "estimated", (first, last + ONSET_WINDOW_FRAMES))


def primary_reference_rows(inventory):
    for name, _, reference_sha, _, frames, word_count, record_sha in load_inventory(inventory):
        reference = read_bounded(inventory.parent / ("decoded-" + Path(name).name), 4096)
        require(hashlib.sha256(reference).hexdigest() == reference_sha, "reference_digest")
        clip_words = tuple(tokens(reference.decode("utf-8")))
        require(len(clip_words) == word_count, "reference_word_count")
        yield frames, clip_words, record_sha


def additional_reference_rows(inventory):
    data = read_bounded(inventory, ADDITIONAL_REFERENCE_SIZE)
    require(len(data) == ADDITIONAL_REFERENCE_SIZE
            and hashlib.sha256(data).hexdigest() == ADDITIONAL_REFERENCE_SHA256, "reference_digest")
    rows = decode_json(data)
    require(isinstance(rows, list) and len(rows) == ADDITIONAL_REFERENCE_CLIPS, "inventory_count")
    seen = set()
    for row in rows:
        require(isinstance(row, list) and len(row) == 3, "reference_row")
        clip_id, transcript, frames = row
        require(isinstance(clip_id, str) and clip_id and clip_id not in seen
                and isinstance(transcript, str) and type(frames) is int and 0 < frames < 2**32, "reference_row")
        seen.add(clip_id)
        clip_words = tuple(tokens(transcript))
        require(bool(clip_words), "reference_word_count")
        yield frames, clip_words, None


def load_reference(inventory, pcm):
    pack = read_bounded(pcm, max(PCM_SIZE, ADDITIONAL_PCM_SIZE))
    pcm_sha256 = hashlib.sha256(pack).hexdigest()
    if (len(pack), pcm_sha256) == (ADDITIONAL_PCM_SIZE, ADDITIONAL_PCM_SHA256):
        identity, expected_words = "vctk-23", ADDITIONAL_REFERENCE_WORDS
        rows = additional_reference_rows(inventory)
    else:
        require((len(pack), pcm_sha256) == (PCM_SIZE, PCM_SHA256), "pcm_digest")
        identity, expected_words = "vctk-24", REFERENCE_WORDS
        rows = primary_reference_rows(inventory)

    words = []
    clips = {spacing: [] for spacing in JOIN_FRAMES}
    offset = 0
    samples = 0
    for index, (frames, clip_words, record_sha) in enumerate(rows):
        words.extend(clip_words)
        end = offset + 4 + 2 * frames
        require(end <= len(pack) and struct.unpack_from("<I", pack, offset)[0] == frames, "pcm_record")
        if record_sha is not None:
            require(hashlib.sha256(pack[offset:end]).hexdigest() == record_sha, "pcm_record")
        onset = estimate_onset(memoryview(pack)[offset + 4:end])
        for spacing, join in JOIN_FRAMES.items():
            start = LEADING_FRAMES + samples + index * join
            clips[spacing].append(ReferenceClip(start, start + frames, clip_words, onset))
        samples += frames
        offset = end
    require(offset == len(pack) and len(words) == expected_words, "reference_coverage")
    totals = {spacing: sequence[-1].end + TRAILING_FRAMES for spacing, sequence in clips.items()}
    return PacedReference(identity, pcm_sha256, words, totals, clips)


def wire_bytes(payload):
    require(0 < len(payload) <= WIRE_LIMIT, "receipt_size")
    return base64.b64decode(payload, validate=True)


def wire(payload):
    return decode_json(wire_bytes(payload))


def fields(obj, required, optional=frozenset()):
    require(isinstance(obj, dict) and required <= obj.keys() <= required | optional, "receipt_fields")
    return obj


def integer(value, *, least=0, most=2**63 - 1):
    require(type(value) is int and least <= value <= most, "receipt_integer")
    return value


def sample_range(value, limit):
    require(isinstance(value, list) and len(value) == 2, "sample_range")
    start = integer(value[0], most=limit)
    return start, integer(value[1], least=start + 1, most=limit)


def non_overlapping(ranges):
    return all(a[1] <= b[0] for a, b in zip(ranges, ranges[1:]))


def word_text(value):
    require(isinstance(value, str) and 0 < len(value.encode("utf-8")) <= 4096
            and bool(tokens(value)), "receipt_text")
    return value


@dataclass(frozen=True)
class Span:
    start: int
    end: int
    text: str

    @classmethod
    def from_wire(cls, value, limit):
        obj = fields(value, {"start", "end", "text"})
        start, end = sample_range([obj["start"], obj["end"]], limit)
        return cls(start, end, word_text(obj["text"]))


class ObservedGrowth:
    def __init__(self):
        self.direct = set()
        self._chains = defaultdict(list)
        self._active = {}

    def observe(self, previous, current):
        by_start = {span.start: span for span in current}
        active = {}
        for old in previous:
            new = by_start.get(old.start)
            if new is None or (new != old and new.end <= old.end):
                continue
            chain = self._active.get(old.start)
            if new.end > old.end:
                self.direct.add((old, new))
                if chain is None:
                    chain = [old]
                    self._chains[old.start].append(chain)
                chain.append(new)
            if chain is not None:
                active[old.start] = chain
        self._active = active

    def connects(self, old, new):
        return old.start == new.start and old.end < new.end and any(
            old in chain and new in chain for chain in self._chains.get(old.start, ())
        )


def reconstruct_live(changes, limit, *, growth=None, observations=None):
    require(2 <= len(changes) <= 2048, "snapshot_count")
    archived = []
    previous = []
    seen = 0
    for index, change in enumerate(changes):
        fields(change, {"seenFrames", "spans"})
        seen = integer(change["seenFrames"], least=seen + 1, most=limit + 10 * RATE)
        spans = change["spans"]
        require(isinstance(spans, list) and len(spans) <= FIXTURE_LIMIT, "snapshot_spans")
        require(bool(spans) == (index > 0), "snapshot_baseline")
        current = [Span.from_wire(span, min(limit, seen)) for span in spans]
        require(non_overlapping([(span.start, span.end) for span in current]), "snapshot_overlap")
        if index > 1:
            require(current != previous, "snapshot_order")
            if growth is not None:
                growth.observe(previous, current)
            archived.extend(span for span in previous if span.end <= current[0].start)
        if archived:
            require(archived[-1].end <= current[0].start, "evicted_span_overlap")
        if observations is not None:
            observations.append((seen, current))
        previous = current
    return archived + previous, previous


def occurrences(words, phrase):
    size = len(phrase)
    return sum(words[index:index + size] == phrase for index in range(len(words) - size + 1))


@dataclass(frozen=True)
class OpeningMatch:
    seen: int
    span: Span
    earlier_repeated_at: int | None
    earliest_input_end: int


def opening_observation(clip, opening, updates):
    earlier_match_end = 0
    left_carry_end = clip.start
    right_carry_start = clip.end
    boundary_match = False
    earlier_repeated_at = None
    earliest_input_end = clip.end
    for seen, span, words in updates:
        if span.start >= clip.end:
            continue
        count = occurrences(words, opening)
        if not count:
            continue
        if span.end <= clip.start:
            earlier_match_end = max(earlier_match_end, span.end)
            continue
        if span.start < clip.start or span.end > clip.end:
            boundary_match = boundary_match or span.start >= earlier_match_end
            # A later range cut from this input cannot establish where the
            # already-observed wording came from.
            if span.start < clip.start:
                left_carry_end = max(left_carry_end, span.end)
            if span.end > clip.end:
                right_carry_start = min(right_carry_start, span.start)
            continue
        if left_carry_end <= span.start and span.end <= right_carry_start:
            # A late poll can include a duplicate produced entirely from
            # pre-onset sound. A longer rewrite must not turn it into a hit.
            earliest_input_end = min(earliest_input_end, span.end)
            if count == 1:
                return OpeningMatch(seen, span, earlier_repeated_at, earliest_input_end), boundary_match
            if earlier_repeated_at is None:
                earlier_repeated_at = seen
    return None, boundary_match


def timing_summary(results, total):
    observed = sorted(match.seen - clip.start for clip, (match, _) in results if match is not None)
    ambiguous = sum(match is None and boundary_match for _, (match, boundary_match) in results)
    under_two = sum(frames < 2 * RATE for frames in observed)
    return {
        "eligible_clips": len(results),
        "ineligible_clips": total - len(results),
        "matched_clips": len(observed),
        "boundary_ambiguous_only_clips": ambiguous,
        "missed_eligible_clips": len(results) - len(observed) - ambiguous,
        "matched_fraction_of_eligible_clips": len(observed) / len(results) if results else None,
        "matched_fraction_of_all_clips": len(observed) / total,
        "matched_seconds_p50_nearest_rank": observed[math.ceil(0.5 * len(observed)) - 1] / RATE if observed else None,
        "matched_seconds_p95_nearest_rank": observed[math.ceil(0.95 * len(observed)) - 1] / RATE if observed else None,
        "under_2_seconds_clips": under_two,
        "under_2_seconds_fraction_of_eligible_clips": under_two / len(results) if results else None,
        "under_2_seconds_fraction_of_all_clips": under_two / total,
    }


def first_span_updates(observations):
    observed = set()
    for seen, spans in observations:
        for span in spans:
            if span not in observed:
                observed.add(span)
                yield seen, span, tuple(tokens(span.text))


def preview_openings(clips, observations):
    updates = list(first_span_updates(observations))
    openings = []
    reference = tuple(word for clip in clips for word in clip.words)
    for clip in clips:
        word, phrase = None, None
        opening_word = clip.words[:1]
        if opening_word and occurrences(clip.words, opening_word) == 1:
            word = opening_observation(clip, opening_word, updates)
        opening_phrase = clip.words[:OPENING_PHRASE_WORDS]
        if (len(opening_phrase) == OPENING_PHRASE_WORDS
                and occurrences(reference, opening_phrase) == 1):
            phrase = opening_observation(clip, opening_phrase, updates)
        openings.append((clip, {"opening_word_match": word, "unique_opening_phrase": phrase}))
    return openings


def preview_timing(openings):
    total = len(openings)
    return {
        "basis": "controller_poll_elapsed_from_public_clip_boundary",
        "reference_clips": total,
        "opening_phrase_words": OPENING_PHRASE_WORDS,
        **{
            key: timing_summary(
                [(clip, results[key]) for clip, results in openings if results[key] is not None], total
            )
            for key in ("opening_word_match", "unique_opening_phrase")
        },
    }


def onset_latency(clip, observation):
    if observation is None:
        return "ineligible", None
    match, boundary = observation
    if match is None:
        return ("boundary_ambiguous" if boundary else "missed"), None
    # Earlier polls carry raw spans. A wholly wrapped span can be an excluded
    # sound cue in Conversation, so do not time it as a displayed match.
    text = match.span.text.strip()
    if text[:1] + text[-1:] in {"[]", "()", "**"}:
        return "presentation_uncertain", None
    if clip.onset is None or clip.onset.bounds is None:
        return "onset_unresolved", None
    first, last = (clip.start + frame for frame in clip.onset.bounds)
    first_wording_poll = match.earlier_repeated_at if match.earlier_repeated_at is not None else match.seen
    if first_wording_poll <= first:
        return "pre_existing", None
    if match.earliest_input_end <= first:
        return "pre_onset_input", None
    if first_wording_poll <= last or match.earliest_input_end <= last:
        return "onset_overlap", None
    return "provisional_match", ((match.seen - last) / RATE, (match.seen - first) / RATE)


def onset_timing(openings):
    criteria = ("opening_word_match", "unique_opening_phrase")
    clips = []
    for index, (clip, results) in enumerate(openings, 1):
        onset = clip.onset
        row = {
            "clip_index": index,
            "onset_status": onset.status if onset else "unavailable_pcm",
            "onset_seconds_by_threshold": [
                value / RATE if value is not None else None for value in onset.threshold_starts
            ] if onset else None,
            "estimated_onset_band_seconds": [value / RATE for value in onset.bounds] if onset and onset.bounds else None,
        }
        for key in criteria:
            status, band = onset_latency(clip, results[key])
            row[key] = {"status": status, "modelled_poll_latency_band_seconds": band}
        clips.append(row)

    report = {
        "basis": "modelled_live_wording_at_controller_poll_from_estimated_acoustic_onset",
        "onset_threshold_dbfs": ONSET_THRESHOLD_DBFS,
        "analysis_window_ms": ONSET_WINDOW_FRAMES * 1000 // RATE,
        "minimum_sustained_ms": ONSET_WINDOW_FRAMES * ONSET_SUSTAINED_WINDOWS * 1000 // RATE,
        "max_threshold_spread_ms": MAX_ONSET_SPREAD_FRAMES * 1000 // RATE,
        "clips": clips,
    }
    for key in criteria:
        bands = [row[key]["modelled_poll_latency_band_seconds"] for row in clips
                 if row[key]["status"] == "provisional_match"]
        endpoints = [sorted(values) for values in zip(*bands)]
        report[key] = {"clip_status_counts": dict(Counter(row[key]["status"] for row in clips))}
        for label, quantile in (("p50", 0.5), ("p95", 0.95)):
            rank = math.ceil(quantile * len(bands)) - 1
            report[key][f"provisional_seconds_{label}_nearest_rank_band"] = (
                [values[rank] for values in endpoints] if bands else None
            )
    return report


def first_text_observation(clip, updates):
    bounds = clip.onset.bounds if clip.onset else None
    pre_onset_carry_end = clip.start
    touching = (update for update in updates if update[1].start < clip.end and update[1].end > clip.start)
    for seen, changes in groupby(touching, key=lambda update: update[0]):
        if bounds is None:
            return "onset_unresolved", None
        first, last = (clip.start + frame for frame in bounds)
        candidates = []
        for update in changes:
            _, span, _ = update
            # Prior-clip input that was already observed before this clip's
            # earliest onset cannot carry this clip's speech. Retain its
            # range so a cropped or extended copy cannot earn timing.
            if span.start < clip.start and span.end <= first and seen <= first:
                pre_onset_carry_end = max(pre_onset_carry_end, span.end)
            else:
                candidates.append(update)
        if not candidates:
            continue
        if any(span.start < clip.start or span.end > clip.end for _, span, _ in candidates):
            return "boundary_ambiguous", None
        if len(candidates) != 1:
            return "simultaneous_ambiguous", None
        update = candidates[0]
        _, span, _ = update
        text = span.text.strip()
        if text[:1] + text[-1:] in {"[]", "()", "**"}:
            return "wrapped_text", None
        if seen <= first:
            return "pre_existing", None
        if span.end <= first:
            return "pre_onset_input", None
        if seen <= last or span.end <= last:
            return "onset_overlap", None
        if span.start < pre_onset_carry_end:
            return "overlapping_pre_onset_input", None
        return "provisional_text", update
    return ("pre_onset_carry_only" if pre_onset_carry_end > clip.start else "missed"), None


def continuous_span(observations, first_seen, first_span, match):
    end = first_span.end
    for seen, spans in observations:
        if seen <= first_seen:
            continue
        current = next((span for span in spans if span.start == first_span.start), None)
        if current is None or current.end < end:
            return False
        if seen == match.seen:
            return current == match.span
        end = current.end
    return False


def first_text_opening_relation(clip, observed, opening, wanted, observations):
    if observed is None:
        return "first_text_unresolved"
    seen, span, words = observed
    status, _ = onset_latency(clip, opening)
    if status == "ineligible":
        return "opening_ineligible"
    if status == "missed" and not occurrences(words, wanted):
        return "earlier_without_opening_match"
    if status != "provisional_match":
        return "opening_timing_unresolved"
    match, _ = opening
    if match.seen == seen and match.span == span:
        return "same_poll"
    if match.seen <= seen or occurrences(words, wanted):
        return "opening_timing_unresolved"
    if match.span.start == span.start:
        if not continuous_span(observations, seen, span, match):
            return "opening_timing_unresolved"
        removed = Counter(words) - Counter(tokens(match.span.text))
        return "earlier_then_rewritten_match" if removed else "earlier_then_matched"
    if match.span.start >= span.end:
        return "earlier_then_matched"
    return "opening_timing_unresolved"


def first_text_timing(openings, observations):
    updates = list(first_span_updates(observations))
    clips, bands = [], []
    criteria = (("opening_word_match", 1), ("unique_opening_phrase", OPENING_PHRASE_WORDS))
    for index, (clip, results) in enumerate(openings, 1):
        status, observed = first_text_observation(clip, updates)
        band = None
        if observed is not None:
            seen, _, _ = observed
            first, last = clip.onset.bounds
            band = ((seen - clip.start - last) / RATE, (seen - clip.start - first) / RATE)
            bands.append(band)
        clips.append({
            "clip_index": index,
            "status": status,
            "modelled_poll_latency_band_seconds": band,
            **{key: first_text_opening_relation(clip, observed, results[key], clip.words[:length], observations)
               for key, length in criteria},
        })

    report = {
        "basis": "first_attributable_lexical_span_at_controller_poll_from_estimated_acoustic_onset",
        "reference_clips": len(clips),
        "clip_status_counts": dict(Counter(row["status"] for row in clips)),
        "clips": clips,
        **{key: {"clip_relation_counts": dict(Counter(row[key] for row in clips))} for key, _ in criteria},
    }
    endpoints = [sorted(values) for values in zip(*bands)]
    for label, quantile in (("p50", 0.5), ("p95", 0.95)):
        rank = math.ceil(quantile * len(bands)) - 1
        report[f"provisional_seconds_{label}_nearest_rank_band"] = (
            [values[rank] for values in endpoints] if bands else None
        )
    return report


def is_first_page_receipt(line):
    return REVIEW_FIRST_PAGE.rstrip() in line and not line.startswith(REVIEW_MARKERS)


def replay_records(log):
    records = defaultdict(list)
    positions = defaultdict(list)
    allowed = {"PUBLIC", "SAVED", "PRESENTATION_INPUT", "METRICS", "DELAY_NS", "ROWS", "PROOF"}
    allowed.add("SEQUENCE")
    metrics_prefix = None
    for index, line in enumerate(log.decode("utf-8").splitlines()):
        stripped = line.lstrip()
        require(not re.search(r"\*\* TEST FAILED|^Test (?:Suite|Case) .* (?:failed|skipped)\b", stripped),
                "test_failure")
        if stripped.startswith("Executed "):
            require(re.match(r"Executed 1 test, with 0 failures \(0 unexpected\)", stripped) is not None,
                    "test_failure")
        if stripped.startswith("RETRACE_XCTEST_EXIT"):
            require(stripped == "RETRACE_XCTEST_EXIT status=0", "test_failure")
        if metrics_prefix is not None and not line.startswith(("PACED_PUBLIC ", "PACED_SEQUENCE ")):
            require("PACED_" not in line and "PUBLIC_REVIEW" not in line, "replay_marker")
            restored = metrics_prefix + line
            require(isinstance(decode_json(restored.encode("utf-8")), dict), "replay_metrics")
            records["METRICS"].append(restored)
            metrics_prefix = None
            continue
        if is_first_page_receipt(line):
            require("PACED_" not in line, "review_marker")
            records["REVIEW"].append(line)
            continue
        if "PUBLIC_REVIEW" in line:
            require(line.startswith(REVIEW_MARKERS) and "PACED_" not in line,
                    "review_marker")
            records["REVIEW"].append(line)
            positions["REVIEW"].append(index)
            continue
        if "PACED_" not in line:
            continue
        matches = list(MARKER.finditer(line))
        require(bool(matches) and len(matches) <= 2, "replay_marker")
        match = matches[-1]
        spliced_metrics = len(matches) == 2
        if spliced_metrics:
            prefix = matches[0]
            require(prefix.start() == 0 and prefix[1] == "METRICS" and match[1] == "PUBLIC"
                    and not records["METRICS"] and not records["PUBLIC"], "replay_marker")
            metrics_prefix = line[prefix.end():match.start()]
        label = match[1]
        # The replay writes its snapshot block directly to stdout. In a combined
        # capture its first line can share a timestamped prefix or split the
        # metrics JSON, whose remaining bytes follow the entire snapshot block.
        require(label in allowed and (match.start() == 0 or spliced_metrics or
                (label == "PUBLIC" and not records["PUBLIC"] and START_OF_LOG_LINE.match(line))),
                "replay_marker")
        records[label].append(line[match.end():])
        positions[label].append(index)
    require(metrics_prefix is None, "replay_metrics")
    require(all(len(records[label]) == 1 for label in allowed - {"PUBLIC", "SAVED", "SEQUENCE"}),
            "replay_receipt_count")
    require(bool(records["PUBLIC"]) and bool(records["SAVED"]), "replay_receipt_count")
    if positions["SEQUENCE"]:
        require(positions["SEQUENCE"] == [positions["PUBLIC"][-1] + 1]
                and positions["SEQUENCE"][0] < positions["ROWS"][0], "sequence_receipt_order")
    require(positions["PUBLIC"][-1] < positions["ROWS"][0] < positions["SAVED"][0]
            <= positions["SAVED"][-1] < positions["PROOF"][0] < positions["PRESENTATION_INPUT"][0],
            "replay_receipt_order")
    if positions["REVIEW"]:
        require(positions["PRESENTATION_INPUT"][0] < positions["REVIEW"][0], "review_receipt_order")
    return records


@dataclass(frozen=True)
class DraftWindow:
    start: int
    grant: int
    words: tuple[str, ...]
    end: int | None = None
    raw: str | None = None


@dataclass(frozen=True)
class ExcerptLink:
    last_input: int
    extends_input: int | None = None


@dataclass(frozen=True)
class SavedRow:
    text: str
    windows: tuple[DraftWindow, ...] = ()
    file_range: tuple[int, int] | None = None
    link: ExcerptLink | None = None
    path: str | None = None
    pcm_excerpt_eligible: bool = False


def draft_windows(text, ranges, lengths, grant):
    data = text.encode("utf-8")
    offset = 0
    output = []
    for index, ((start, stop), length) in enumerate(zip(ranges, lengths)):
        end = offset + integer(length, least=1, most=4096)
        require(end <= len(data), "excerpt_text_lengths")
        fragment = word_text(data[offset:end].decode("utf-8"))
        output.append(DraftWindow(start, grant, tuple(fragment.split()), stop, fragment))
        offset = end
        if index + 1 < len(ranges):
            require(data[offset:offset + 1] == b" ", "excerpt_text_lengths")
            offset += 1
    require(offset == len(data), "excerpt_text_lengths")
    return tuple(output)


def is_conversation_path(path):
    if not isinstance(path, str) or not path.startswith("audio/") or len(path.encode()) > 1024:
        return False
    if "\0" in path or "\\" in path or any(part in ("", ".", "..") for part in path.split("/")):
        return False
    if path.endswith(".m4a"):
        return True
    recovery = RECOVERY_PATH.fullmatch(path) if len(path.encode()) <= 160 else None
    return recovery is not None and int(recovery[1]) <= 2**63 - 1


def pcm_excerpt_eligible(row):
    # The public Swift handoff fixes pass 1, the microphone source, nil batch
    # and session metadata, and a raw audio variant. Check the fields it carries.
    flags = row.get("qualityFlags")
    if not isinstance(flags, str) or not is_conversation_path(row["path"]):
        return False
    markers = flags.split(",")
    return ("local_spelling_v1" not in markers
            and (flags == "windowed_recording_excerpt_v1" or "windowed_excerpt_without_full_text_v1" in markers)
            and all(type(row[key]) in (int, float) and -sys.float_info.max <= row[key] <= sys.float_info.max
                    for key in ("startTime", "endTime", "createdAt"))
            and row["startTime"] <= row["endTime"])


def validate_recordings(rows, saved, limit, *, legacy_unlinked=False):
    require(isinstance(rows, list) and 1 <= len(rows) <= FIXTURE_LIMIT, "recording_count")
    recordings = []
    cleaned = {}
    saved_rows = {}
    clock = None
    input_aliases = set()
    for row in rows:
        fields(row, {"id", "text", "startTime", "endTime", "createdAt", "path", "status", "original"},
               {"excerpt", "qualityFlags"})
        row_id = integer(row["id"], least=1)
        require(row_id not in saved_rows and row["status"] == "pending", "recording_identity")
        original = fields(row["original"],
                          {"recordingGeneration", "continuityID", "startSample", "sampleCount",
                           "sampleRate", "approximateOrigin"})
        origin = [original[k] for k in ("recordingGeneration", "continuityID", "approximateOrigin")]
        require(original["sampleRate"] == RATE and (clock is None or origin == clock), "recording_clock")
        clock = origin
        lo = integer(original["startSample"], most=limit - 1)
        hi = lo + integer(original["sampleCount"], least=1, most=limit - lo)
        excerpt = row.get("excerpt")
        require(isinstance(row["text"], str), "receipt_text")
        saved_rows[row_id] = SavedRow(row["text"])
        windows = []
        if excerpt is None:
            require(not row["text"].strip(), "missing_excerpt")
        else:
            fields(excerpt, {"samples", "windows", "lengths", "grant"}, {"link"})
            grant = integer(excerpt["grant"])
            link = None
            if "link" in excerpt:
                require(not legacy_unlinked, "excerpt_link_unbound")
                aliases = fields(excerpt["link"], {"lastInput"}, {"extendsInput"})
                last = integer(aliases["lastInput"], most=2 * FIXTURE_LIMIT - 1)
                extends = (integer(aliases["extendsInput"], most=2 * FIXTURE_LIMIT - 1)
                           if "extendsInput" in aliases else None)
                require(last != extends, "excerpt_link_aliases")
                input_aliases.add(last)
                if extends is not None:
                    input_aliases.add(extends)
                link = ExcerptLink(last, extends)
            text = word_text(row["text"])
            start, end = sample_range(excerpt["samples"], hi)
            windows = excerpt["windows"]
            lengths = excerpt["lengths"]
            require(isinstance(windows, list) and 0 < len(windows) <= FIXTURE_LIMIT
                    and isinstance(lengths, list) and len(lengths) == len(windows), "excerpt_windows")
            ranges = [sample_range(window, end) for window in windows]
            require(lo <= start == ranges[0][0] and ranges[-1][1] == end
                    and non_overlapping(ranges), "excerpt_coverage")
            saved_rows[row_id] = SavedRow(text, draft_windows(text, ranges, lengths, grant), (lo, hi),
                                         link, row["path"], pcm_excerpt_eligible(row))
            cleaned[row_id] = Span(start, end, text)
        recordings.append({"rowID": row_id, "fileSamples": [lo, hi], "recognisedWindows": windows})
    require(input_aliases == set(range(len(input_aliases))), "excerpt_link_aliases")
    recordings.sort(key=lambda row: row["fileSamples"][0])
    covered = 0
    for row in recordings:
        lo, hi = row["fileSamples"]
        require(lo <= covered < hi, "recording_coverage")
        covered = hi
    require(covered == limit and list(saved) == [cleaned[row["rowID"]] for row in recordings
            if row["rowID"] in cleaned], "saved_receipt_mismatch")
    return recordings, saved_rows, clock


def validate_preview(preview, final, clock, limit):
    require(isinstance(preview, list) and len(preview) == len(final), "preview_count")
    by_trace = {}
    for item, span in zip(preview, final):
        fields(item, {"span", "source", "final"}, {"trace", "tap", "grant"})
        require(span == Span.from_wire(item["span"], limit) and type(item["final"]) is bool,
                "preview_snapshot_mismatch")
        source = fields(item["source"],
                        {"recordingGeneration", "continuityID", "startSample", "sampleCount",
                         "sampleRate", "approximateOrigin"})
        origin = [source[k] for k in ("recordingGeneration", "continuityID", "approximateOrigin")]
        require(source["sampleRate"] == RATE and origin == clock, "preview_clock")
        if "trace" in item:
            trace = item["trace"]
            require(isinstance(trace, str) and trace not in by_trace, "preview_trace")
            by_trace[trace] = span.text
    return by_trace


def equivalent_words(words):
    # Mirror the reader's comparison of a growing input. Keep minus signs,
    # percentages and spelling intact, and ignore closing prose marks.
    return tuple((word.rstrip(".,;:?!…") or word).lower() for word in words)


def omitted_fragment_proven(saved_rows, row_id, start, end, *, earlier_ending):
    windows = saved_rows[row_id].windows
    others = [window for other_id, other in saved_rows.items() if other_id != row_id
              for window in other.windows]
    offset = 0
    for window in windows:
        lo = max(0, start - offset)
        hi = min(len(window.words), end - offset)
        if lo < hi:
            omitted = equivalent_words(window.words[lo:hi])
            allow_old_end = earlier_ending and offset + hi == end and len(omitted) > 1
            eligible = [equivalent_words(other.words[lo:hi]) for other in others
                        if other.start == window.start and other.grant == window.grant
                        and len(other.words) >= hi]
            if not any(candidate == omitted or (allow_old_end and candidate[:-1] == omitted[:-1])
                       for candidate in eligible):
                return False
        offset += len(window.words)
    return end <= offset


def unique_shared_word_run(old_words, new_words, *, old_raw, new_raw):
    if not (3 <= len(old_words) <= 32 and 3 <= len(new_words) <= 32):
        return False
    if new_words[:len(old_words)] == old_words:
        return False
    longest, matches = (), 0
    lengths = [0] * (len(new_words) + 1)
    for index, old in enumerate(old_words, 1):
        previous = lengths
        lengths = [0] * (len(new_words) + 1)
        for column, new in enumerate(new_words, 1):
            if old != new:
                continue
            length = lengths[column] = previous[column - 1] + 1
            if length > len(longest):
                longest, matches = old_words[index - length:index], 1
            elif length == len(longest):
                matches += 1
    if matches != 1:
        return False
    if len(longest) >= 3:
        return any(len(word) >= 5 and word.isalpha() for word in longest)
    return len(longest) == 2 and revised_short_opening(old_words, new_words, old_raw, new_raw)


# Match ConversationRecordingOverlap.protectedDraftWords and protectedOpeningWords.
PROTECTED_OPENING_WORDS = frozenset("""
    no not never neither nor without cannot none nothing nobody nowhere hardly
    dont doesnt didnt cant couldnt wont wouldnt shouldnt isnt arent wasnt werent
    hasnt havent hadnt mustnt
    zero one two three four five six seven eight nine ten eleven twelve
    thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty thirty forty
    fifty sixty seventy eighty ninety hundred thousand million billion trillion
    first second third fourth fifth sixth seventh eighth ninth tenth half quarter
    minus negative plus percent percentage dollar dollars cents pound pounds euros
    euro yen rupee rupees usd aud cad nzd eur gbp jpy inr
    accept allow approve arm authorise authorize block cancel charge close decline
    delete deny disable disarm enable erase execute grant halt hold kill lock
    open pause pay publish reject release remove reset resume revoke send shut
    start stop submit transfer unlock upload withdraw
    above after ahead away back backward backwards before behind below beneath
    beside bottom down east eastern forward forwards front inside left lower
    north northern out outside over right south southern top under up upper
    west western within northeast northeastern northwest northwestern
    southeast southeastern southwest southwestern eastbound northbound southbound westbound
    can could may might must ought shall should will would
""".split())

WEAK_SENTENCE_ANCHORS = frozenset("""
    and are but for from had has have her him his its our she that the their them
    then there these they this those was were when where which who with you your
""".split())

PROTECTED_GROWING_SENTENCE_WORDS = PROTECTED_OPENING_WORDS | frozenset("paid sent sold bought spent lost won".split())


def revised_short_opening(old, new, old_raw, new_raw):
    if not (
        len(old) == 4 and len(new) >= 6 and old[2:] == new[2:4]
        and re.fullmatch(r"[a-z]+", old[2]) and re.fullmatch(r"[a-z]{5,}[.]", old[3])
        and old[0].lower() != new[0] and old[1] != new[1]
        and re.fullmatch(r"[A-Za-z][a-z]*", old[0]) and re.fullmatch(r"[a-z]+", old[1])
        and re.fullmatch(r"[a-z]+", new[0]) and re.fullmatch(r"[a-z]+", new[1])
        and re.fullmatch(r"[A-Z][a-z]*", new[4]) and re.fullmatch(r"[A-Za-z][a-z]*[.,;:?!]?", new[5])
        and occurrences(equivalent_words(new), equivalent_words(old[2:])) == 1
        and not any("\x1c" <= char <= "\x1f" for char in old_raw + new_raw)
    ):
        return False
    return all(
        not protected_opening_word(earlier) and not protected_opening_word(later)
        and similar_opening_words(earlier, later)
        for earlier, later in zip((word.lower() for word in old[:2]), new[:2])
    )


def protected_opening_word(word, *, protected=PROTECTED_OPENING_WORDS):
    if word in protected:
        return True
    for suffix in ("s", "es", "d", "ed", "ing", "ies", "ied", "ward", "wards"):
        if not word.endswith(suffix):
            continue
        stem = word[:-len(suffix)]
        if stem in protected:
            return True
        if suffix in ("ies", "ied") and stem + "y" in protected:
            return True
        if suffix in ("ed", "ing"):
            if stem + "e" in protected:
                return True
            if stem[-1:] == stem[-2:-1] and stem[:-1] in protected:
                return True
    return False


def similar_opening_words(old, new):
    if not (4 <= len(old) <= 12 and 4 <= len(new) <= 12 and (old[:2] == new[:2] or old[-2:] == new[-2:])):
        return False
    longest = [0] * (len(new) + 1)
    for letter in old:
        diagonal = 0
        for index, other in enumerate(new):
            above = longest[index + 1]
            longest[index + 1] = diagonal + 1 if letter == other else max(above, longest[index])
            diagonal = above
    kept = longest[-1]
    return kept >= 3 and kept * 2 >= max(len(old), len(new)) and len(old) + len(new) - kept * 2 <= 5


def short_same_position_edit(old, new):
    return (abs(len(old) - len(new)) <= 1
            and ((len(old) >= 2 and old[:2] == new[:2])
                 or (len(old) <= 3 and len(new) <= 3 and (old[0] == new[0] or old[-1] == new[-1]))))


def nonfinal_sentence_edit(old, new):
    if len(old) == len(new):
        return len(old) <= 3 and sum(before != after for before, after in zip(old, new)) == 1
    return old[:-1] == new or new[:-1] == old


def revised_growing_sentence(old, new):
    duration = old.end - old.start
    if not (0 < duration <= 24_000 and new.end - new.start >= 2 * duration
            and re.fullmatch(r"[A-Za-z][a-z]*,?(?: [a-z]+){5,9}\.", old.raw)):
        return False
    old_parts = old.raw.split(" ")
    new_parts = new.raw.split(" ")
    if not (len(old_parts) + 2 <= len(new_parts) <= 32 and old_parts[0] == new_parts[0]
            and all(re.fullmatch(r"[a-z]+", word) for word in new_parts[1:len(old_parts)])):
        return False
    for previous, word in zip(new_parts[len(old_parts) - 1:], new_parts[len(old_parts):]):
        pattern = r"[A-Z][a-z]*[.?!]?" if previous.endswith((".", "?", "!")) else r"[a-z]+[.?!]?"
        if not re.fullmatch(pattern, word):
            return False

    earlier = equivalent_words(old_parts)
    later = equivalent_words(new_parts)
    opening = later[:len(earlier)]
    if len(earlier[0]) < 4 or any(
        protected_opening_word(word, protected=PROTECTED_GROWING_SENTENCE_WORDS) for word in earlier + opening
    ):
        return False
    matches = [before for before, after in zip(earlier, opening) if before == after]
    anchors = [word for word in matches if len(word) >= 3]
    changes = [(index, before, after) for index, (before, after) in enumerate(zip(earlier, opening))
               if before != after]
    return (any(word not in WEAK_SENTENCE_ANCHORS for word in anchors[1:])
            and 2 * len(matches) >= len(earlier)
            and all(earlier.count(word) == later.count(word) == 1 for word in anchors)
            and 2 <= len(changes) <= 3 and changes[0][0] < 4
            and all(short_same_position_edit(before, after) if index == len(earlier) - 1
                    else nonfinal_sentence_edit(before, after) for index, before, after in changes))


def verify_pcm_prefix_growth(row, old, peer, new, saved_rows, growth):
    require(row.pcm_excerpt_eligible and peer.pcm_excerpt_eligible, "draft_growth_excerpt_eligibility")
    require(row.link is not None and peer.link is not None, "draft_growth_excerpt_link")
    alias = row.link.last_input
    links = [source.link for source in saved_rows.values() if source.link is not None]
    require(alias == peer.link.extends_input
            and sum(link.last_input == alias for link in links) == 1
            and sum(link.extends_input == alias for link in links) == 1, "draft_growth_excerpt_link")
    require(peer.file_range and peer.windows[0] == new and old.grant == new.grant
            and isinstance(row.path, str) and isinstance(peer.path, str) and row.path != peer.path
            and old.end and new.end and new.raw
            and row.file_range[0] < peer.file_range[0] <= old.start < old.end < new.end <= peer.file_range[1]
            and old.end <= row.file_range[1] < peer.file_range[1]
            and row.file_range[1] - peer.file_range[0] == 5 * RATE and new.end - old.start <= 5 * RATE,
            "draft_growth_range")
    require(growth is not None and growth.connects(Span(old.start, old.end, old.raw), Span(new.start, new.end, new.raw)),
            "draft_growth_not_observed")
    earlier_words, later_words = equivalent_words(old.words), equivalent_words(new.words)
    unchanged_prefix = later_words[:len(earlier_words)] == earlier_words and occurrences(later_words, earlier_words) == 1
    require(len(old.raw.encode()) <= 256 and len(new.raw.encode()) <= 512
            and not unchanged_prefix
            and (unique_shared_word_run(old.words, new.words, old_raw=old.raw, new_raw=new.raw)
                 or revised_growing_sentence(old, new)),
            "draft_growth_changed_words")


def disclosed_growth(row_id, saved_rows, fragment, readings, growth):
    row = saved_rows[row_id]
    require(row.file_range and len(row.windows) > 1, "draft_growth_source")
    old = row.windows[-1]
    require(old.raw == fragment and row.text.endswith(" " + fragment), "draft_growth_disclosure")
    peers = [(key, window) for key, item in saved_rows.items() if key != row_id
             for window in item.windows if window.start == old.start]
    require(len(peers) == 1, "draft_growth_ambiguous")
    peer_id, new = peers[0]
    peer = saved_rows[peer_id]
    if readings == [fragment]:
        verify_pcm_prefix_growth(row, old, peer, new, saved_rows, growth)
        return peer_id, new.raw, True
    require(peer.file_range and peer.windows[0] == new and old.grant == new.grant
            and old.end and new.end and new.raw and len(old.words) < len(new.words)
            and row.file_range[0] < peer.file_range[0] <= old.start < old.end < new.end
            <= row.file_range[1] < peer.file_range[1] and new.end - old.end <= RATE,
            "draft_growth_range")
    require(growth is not None and (Span(old.start, old.end, old.raw), Span(new.start, new.end, new.raw)) in growth.direct,
            "draft_growth_not_observed")
    old_words, new_words = equivalent_words(old.words), equivalent_words(new.words)
    matched = sum(before == after for before, after in zip(old_words, new_words))
    require(len(old_words) >= 8 and old_words[:4] == new_words[:4] and matched >= 7
            and (matched + 1) * 10 >= len(old_words) * 7, "draft_growth_changed_words")
    fields_in_text = list(re.finditer(r"\S+", fragment))
    expected = []
    start = None
    for index in range(len(old_words) + 1):
        if index < len(old_words) and old_words[index] != new_words[index]:
            if start is None:
                start = index
        elif start is not None:
            expected.append(fragment[fields_in_text[start].start():fields_in_text[index - 1].end()])
            start = None
    require(1 <= len(expected) <= 2 and readings == expected, "draft_growth_hidden_difference")
    return peer_id, new.raw, False


def validate_saved_passage(passage, text, row_id, saved_rows, *, legacy_unlinked):
    require(row_id is not None, "passage_saved_text")
    original = saved_rows[row_id].text.strip()
    if "originalRecordingWording" not in passage:
        require(text == original and "earlierDraftEnding" not in passage
                and "earlierDraftFragment" not in passage, "passage_saved_text")
        return 0
    require(passage["originalRecordingWording"] == original, "passage_saved_text")
    original_words, visible = original.split(), text.split()
    earlier_ending = "earlierDraftEnding" in passage
    if earlier_ending:
        require(passage["earlierDraftEnding"] == original_words[-1], "earlier_draft_ending")
    trims = [(start, start + len(visible)) for start in range(len(original_words) - len(visible) + 1)
             if original_words[start:start + len(visible)] == visible]
    require(bool(trims), "passage_fabricated_wording")
    for lo, hi in trims:
        if earlier_ending and hi == len(original_words):
            continue
        prefix_proven = omitted_fragment_proven(saved_rows, row_id, 0, lo, earlier_ending=False)
        if not prefix_proven:
            continue
        raw_end = len(original_words)
        if "earlierDraftFragment" in passage:
            if not legacy_unlinked and not earlier_ending and hi == raw_end - len(saved_rows[row_id].windows[-1].words):
                return 0  # The entire tail and its displayed successor were checked separately.
            continue
        if omitted_fragment_proven(saved_rows, row_id, hi, raw_end, earlier_ending=earlier_ending):
            return 0
        if legacy_unlinked and not earlier_ending and omitted_fragment_proven(
                saved_rows, row_id, hi, raw_end, earlier_ending=True):
            # Legacy projections can hide the earlier final word of a proven
            # shared input. Preserve the original score and count the omission.
            return 1
    raise InputError("passage_unproven_trim")


@dataclass(frozen=True)
class ProjectedReading:
    texts: list[str]
    earlier_endings: int
    hidden_endings: int
    disclosed_fragments: int = 0
    pcm_prefix_fragments: int = 0


def passage_texts(passages, saved_rows, preview, *, live_allowed, legacy_unlinked=False, growth=None):
    require(isinstance(passages, list) and 0 < len(passages) <= 2 * FIXTURE_LIMIT, "passage_count")
    result = []
    seen_rows = set()
    seen_live_traces = set()
    earlier_endings = 0
    hidden_endings = 0
    pcm_prefix_fragments = 0
    successors = []
    primary = {}
    for passage in passages:
        fields(passage, {"live", "text", "alternatives"}, OPTIONAL_PASSAGE)
        require(("earlierDraftReadings" in passage) == ("earlierDraftFragment" in passage),
                "draft_growth_hidden_difference")
        text = word_text(passage["text"])
        row_id = passage.get("rowID")
        live = passage["live"]
        require(type(live) is bool and (live_allowed or not live), "passage_source")
        if row_id is not None:
            row_id = integer(row_id, least=1)
            require(row_id in saved_rows and row_id not in seen_rows and bool(saved_rows[row_id].text.strip()),
                    "passage_recording")
            seen_rows.add(row_id)
        if live:
            trace = passage.get("trace")
            require(isinstance(trace, str) and trace in preview and trace not in seen_live_traces
                    and preview[trace].strip() == text and "earlierDraftEnding" not in passage
                    and "earlierDraftFragment" not in passage,
                    "passage_preview")
            seen_live_traces.add(trace)
        else:
            if "earlierDraftFragment" in passage:
                require(row_id is not None and not legacy_unlinked and "earlierDraftEnding" not in passage,
                        "draft_growth_source")
                fragment = word_text(passage["earlierDraftFragment"])
                peer_id, continuation, pcm_prefix = disclosed_growth(
                    row_id, saved_rows, fragment, passage["earlierDraftReadings"], growth)
                pcm_prefix_fragments += pcm_prefix
                successors.append((row_id, peer_id, continuation))
            require("trace" not in passage, "unexpected_saved_trace")
            hidden_endings += validate_saved_passage(passage, text, row_id, saved_rows,
                                                      legacy_unlinked=legacy_unlinked)
            earlier_endings += "earlierDraftEnding" in passage
            primary[row_id] = (len(result), text)
        alternatives = passage["alternatives"]
        require(isinstance(alternatives, list) and len(alternatives) <= FIXTURE_LIMIT, "passage_alternatives")
        for alternative in alternatives:
            fields(alternative, {"text"}, {"otherEnding", "rowID"})
            alternative_text = word_text(alternative["text"])
            if "rowID" in alternative:
                alternative_id = integer(alternative["rowID"], least=1)
                require(alternative_id in saved_rows and saved_rows[alternative_id].text.strip() == alternative_text,
                        "alternative_recording")
            if "otherEnding" in alternative:
                word_text(alternative["otherEnding"])
        result.append(text)
    for earlier, row_id, continuation in successors:
        position, visible = primary.get(row_id, (-1, ""))
        require(position > primary[earlier][0] and (visible == continuation or visible.startswith(continuation + " ")),
                "draft_growth_not_visible")
    if growth is not None and growth.direct and not legacy_unlinked:
        # Removing an older row would otherwise remove the disclosure itself.
        # Keep its unshared opening independently of how the tail was revised.
        starts = defaultdict(list)
        for key, row in saved_rows.items():
            for window in row.windows:
                starts[(window.start, window.grant)].append((key, window))
        for key, row in saved_rows.items():
            if len(row.windows) < 2 or key in primary:
                continue
            tail = row.windows[-1]
            neighbours = starts[(tail.start, tail.grant)]
            unique_opening = any(len(starts[(part.start, part.grant)]) == 1 for part in row.windows[:-1])
            if unique_opening and any(peer != key and tail.end and other.end and other.end > tail.end
                                      for peer, other in neighbours):
                raise InputError("draft_growth_missing_opening")
    return ProjectedReading(result, earlier_endings, hidden_endings, len(successors), pcm_prefix_fragments)


def presentation_receipt(presentation):
    lines = presentation.decode("utf-8").splitlines()
    require(len(lines) == 1 and lines[0].startswith("PACED_PRESENTATION "), "presentation_receipt")
    view = wire(lines[0].removeprefix("PACED_PRESENTATION "))
    return fields(view, {"spacing", "recordings", "history", "liveAndHistory", "unverifiedOverlapCandidates"},
                  {"inputSHA256"})


def verify_linkage(records, handoff, handoff_bytes, view):
    sequence = records.get("SEQUENCE", [])
    present = (bool(sequence), "sequenceSHA256" in handoff, "inputSHA256" in view)
    if not any(present):
        return "legacy_unlinked"
    require(all(present) and len(sequence) == 1, "receipt_linkage_incomplete")
    receipt = SEQUENCE.fullmatch(sequence[0])
    snapshots = records["PUBLIC"]
    require(receipt is not None and int(receipt[1]) == len(snapshots), "sequence_receipt_count")
    digest = hashlib.sha256()
    for payload in snapshots:
        digest.update(("PACED_PUBLIC " + payload + "\n").encode("utf-8"))
    require(receipt[2] == digest.hexdigest() == handoff["sequenceSHA256"], "sequence_digest")
    require(hashlib.sha256(handoff_bytes).hexdigest() == view["inputSHA256"], "presentation_input_digest")
    return "verified"


def verify_xctest(stderr, test):
    module, suite, method = test
    lines = stderr.decode("utf-8").splitlines()
    records = []
    exits = []
    for index, line in enumerate(lines):
        stripped = line.lstrip(" \t")
        require(not XCTEST_INTERRUPTION.match(stripped), "xctest_interrupted")
        if stripped.startswith(("Test Suite ", "Test Case ", "Executed ")):
            records.append(stripped)
        if stripped.startswith("PACED_EXIT"):
            exits.append((index, line))
    require(exits == [(len(lines) - 1, "PACED_EXIT 0")], "xctest_exit")
    bundle = "RetracePackageTests.xctest"
    suites = ("Selected tests", bundle, suite)
    case = re.escape(f"-[{module}.{suite} {method}]")
    expected = (
        *(rf"Test Suite '{re.escape(name)}' started at {XCTEST_STAMP}\." for name in suites),
        rf"Test Case '{case}' started\.",
        rf"Test Case '{case}' passed \({XCTEST_TIME} seconds\)\.",
        *(pattern for name in reversed(suites)
          for pattern in (rf"Test Suite '{re.escape(name)}' passed at {XCTEST_STAMP}\.", XCTEST_SUMMARY)),
    )
    require(len(records) == len(expected)
            and all(re.fullmatch(pattern, record) for pattern, record in zip(expected, records)), "xctest_result")


def verify_test_receipts(linkage, replay_stderr, presentation_stderr, *, review=False):
    if replay_stderr is None and presentation_stderr is None:
        require(linkage == "legacy_unlinked", "xctest_receipts_required")
        return
    require(replay_stderr is not None and presentation_stderr is not None, "xctest_receipts_required")
    replay = read_bounded(replay_stderr, REPLAY_LIMIT)
    # Moving the same fixture to the dashboard target lets it keep the real
    # in-memory recording anchors during review. Still require one exact case.
    modern_start = b"Test Case '-[RetraceTests.PublicStreamReplayTests testPublicContinuousStream]' started."
    target = REVIEW_REPLAY_TEST if review or modern_start in replay.splitlines() else REPLAY_TEST
    verify_xctest(replay, target)
    verify_xctest(read_bounded(presentation_stderr, REPLAY_LIMIT), PRESENTATION_TEST)


def projection(view, *, spacing, recordings, saved_rows, preview, limit, legacy_unlinked, growth=None):
    require(view["spacing"] == spacing and view["recordings"] == recordings, "presentation_recordings")
    overlaps = view["unverifiedOverlapCandidates"]
    require(isinstance(overlaps, list) and len(overlaps) <= FIXTURE_LIMIT**2, "presentation_overlaps")
    for overlap in overlaps:
        fields(overlap, {"earlierRowID", "laterRowID", "samples", "words"})
        earlier = integer(overlap["earlierRowID"], least=1)
        later = integer(overlap["laterRowID"], least=1)
        require(earlier != later and earlier in saved_rows and later in saved_rows, "overlap_recordings")
        sample_range(overlap["samples"], limit)
        require(isinstance(overlap["words"], list), "overlap_words")
        for word in overlap["words"]:
            word_text(word)
    return {
        "history": passage_texts(view["history"], saved_rows, preview, live_allowed=False,
                                 legacy_unlinked=legacy_unlinked, growth=growth),
        "live_and_history": passage_texts(view["liveAndHistory"], saved_rows, preview, live_allowed=True,
                                          legacy_unlinked=legacy_unlinked, growth=growth),
    }


@dataclass(frozen=True)
class AlignmentEvidence:
    reference: tuple[str, ...]
    positions: dict[str, tuple[set[int], set[int]]]
    literal_counts: dict[str, Counter[str]]


def minimum_edit_matches(reference, candidate):
    """Find reference positions matched in every or any minimum-edit path."""
    positions = [(word, 1 << index) for index, word in enumerate(reference)]
    # The two rows stay as short as the reference. Each cell retains the cost
    # and two bit masks, without storing or enumerating edit paths.
    previous = [(i, 0, 0) for i in range(len(reference) + 1)]
    for j, actual in enumerate(candidate, 1):
        current = [(j, 0, 0)]
        for i, (expected, position) in enumerate(positions, 1):
            best, every, possible = previous[i - 1]
            if expected == actual:
                every |= position
                possible |= position
            else:
                best += 1
            for cost, other_every, other_possible in (previous[i], current[-1]):
                cost += 1
                if cost < best:
                    best, every, possible = cost, other_every, other_possible
                elif cost == best:
                    every &= other_every
                    possible |= other_possible
            current.append((best, every, possible))
        previous = current
    _, every, possible = previous[-1]
    return (
        {i for i, (_, position) in enumerate(positions) if every & position},
        {i for i, (_, position) in enumerate(positions) if possible & position},
    )


def score_layers(reference, layers, comparisons=None, *, loss_unit="words", match_observer=None):
    scores = {}
    matches = {}
    optimal_matches = {}
    literal_counts = {}
    for key, texts in layers.items():
        candidate = [word for text in texts for word in tokens(text)]
        counts, alignment = align(reference, candidate)
        errors = sum(counts[edit] for edit in EDITS)
        scores[key] = {
            "candidate_words": len(candidate),
            "matching_words": counts["correct"],
            **{edit: counts[edit] for edit in EDITS},
            "errors": errors,
            "word_error_rate": errors / len(reference),
        }
        matches[key] = set(alignment)
        # The ordinary alignment above already enforces the input size limit.
        optimal_matches[key] = minimum_edit_matches(reference, candidate)
        if match_observer is not None:
            literal_counts[key] = Counter(candidate)
    if comparisons is None:
        comparisons = {"live": ("raw_saved", "history", "live_and_history")}
    # Each layer is aligned independently. Ties can assign repeated words
    # to different reference positions even when the wording is retained.
    for baseline, targets in comparisons.items():
        baseline_every, baseline_possible = optimal_matches[baseline]
        for target in targets:
            losses = len(matches[baseline] - matches[target])
            gains = len(matches[target] - matches[baseline])
            target_every, target_possible = optimal_matches[target]
            definite_losses = len(baseline_every - target_possible)
            definite_gains = len(target_every - baseline_possible)
            scores[target][f"correct_{baseline}_{loss_unit}_lost"] = losses
            scores[target].setdefault("paired_reference_positions", {})[baseline] = {
                "definite_gains": definite_gains,
                "definite_losses": definite_losses,
                "alignment_dependent_gains": gains - definite_gains,
                "alignment_dependent_losses": losses - definite_losses,
            }
    if match_observer is not None:
        match_observer(AlignmentEvidence(tuple(reference), optimal_matches, literal_counts))
    return scores


def review_categories(line, pattern):
    match = pattern.fullmatch(line)
    require(match is not None, "review_category")
    return {key: int(value) if value.isascii() and value.isdecimal() else value
            for key, value in match.groupdict().items()}


def review_reading(line, stage, sequence, recording_count, *, verified=False, prefix=None):
    prefix = prefix or (REVIEW_VERIFIED if verified else REVIEW_READING)
    require(line.startswith(prefix), "review_reading")
    keys = {"sequence", "stage", "recordings", "indexed", "checkedAnchors", "overlapsToVerify", "lines"}
    if verified:
        keys.update(("verifiedPairs", "proofs"))
    reading = fields(wire(line.removeprefix(prefix)), keys)
    require(reading["sequence"] == sequence, "review_sequence")
    require(reading["stage"] == stage, "review_stage")
    require(integer(reading["recordings"], least=1, most=FIXTURE_LIMIT) == recording_count,
            "review_recordings")
    summary = {
        "recordings": recording_count,
        "indexed_rows": integer(reading["indexed"], most=REVIEW_PAGE_LIMIT),
        "checked_anchors": integer(reading["checkedAnchors"], most=REVIEW_PAGE_LIMIT),
        "overlaps_to_verify": integer(reading["overlapsToVerify"], most=REVIEW_PAGE_LIMIT**2),
    }
    lines = reading["lines"]
    require(isinstance(lines, list) and 1 <= len(lines) <= REVIEW_PAGE_LIMIT, "review_line_count")
    primary = []
    seen = set()
    passes = {"first_pass": 0, "word_review": 0, "context_review": 0}
    pass_names = tuple(passes)
    for item in lines:
        fields(item, {"id", "pass", "text"})
        row_id = integer(item["id"], least=1)
        require(row_id not in seen, "review_line_identity")
        seen.add(row_id)
        text = word_text(item["text"])
        require("\0" not in text, "review_line_text")
        stage_pass = integer(item["pass"], least=1, most=3 if stage == "reviewed" else 1)
        primary.append((row_id, text, stage_pass))
        passes[pass_names[stage_pass - 1]] += 1
    require(sum(any(char.isalpha() for char in text) for _, text, _ in primary) <= summary["indexed_rows"],
            "review_indexed_rows")
    summary["primary_passage_counts"] = passes
    if verified:
        summary["verified_pairs"] = integer(reading["verifiedPairs"], most=summary["overlaps_to_verify"])
        proof_ids = reading["proofs"]
        require(isinstance(proof_ids, list) and len(proof_ids) == summary["verified_pairs"], "review_proof_count")
        indices = [integer(value, most=summary["overlaps_to_verify"] - 1) for value in proof_ids]
        require(indices == sorted(set(indices)), "review_proof_identity")
        summary["proof_indices"] = indices
    return primary, summary


def separate_first_pages(lines):
    ordinary, pages, reasons = [], {}, []
    observed = False
    for index, line in enumerate(lines):
        if not is_first_page_receipt(line):
            ordinary.append(line)
            continue
        observed = True
        if (0 < index < len(lines) - 1 and lines[index - 1].startswith(REVIEW_EVIDENCE)
                and lines[index + 1].startswith(REVIEW_VERIFIED)):
            pages[lines[index - 1]] = line
        elif "first_page_receipt_order" not in reasons:
            reasons.append("first_page_receipt_order")
    return ordinary, pages, reasons if observed else None


def separate_verified_readings(lines):
    ordinary, evidence, verified = [], [], []
    for index, line in enumerate(lines):
        if line.startswith(REVIEW_EVIDENCE):
            require(index > 0 and lines[index - 1].startswith(REVIEW_READING), "review_verified_order")
            evidence.append(line)
        elif line.startswith(REVIEW_VERIFIED):
            require(index > 0 and lines[index - 1].startswith(REVIEW_EVIDENCE), "review_verified_order")
            verified.append(line)
        else:
            ordinary.append(line)
    require(len(evidence) == len(verified) and len(verified) in (0, 3), "review_verified_count")
    return ordinary, list(zip(evidence, verified))


OVERLAP_ORDINALS = dict(zip(
    "1st 2nd 3rd 4th 5th 6th 7th 8th 9th 10th 11th 12th 13th 14th 15th 16th 17th 18th 19th 20th".split(),
    "first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth "
    "fifteenth sixteenth seventeenth eighteenth nineteenth twentieth".split(),
))


OVERLAP_SPELLINGS = dict(zip(
    "colour colours coloured colouring favour favours favourite favourites flavour flavours behaviour behaviours "
    "neighbour neighbours neighbourhood organisation organisations organise organised organising recognise recognised".split(),
    "color colors colored coloring favor favors favorite favorites flavor flavors behavior behaviors "
    "neighbor neighbors neighborhood organization organizations organize organized organizing recognize recognized".split(),
))


def overlap_input(text):
    words = []
    starts = []
    for match in re.finditer(r"\S+", text):
        word = match.group()
        punctuation = "".join(char for char in word if unicodedata.category(char).startswith("P"))
        word = (word.strip(punctuation) if punctuation else word).lower()
        if word:
            words.append(OVERLAP_ORDINALS.get(word, word))
            starts.append(match.start())
    return words, [*starts, len(text)]


def short_tail_words_match(earlier, later):
    if not all(word.isascii() and len(word) <= 128 for word in (*earlier, *later)):
        return False
    earlier = [word.lower() for word in earlier]
    later = [word.lower() for word in later]
    simple_word = re.compile(r"[a-z]+[.,]?")
    if not all(simple_word.fullmatch(word) for word in later):
        return False
    return earlier == later or short_tail_decimal_index(earlier, later) is not None


def short_tail_decimal_index(earlier, later):
    if len(later) != len(earlier) + 3:
        return None
    digits = "one two three four five six seven eight nine".split()
    for index in range(1, min(5, len(earlier) - 4) + 1):
        word = earlier[index]
        if not earlier[index - 1].endswith(".") or not re.fullmatch(r"[1-9]\.5", word):
            continue
        if earlier[:index] == later[:index] and earlier[index + 1:] == later[index + 4:]:
            return index if later[index:index + 4] == [digits[int(word[0]) - 1], "and", "a", "half"] else None
    return None


@dataclass(frozen=True)
class SpokenHalf:
    overlap_start: int
    start: int
    end: int
    phrase: str

    def readings(self, raw, shown, cuts):
        shown_start = len(raw) - len(shown)
        if shown != raw and (not raw.endswith(shown) or shown_start not in overlap_input(raw)[1]):
            return set()
        # A verified incoming cut may remove a prefix before the shared
        # speech. Keep the surviving earlier text byte for byte.
        return {raw[start:self.start] + self.phrase + raw[self.end:]
                for start in {shown_start, *cuts} if shown_start <= start <= self.overlap_start}


def follows_overlap_negation(text, words, offsets, first):
    for index in range(first - 1, -1, -1):
        if text[offsets[index]:offsets[index + 1]].rstrip().endswith((".", "?", "!")):
            return False
        word = words[index]
        if word in {"no", "not", "never", "neither", "nor", "without", "cannot"} or word.endswith(("n't", "n’t")):
            return True
    return False


def verify_short_tail_windows(saved, earlier_range, shared_start, count):
    final = saved.windows[-1]
    require(final.raw is not None and final.end is not None and final.grant >= 0
            and shared_start <= final.start < final.end <= earlier_range[1], "review_proof_windows")
    available = len(overlap_input(final.raw)[0])
    require(available > 0, "review_proof_windows")
    if len(saved.windows) >= 2:
        prior = saved.windows[-2]
        if (prior.raw is not None and prior.end is not None and prior.grant == final.grant
                and earlier_range[0] <= prior.start < prior.end <= final.start and shared_start < prior.end):
            available += len(overlap_input(prior.raw)[0])
    require(count <= available, "review_proof_windows")


def review_evidence(line, stage, sequence, expected, original_rows, view, known_sources, draft_saved):
    evidence = fields(wire(line.removeprefix(REVIEW_EVIDENCE)), {"sequence", "stage", "rows", "candidates", "tails"})
    require(evidence["sequence"] == sequence, "review_sequence")
    require(evidence["stage"] == stage, "review_stage")
    require(all(isinstance(evidence[key], list) for key in ("rows", "candidates", "tails")), "review_evidence")
    require(len(evidence["candidates"]) == expected and len(evidence["rows"]) <= REVIEW_PAGE_LIMIT
            and len(evidence["tails"]) <= len(evidence["rows"]), "review_evidence")
    original = {item["rowID"]: item["fileSamples"] for item in view["recordings"]}
    displayed = {row: (text, stage_pass) for row, text, stage_pass in original_rows}
    bound = {}
    for source in evidence["rows"]:
        fields(source, {"id", "originalID", "pass", "text"})
        row = integer(source["id"], least=1)
        original_id = integer(source["originalID"], least=1)
        stage_pass = integer(source["pass"], least=1, most=3 if stage == "reviewed" else 1)
        text = word_text(source["text"])
        require(row not in bound and original_id in original and "\0" not in text
                and (stage != "draft" or row == original_id), "review_evidence_source")
        require(known_sources.setdefault(row, (original_id, stage_pass)) == (original_id, stage_pass),
                "review_evidence_source")
        if stage == "draft" and draft_saved is not None:
            require(row in draft_saved and draft_saved[row].text.strip() == text, "review_evidence_draft")
        if row in displayed:
            shown, shown_pass = displayed[row]
            require(shown_pass == stage_pass and shown in text, "review_evidence_source")
        bound[row] = (original_id, text)

    pairs = []
    expansions = {}
    seen_pairs = set()
    expected_rows = set()
    draft_candidates = []
    for candidate in evidence["candidates"]:
        fields(candidate, {"earlierRowID", "laterRowID", "earlierStart", "wordCount"},
               {"laterFinalSpelling", "laterWordCount"})
        earlier, later = (integer(candidate[key], least=1) for key in ("earlierRowID", "laterRowID"))
        first = integer(candidate["earlierStart"], most=94)
        count = integer(candidate["wordCount"], least=2, most=24)
        require((earlier, later) not in seen_pairs and earlier in bound and later in bound and earlier != later,
                "review_proof_identity")
        seen_pairs.add((earlier, later))
        expected_rows.update((earlier, later))
        a_start, a_end = original[bound[earlier][0]]
        b_start, b_end = original[bound[later][0]]
        short_tail = "laterWordCount" in candidate
        require(a_start < b_start < a_end < b_end and a_end - b_start == 5 * RATE
                and 14 * RATE <= a_end - a_start <= 16 * RATE, "review_proof_samples")
        duration = b_end - b_start
        require((stage in ("processed", "reviewed") and 5 * RATE < duration < 14 * RATE) if short_tail
                else 14 * RATE <= duration <= 16 * RATE, "review_proof_samples")
        earlier_text, later_text = bound[earlier][1], bound[later][1]
        early_words, early_offsets = overlap_input(earlier_text)
        late_words, late_offsets = overlap_input(later_text)
        shared = early_words[first:first + count]
        if short_tail:
            later_count = integer(candidate["laterWordCount"], least=4, most=24)
            require(count >= 4 and first + count == len(early_words) <= 96 and len(late_words) == later_count
                    and len(set(shared)) >= 2 and "laterFinalSpelling" not in candidate, "review_proof_words")
            # Start after the preceding word so standalone signs remain part of
            # the literal comparison even if the search tokens discarded them.
            words = re.compile(r"\S+")
            start = words.match(earlier_text, early_offsets[first - 1]).end() if first else 0
            earlier_tokens = list(words.finditer(earlier_text, start))
            later_tokens = list(words.finditer(later_text))
            literal_earlier = [token.group() for token in earlier_tokens]
            literal_later = [token.group() for token in later_tokens]
            require(len(literal_earlier) == count and len(literal_later) == later_count
                    and short_tail_words_match(literal_earlier, literal_later), "review_proof_words")
            require(occurrences(early_words, shared) == 1
                    and (shared == late_words or occurrences(early_words, late_words) == 0)
                    and not follows_overlap_negation(earlier_text, early_words, early_offsets, first), "review_proof_words")
            earlier_original, later_original = bound[earlier][0], bound[later][0]
            saved = draft_saved.get(earlier_original) if draft_saved is not None else None
            require(known_sources[earlier][1] == known_sources[later][1] == 1 and earlier == earlier_original
                    and saved is not None and saved.pcm_excerpt_eligible and saved.text.strip() == earlier_text
                    and saved.file_range == (a_start, a_end) and saved.windows
                    and later_original in draft_saved, "review_proof_source")
            verify_short_tail_windows(saved, (a_start, a_end), b_start, count)
            number = short_tail_decimal_index([word.lower() for word in literal_earlier],
                                              [word.lower() for word in literal_later])
            if number is not None:
                decimal = earlier_tokens[number]
                phrase = later_text[later_tokens[number].start():later_tokens[number + 3].end()]
                expansions[len(pairs)] = SpokenHalf(early_offsets[first], decimal.start(), decimal.end(), phrase)
            pairs.append((earlier, later, late_offsets[later_count]))
            continue
        require(len(shared) == count and first + count <= 96 and len(late_words) >= count
                and len(set(shared)) >= 2, "review_proof_words")
        alternate = candidate.get("laterFinalSpelling")
        if "laterFinalSpelling" in candidate:
            require(count >= 11 and isinstance(alternate, str) and alternate == late_words[count - 1]
                    and alternate != shared[-1]
                    and (OVERLAP_SPELLINGS.get(shared[-1]) == alternate
                         or OVERLAP_SPELLINGS.get(alternate) == shared[-1]), "review_proof_words")
        require([*shared[:-1], alternate or shared[-1]] == late_words[:count], "review_proof_words")
        pairs.append((earlier, later, late_offsets[count]))
        draft_candidates.append({"earlierRowID": earlier, "laterRowID": later, "samples": [b_start, a_end], "words": shared})
    if stage == "draft":
        require(draft_candidates == view["unverifiedOverlapCandidates"], "review_evidence_draft")

    tails = {}
    later_ids = {later for _, later, _ in pairs}
    for tail in evidence["tails"]:
        fields(tail, {"rowID", "nextRowID"})
        row, next_row = (integer(tail[key], least=1) for key in ("rowID", "nextRowID"))
        require(row != next_row and row not in tails and row in bound and row in displayed
                and next_row in displayed and next_row in later_ids
                and bound[row][1].startswith(displayed[row][0] + " "), "review_evidence_tail")
        expected_rows.add(row)
        tails[row] = next_row
    require(set(bound) == expected_rows, "review_evidence_source")
    return bound, pairs, tails, expansions


def verified_reading(evidence, line, stage, sequence, recording_count, original_rows, original_summary, view,
                     known_sources, draft_saved, *, prefix=None, confirmed_by=None):
    rows, summary = review_reading(line, stage, sequence, recording_count, verified=True, prefix=prefix)
    require(all(summary[key] == original_summary[key] for key in
                ("indexed_rows", "checked_anchors", "overlaps_to_verify")), "review_verified_counts")
    if confirmed_by is not None:
        full_rows, full_summary = confirmed_by
        first_indices, full_indices = set(summary["proof_indices"]), set(full_summary["proof_indices"])
        require(first_indices <= full_indices, "review_first_page_unconfirmed")
        require(first_indices != full_indices or rows == full_rows, "review_first_page_projection")
    bound, candidates, tails, expansions = review_evidence(evidence, stage, sequence, summary["overlaps_to_verify"],
                                                           original_rows, view, known_sources, draft_saved)
    # Retained passages keep their source row, pass and relative order.
    retained = [(row, stage_pass) for row, _, stage_pass in rows]
    kept = set(retained)
    require(retained == [(row, stage_pass) for row, _, stage_pass in original_rows
                         if (row, stage_pass) in kept], "review_verified_source")

    before = {row: text for row, text, _ in original_rows}
    after = {row: text for row, text, _ in rows}
    cuts = defaultdict(set)
    removed = before.keys() - after.keys()
    selected = summary["proof_indices"]
    later_proofs = Counter(candidates[index][1] for index in selected)
    folded_expansions = defaultdict(list)
    for index in selected:
        earlier, later, cut = candidates[index]
        if earlier in after and later in before:
            cuts[later].add(cut)
            if index in expansions and later in removed and later_proofs[later] == 1:
                folded_expansions[earlier].append(expansions[index])
    require(all(row in cuts and len(bound[row][1]) in cuts[row] for row in removed), "review_verified_fold")
    for row, text in after.items():
        shown = before[row]
        if text == shown:
            continue
        require(row in bound, "review_verified_text")
        raw = bound[row][1]
        sources = [shown]
        if tails.get(row) in removed:
            sources.append(raw)
        # The only new visible text can be a known raw tail restored when its
        # dependent passage is folded. A checked overlap can remove a prefix.
        permitted = set(sources)
        for cut in cuts[row]:
            retained_text = raw[cut:]
            for source in sources:
                if raw.startswith(source) and cut < len(source):
                    permitted.add(raw[cut:len(source)].rstrip())
                elif source.endswith(retained_text):
                    permitted.add(retained_text)
        if len(folded_expansions[row]) == 1:
            permitted.update(folded_expansions[row][0].readings(raw, shown, cuts[row]))
        require(text in permitted, "review_verified_text")
    return [text for _, text, _ in rows], {
        "verified_pairs": summary["verified_pairs"],
        "primary_passage_counts": summary["primary_passage_counts"],
    }


def review_saved_counts(line, stage, recording_count):
    counts = review_categories(line, REVIEW_SAVED)
    require(counts.pop("stage") == stage, "review_stage")
    require(all(count <= recording_count for count in counts.values()), "review_stage_counts")
    return counts


def automatic_turns(lines, status, recording_count):
    limit = min(recording_count * 5 + 4, 48)
    require(len(lines) <= limit and (bool(lines) or status == "timedOut"), "review_turn_count")
    previous = (0, 0, 0)
    ready_observed = False
    context_eligible = False
    context_scan_incomplete = False
    last = None
    exhausted = False
    unchanged = 0
    for expected, line in enumerate(lines, 1):
        turn = review_categories(line, REVIEW_TURN)
        require(turn.pop("turn") == expected and not exhausted and unchanged < 3, "review_turn_order")
        totals = (turn["unprompted"], turn["contextual"], turn["errors"])
        require(all(before <= after for before, after in zip(previous, totals)), "review_turn_counts")
        turn["ready"] = turn["ready"] == "true"
        require(not turn["ready"] or totals[0] > 0, "review_turn_ready")
        ready_observed |= turn["ready"]
        context_eligible |= turn["context_remaining"] == "eligible"
        context_scan_incomplete |= turn["context_remaining"] == "scanIncomplete"
        exhausted = turn["quality_remaining"] == turn["context_remaining"] == "exhausted"
        unchanged = unchanged + 1 if totals == previous else 0
        previous = totals
        last = turn
    require(exhausted == (status == "exhausted"), "review_end_status")
    if not exhausted:
        reached_limit = len(lines) == limit or unchanged == 3
        require(reached_limit == (status == "deferred"), "review_end_status")
    return {
        "status": status,
        "turns_observed": len(lines),
        "ready_on_any_observed_turn": ready_observed,
        "context_eligible_on_any_observed_turn": context_eligible,
        "context_scan_incomplete_on_any_observed_turn": context_scan_incomplete,
        "last_observed_turn": last,
    }


def review_pass(inferences, checked_before, checked_after, visible, *, timed_out):
    # A timeout can occur after publication but before the next call counts are
    # logged. Keep the observed display and withhold promotion in that case.
    uncorroborated = visible if inferences == 0 else 0
    require(not uncorroborated or timed_out, "review_promotion_calls")
    return {
        "observed_successful_inferences": inferences,
        "checked_recordings_before_review": checked_before,
        "checked_recordings_after_review": checked_after,
        "visible_promoted_passages": visible - uncorroborated,
        "uncorroborated_visible_passages": uncorroborated,
    }


def context_outcome(turns, context, first_status):
    last = turns["last_observed_turn"] or {}
    if context["uncorroborated_visible_passages"]:
        return "uncorroborated_promotion"
    if context["visible_promoted_passages"]:
        return "promoted"
    if turns["status"] == "timedOut" or first_status == "incomplete":
        return "incomplete"
    if last.get("context_remaining") == "scanIncomplete":
        return "scan_incomplete"
    if context["observed_successful_inferences"]:
        return "inferred_without_visible_promotion"
    if turns["context_eligible_on_any_observed_turn"]:
        return "eligible_without_successful_inference"
    if turns["status"] == "exhausted" and last["errors"] == 0:
        return "no_eligible_context_observed"
    return "deferred"


def worker_gate(first, turns, word, context):
    last = turns["last_observed_turn"] or {}
    status = turns["status"]
    incomplete_reason = "automatic_timed_out" if status == "timedOut" else "automatic_" + status
    reasons = []
    for blocked, reason in (
        (first["status"] != "complete", "first_pass_incomplete"),
        (first["small_errors"] > 0, "first_pass_inference_errors"),
        (status != "exhausted", incomplete_reason),
        (last.get("errors", 0) > 0, "automatic_inference_errors"),
    ):
        if blocked:
            reasons.append(reason)
    for label, evidence in (("word_review", word), ("context_review", context)):
        if (label == "context_review" and not turns["context_eligible_on_any_observed_turn"]
                and not evidence["observed_successful_inferences"]
                and not evidence["checked_recordings_after_review"]):
            continue
        if not evidence["observed_successful_inferences"]:
            reasons.append(label + "_no_successful_inference")
        if evidence["checked_recordings_after_review"] <= evidence["checked_recordings_before_review"]:
            reasons.append(label + "_no_new_checked_recording")
    return {"passed": not reasons, "blocking_reasons": reasons}


def display_gate(scores):
    """Prevent a drained queue from concealing worse words on the dashboard."""
    reasons = []
    # Raw AAC rows intentionally repeat audio. Only score the words displayed.
    for baseline, targets in (
        ("live", ("live_and_history", "draft", "processed", "reviewed")),
        ("draft", ("processed", "reviewed")),
        ("processed", ("reviewed",)),
    ):
        for stage in targets:
            reading = scores[stage]
            if reading["errors"] > scores[baseline]["errors"]:
                reasons.append(f"{stage}_more_errors_than_{baseline}")
            # Tied alignments can move a repeated word. Hold for inspection;
            # never call this a proven acoustic omission or erase the source.
            if reading[f"correct_{baseline}_reference_positions_lost"]:
                reasons.append(f"{stage}_inspect_{baseline}_alignment")
    return {"passed": not reasons, "blocking_reasons": reasons}


def word_error_reduction(before, after):
    reduction = before - after
    if reduction > 0:
        outcome = "gain"
    elif reduction < 0:
        outcome = "regression"
    else:
        outcome = "unchanged_imperfect" if before else "perfect_no_headroom"
    return {"errors_reduced": reduction, "outcome": outcome}


def definite_word_losses(stage, baseline, candidate, *, target=None):
    reference = baseline.reference
    target = target or stage
    baseline_every, _ = baseline.positions[stage]
    _, candidate_possible = candidate.positions[target]
    fixed = Counter(reference[index] for index in baseline_every)
    lost_positions = Counter(reference[index] for index in baseline_every - candidate_possible)
    # These bounds can identify the same loss. Count the larger one per word.
    missing_occurrences = fixed - candidate.literal_counts[target]
    return sum((lost_positions | missing_occurrences).values())


def score_first_pages(reference, live, layers, first_page_layers, stages):
    reasons = []
    earlier_pages = {}
    positions, literal_counts = {}, {}
    for stage, texts in first_page_layers.items():
        layer = f"{stage}_first_page"
        page = stages[stage]["first_page_reading"]
        baselines = {"live": live, "draft": layers["draft"], stage: layers[stage], **earlier_pages}
        comparisons = {baseline: (layer,) for baseline in baselines}
        evidence = []
        try:
            scores = score_layers(reference, {**baselines, layer: texts}, comparisons,
                                  loss_unit="reference_positions", match_observer=evidence.append)
        except InputError as error:
            page["receipt_error"] = str(error)
            reasons.append(f"{layer}_receipt_error")
            continue
        matches = evidence[0]
        positions[layer] = matches.positions[layer]
        literal_counts[layer] = matches.literal_counts[layer]
        earlier_pages[layer] = texts
        page["word_accuracy"] = scores[layer]
        page["comparisons"] = {}
        for baseline in baselines:
            delta = scores[layer]["errors"] - scores[baseline]["errors"]
            losses = definite_word_losses(baseline, matches, matches, target=layer)
            gains = definite_word_losses(layer, matches, matches, target=baseline)
            page["comparisons"][baseline] = {
                "error_delta": delta,
                "definite_reference_word_losses": losses,
                "definite_reference_word_gains": gains,
            }
            if delta > 0:
                reasons.append(f"{layer}_more_errors_than_{baseline}")
            if losses:
                reasons.append(f"{layer}_definite_reference_word_loss_from_{baseline}")
    return reasons, AlignmentEvidence(tuple(reference), positions, literal_counts)


def review_report(lines, *, linkage, sequence, recording_count, indexed, originals, view, reference, live, combined,
                  draft_saved=None, match_observer=None, require_first_pages=False):
    require(linkage == "verified", "review_linkage_required")
    lines, first_pages, first_page_reasons = separate_first_pages(lines)
    if require_first_pages and first_page_reasons is None:
        first_page_reasons = []
    lines, proof_receipts = separate_verified_readings(lines)
    require(len(lines) >= 7, "review_receipt_count")
    draft_line, first_line, processed_counts_line, processed_line = lines[:4]
    end_line, reviewed_counts_line, reviewed_line = lines[-3:]
    require(draft_line.startswith(REVIEW_READING) and reviewed_line.startswith(REVIEW_READING), "review_reading")
    first = review_categories(first_line, REVIEW_FIRST)
    complete = first["pending_after"] == 0 and first["small_readings"] > 0
    require(first["pending_before"] == recording_count and first["pending_after"] <= recording_count
            and first["recovery_recordings"] == originals and (first["status"] == "complete") == complete,
            "review_first_counts")
    draft_lines, draft = review_reading(draft_line, "draft", sequence, recording_count)
    require(draft_lines == [(item["rowID"], item["text"], 1) for item in view["history"]]
            and draft["indexed_rows"] == draft["checked_anchors"] == indexed
            and draft["overlaps_to_verify"] == len(view["unverifiedOverlapCandidates"]), "review_draft_mismatch")
    readings = {"draft": draft_lines}
    stages = {"draft": draft}
    known_passes = {row_id: stage_pass for row_id, _, stage_pass in draft_lines}
    for stage, line in (("processed", processed_line), ("reviewed", reviewed_line)):
        readings[stage], stages[stage] = review_reading(line, stage, sequence, recording_count)
        for row_id, _, stage_pass in readings[stage]:
            require(known_passes.setdefault(row_id, stage_pass) == stage_pass, "review_line_identity")

    processed = review_saved_counts(processed_counts_line, "processed", recording_count)
    reviewed = review_saved_counts(reviewed_counts_line, "reviewed", recording_count)
    require(processed["context_checked"] == 0, "review_stage_counts")
    displayed = stages["reviewed"]["primary_passage_counts"]
    require((not displayed["word_review"] or reviewed["quality_checked"] > 0)
            and (not displayed["context_review"] or reviewed["context_checked"] > 0), "review_stage_counts")
    stages["processed"]["saved_recording_counts"] = processed
    stages["reviewed"]["saved_recording_counts"] = reviewed
    ending = review_categories(end_line, REVIEW_END)["status"]
    turns = automatic_turns(lines[4:-3], ending, recording_count)
    calls = turns["last_observed_turn"] or {}
    word = review_pass(calls.get("unprompted", 0), processed["quality_checked"], reviewed["quality_checked"],
                       displayed["word_review"], timed_out=ending == "timedOut")
    context = review_pass(calls.get("contextual", 0), processed["context_checked"], reviewed["context_checked"],
                          displayed["context_review"], timed_out=ending == "timedOut")
    turns["context_status"] = context_outcome(turns, context, first["status"])
    turns["passes"] = {"word_review": word, "context_review": context}
    layers = {stage: [text for _, text, _ in values] for stage, values in readings.items()}
    comparisons = {"live": ("live_and_history", *layers), "draft": ("processed", "reviewed"),
                   "processed": ("reviewed",)}
    first_page_layers = {}
    if proof_receipts:
        known_sources = {}
        for (stage, original_rows), (evidence, line) in zip(readings.items(), proof_receipts):
            verified_stage = f"{stage}_verified"
            layers[verified_stage], stages[stage]["overlap_verified_reading"] = verified_reading(
                evidence, line, stage, sequence, recording_count, original_rows, stages[stage], view, known_sources,
                draft_saved)
            comparisons["live"] += (verified_stage,)
            comparisons[stage] = comparisons.get(stage, ()) + (verified_stage,)
            if first_page_reasons is None:
                continue
            try:
                require(evidence in first_pages, "review_first_page_missing")
                full = review_reading(line, stage, sequence, recording_count, verified=True)
                texts, page = verified_reading(
                    evidence, first_pages[evidence], stage, sequence, recording_count, original_rows,
                    stages[stage], view, known_sources, draft_saved, prefix=REVIEW_FIRST_PAGE, confirmed_by=full,
                )
            except InputError as error:
                stages[stage]["first_page_reading"] = {"receipt_error": str(error)}
                first_page_reasons.append(f"{stage}_first_page_receipt_error")
            except (ValueError, RecursionError, OverflowError):
                stages[stage]["first_page_reading"] = {"receipt_error": "review_first_page_invalid_receipt"}
                first_page_reasons.append(f"{stage}_first_page_receipt_error")
            else:
                stages[stage]["first_page_reading"] = page
                first_page_layers[stage] = texts
        comparisons["draft_verified"] = ("processed_verified", "reviewed_verified")
        comparisons["processed_verified"] = ("reviewed_verified",)
    evidence = []
    scores = score_layers(reference, {"live": live, "live_and_history": combined, **layers},
                          comparisons, loss_unit="reference_positions",
                          match_observer=evidence.append if match_observer is not None else None)
    for stage, result in stages.items():
        result["word_accuracy"] = scores[stage]
        if proof_receipts:
            result["overlap_verified_reading"]["word_accuracy"] = scores[f"{stage}_verified"]
    workers = worker_gate(first, turns, word, context)
    display = display_gate(scores)
    reductions = {
        f"{baseline}_to_{target}": word_error_reduction(scores[baseline]["errors"], scores[target]["errors"])
        for baseline, target in (("live", "draft"), ("draft", "processed"), ("processed", "reviewed"),
                                 ("draft", "reviewed"))
    }
    improvement_reasons = {
        "unchanged_imperfect": ["reviewed_no_error_reduction_from_draft"],
        "regression": ["reviewed_more_errors_than_draft"],
    }.get(reductions["draft_to_reviewed"]["outcome"], [])
    reasons = list(dict.fromkeys(workers["blocking_reasons"] + display["blocking_reasons"] + improvement_reasons))
    report = {
        "first_pass": first,
        "automatic_review": turns,
        "worker_gate": workers,
        "display_gate": display,
        "improvement_gate": {"passed": not improvement_reasons, "blocking_reasons": improvement_reasons},
        "quality_gate": {"passed": not reasons, "blocking_reasons": reasons},
        "word_error_reductions": reductions,
        "word_loss_basis": "independent_reference_alignments",
        "stages": stages,
    }
    if first_page_reasons is not None:
        if not proof_receipts:
            first_page_reasons.append("first_page_full_audit_required")
        if first_page_layers:
            page_reasons, page_evidence = score_first_pages(reference, live, layers, first_page_layers, stages)
            first_page_reasons.extend(page_reasons)
            if evidence:
                matched = evidence.pop()
                evidence.append(AlignmentEvidence(
                    matched.reference, matched.positions | page_evidence.positions,
                    matched.literal_counts | page_evidence.literal_counts,
                ))
        report["first_page_gate"] = {"passed": not first_page_reasons, "blocking_reasons": first_page_reasons}
    if match_observer is not None:
        match_observer(evidence[0])
    return report


def evaluate(inventory, pcm, replay_log, presentation, *, replay_stderr=None, presentation_stderr=None,
             match_observer=None, require_bound_pcm=False, require_first_pages=False):
    corpus = load_reference(inventory, pcm)
    records = replay_records(read_bounded(replay_log, REPLAY_LIMIT))
    handoff_bytes = wire_bytes(records["PRESENTATION_INPUT"][0])
    handoff = decode_json(handoff_bytes)
    fields(handoff, {"spacing", "storeID", "start", "end", "rows", "preview"},
           {"sequenceSHA256", "maxFeedDelayNanos", "pcmSHA256"})
    view = presentation_receipt(read_bounded(presentation, WIRE_LIMIT + 32))
    linkage = verify_linkage(records, handoff, handoff_bytes, view)
    if require_bound_pcm or corpus.identity == "vctk-23" or "pcmSHA256" in handoff:
        require(handoff.get("pcmSHA256") == corpus.pcm_sha256, "replay_pcm_digest")
        require(linkage == "verified", "replay_pcm_linkage_required")
    review = records.get("REVIEW")
    verify_test_receipts(linkage, replay_stderr, presentation_stderr, review=bool(review))
    spacing = handoff["spacing"]
    require(isinstance(spacing, str) and spacing in corpus.totals, "spacing")
    limit = corpus.totals[spacing]
    for value in (handoff["start"], handoff["end"]):
        require(type(value) in (int, float) and math.isfinite(value), "replay_interval")
    require(abs(handoff["end"] - handoff["start"] - (limit / RATE + 2)) < 0.001, "replay_interval")
    saved = [Span.from_wire(wire(payload), limit) for payload in records["SAVED"]]
    count = ROW_COUNTS.fullmatch(records["ROWS"][0])
    proof = PROOF.fullmatch(records["PROOF"][0])
    require(count is not None and proof is not None, "replay_completion")
    rows, pending = map(int, count.groups())
    indexed, verified, originals, covered = map(int, proof.groups())
    require(rows == pending == verified and 1 <= rows <= FIXTURE_LIMIT and
            0 <= originals <= rows and indexed == len(saved) and covered == limit, "replay_completion")
    delay = records["DELAY_NS"][0]
    require(re.fullmatch(r"[0-9]{1,20}", delay) is not None, "replay_delay")
    logged_delay_ns = int(delay)
    require(logged_delay_ns <= 2**64 - 1, "replay_delay")
    feed_delay_ns = None
    if "maxFeedDelayNanos" in handoff:
        require(linkage == "verified", "feed_delay_linkage_required")
        feed_delay_ns = handoff["maxFeedDelayNanos"]
        require(type(feed_delay_ns) is int and 0 <= feed_delay_ns <= 2**64 - 1, "replay_delay")
        require(feed_delay_ns == logged_delay_ns, "feed_delay_mismatch")
    timing_exclusion = None
    if feed_delay_ns is None:
        timing_exclusion = "missing_bound_feed_delay"
    elif feed_delay_ns > MAX_FEED_DELAY_NS:
        timing_exclusion = "feed_delay_exceeds_ceiling"
    metrics = decode_json(records["METRICS"][0].encode("utf-8"))
    require(isinstance(metrics, dict), "replay_metrics")
    submitted = integer(metrics.get("submittedResults"), least=1)
    completed = integer(metrics.get("inferenceCompleted"), least=submitted)
    integer(metrics.get("inferenceStarted"), least=completed)
    growth = ObservedGrowth()
    observations = [] if timing_exclusion is None else None
    live, final = reconstruct_live([wire(payload) for payload in records["PUBLIC"]], limit,
                                   growth=growth, observations=observations)
    recordings, saved_rows, clock = validate_recordings(handoff["rows"], saved, limit,
                                                     legacy_unlinked=linkage == "legacy_unlinked")
    require(rows == len(recordings), "recording_count")
    preview = validate_preview(handoff["preview"], final, clock, limit)
    projected = projection(view, spacing=spacing, recordings=recordings, saved_rows=saved_rows,
                           preview=preview, limit=limit, legacy_unlinked=linkage == "legacy_unlinked", growth=growth)
    layers = {
        "live": [span.text for span in live],
        "raw_saved": [span.text for span in saved],
        **{name: reading.texts for name, reading in projected.items()},
    }
    scores = score_layers(corpus.words, layers)
    for name, reading in projected.items():
        scores[name]["visible_earlier_draft_endings"] = reading.earlier_endings
        scores[name]["visible_earlier_draft_fragments"] = reading.disclosed_fragments
        scores[name]["visible_pcm_prefix_draft_fragments"] = reading.pcm_prefix_fragments
        scores[name]["hidden_earlier_draft_endings"] = reading.hidden_endings
    report = {
        "spacing": spacing,
        "receipt_linkage": linkage,
        "reference_set": corpus.identity,
        "reference_words": len(corpus.words),
        "layers": scores,
    }
    if linkage == "verified":
        report["controller_preview_timing_eligibility"] = {
            "max_feed_delay_ns": feed_delay_ns,
            "max_allowed_feed_delay_ns": MAX_FEED_DELAY_NS,
            "eligible": timing_exclusion is None,
            "reason": timing_exclusion,
        }
    if observations is not None:
        openings = preview_openings(corpus.clips[spacing], observations)
        report["controller_preview_timing"] = preview_timing(openings)
        report["acoustic_onset_preview_timing"] = onset_timing(openings)
        report["acoustic_onset_first_text_timing"] = first_text_timing(openings, observations)
    if review:
        report["automatic_quality_replay"] = review_report(
            review, linkage=linkage, sequence=handoff.get("sequenceSHA256"), recording_count=rows,
            indexed=indexed, originals=originals, view=view, reference=corpus.words, live=layers["live"],
            combined=layers["live_and_history"], draft_saved=saved_rows, match_observer=match_observer,
            require_first_pages=require_first_pages,
        )
    else:
        require(not require_first_pages, "review_first_page_required")
    return report


def main():
    parser = PrivateArgumentParser(description=__doc__, allow_abbrev=False)
    for name in ("inventory", "pcm", "replay-log", "presentation"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--replay-stderr", type=Path)
    parser.add_argument("--presentation-stderr", type=Path)
    parser.add_argument("--require-first-pages", action="store_true", help="Require all three first-page receipts.")
    args = parser.parse_args()
    try:
        report = evaluate(args.inventory, args.pcm, args.replay_log, args.presentation,
                          replay_stderr=args.replay_stderr, presentation_stderr=args.presentation_stderr,
                          require_first_pages=args.require_first_pages)
    except InputError as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 2
    except (OSError, ValueError, TypeError, KeyError, RecursionError, OverflowError, struct.error):
        print('{"error":"unreadable_input"}', file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    review = report.get("automatic_quality_replay")
    if review and any(not review[name]["passed"] for name in ("quality_gate", "first_page_gate") if name in review):
        return 3
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
