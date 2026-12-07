"""Score explicitly supplied v2 worker results against independent sample-timed references."""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import unicodedata
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from pathlib import Path

from audio_worker.contract import RATE, Job, JobError, digest, load_job, load_result, naming_fingerprint

SOURCES = ("microphone", "system")
ROUTES = ("wideband_microphone", "voip", "narrowband_bluetooth", "other", "unreported")
KINDS = ("entity", "negation", "numeral", "other")
MAX_PHRASE = 6 * RATE
TOKEN = re.compile(r"[+-]?\d+(?:[.,:/-]\d+)*|[^\W_]+(?:'[^\W_]+)*")
NEGATIONS = {
    "no",
    "not",
    "never",
    "cannot",
    "neither",
    "nor",
    "without",
    "nobody",
    "nothing",
}


class InputError(ValueError):
    """Only fixed categories may be printed by the CLI."""


def require(condition, category):
    if not condition:
        raise InputError(category)


def folded(text):
    return (
        unicodedata.normalize("NFKC", text)
        .casefold()
        .replace("’", "'")
        .replace("−", "-")
    )


def tokens(text):
    return TOKEN.findall(folded(text))


@dataclass(frozen=True, order=True)
class Span:
    start: int
    end: int

    @property
    def length(self):
        return self.end - self.start

    def intersection(self, other):
        lo, hi = max(self.start, other.start), min(self.end, other.end)
        return Span(lo, hi) if lo < hi else None


def union_length(spans):
    total = end = 0
    for span in sorted(spans):
        total += max(0, span.end - max(span.start, end))
        end = max(end, span.end)
    return total


@dataclass
class Phrase:
    span: Span
    words: list[str]
    critical: list[tuple[str, int, int]]


@dataclass
class Turn:
    span: Span
    kind: str
    person: str | None
    clean: bool

    @property
    def eligible(self):
        return self.kind == "enrolled" and self.clean and self.span.length > 3 * RATE


@dataclass
class Segment:
    span: Span
    words: list[str]
    person: str | None
    similarity: float | None
    status: str


def reference_rows(rows, job, *, phrases):
    require(isinstance(rows, list) and len(rows) <= 4096, "invalid_reference_rows")
    output = []
    for row in rows:
        require(isinstance(row, dict), "invalid_reference_row")
        lo, hi = row.get("startSample"), row.get("endSample")
        require(
            type(lo) is int
            and type(hi) is int
            and job.start_sample <= lo < hi <= job.start_sample + job.sample_count,
            "reference_sample_range",
        )
        span = Span(lo, hi)
        if phrases:
            require(
                span.length <= MAX_PHRASE and isinstance(row.get("text"), str),
                "invalid_reference_phrase",
            )
            words = tokens(row["text"])
            require(0 < len(words) <= 256, "invalid_reference_word_count")
            critical = critical_spans(words, row.get("critical", []))
            output.append(Phrase(span, words, critical))
        else:
            kind, person, clean = row.get("kind"), row.get("personID"), row.get("clean")
            require(
                kind in ("enrolled", "unknown", "overlap") and type(clean) is bool,
                "invalid_speaker_reference",
            )
            require(
                (isinstance(person, str) and person.strip())
                if kind == "enrolled"
                else person is None,
                "invalid_speaker_reference",
            )
            output.append(Turn(span, kind, person, clean))
    output.sort(key=lambda item: item.span)
    require(
        all(a.span.end <= b.span.start for a, b in zip(output, output[1:])),
        "overlapping_reference_rows",
    )
    return output


def critical_spans(words, marks):
    require(isinstance(marks, list), "invalid_critical_occurrence")
    spans = []
    marked = set()
    for mark in marks:
        require(isinstance(mark, dict), "invalid_critical_occurrence")
        kind, lo, hi = mark.get("kind"), mark.get("startWord"), mark.get("endWord")
        require(
            kind in KINDS
            and type(lo) is int
            and type(hi) is int
            and 0 <= lo < hi <= len(words),
            "invalid_critical_occurrence",
        )
        covered = {(kind, index) for index in range(lo, hi)}
        require(not marked.intersection(covered), "duplicate_critical_occurrence")
        marked.update(covered)
        spans.append((kind, lo, hi))
    for index, word in enumerate(words):
        if word in NEGATIONS or word.endswith("n't"):
            kind = "negation"
        elif any(char.isdecimal() for char in word):
            kind = "numeral"
        else:
            continue
        if (kind, index) not in marked:
            spans.append((kind, index, index + 1))
    return spans


def align(reference, candidate):
    """Minimum Levenshtein edits, preferring more exact matches on tied paths."""
    counts = Counter()
    matches = {}
    n, m = len(reference), len(candidate)
    require(n * m <= 2_000_000, "alignment_limit")
    if not n or not m:
        counts.update(deletions=n, insertions=m)
        return counts, matches
    # One edit costs more than every possible exact-match tiebreak combined.
    edit = min(n, m) + 1
    previous = [j * edit for j in range(m + 1)]
    directions = []
    for i, ref in enumerate(reference, 1):
        current, moves = [i * edit], bytearray(m + 1)
        for j, hyp in enumerate(candidate, 1):
            diagonal = previous[j - 1] + (-1 if ref == hyp else edit)
            deletion, insertion = previous[j] + edit, current[-1] + edit
            best = min(diagonal, deletion, insertion)
            current.append(best)
            moves[j] = 0 if best == diagonal else 1 if best == deletion else 2
        previous = current
        directions.append(moves)
    i, j = n, m
    while i or j:
        if not j or (i and directions[i - 1][j] == 1):
            counts["deletions"] += 1
            i -= 1
        elif not i or directions[i - 1][j] == 2:
            counts["insertions"] += 1
            j -= 1
        else:
            i -= 1
            j -= 1
            if reference[i] == candidate[j]:
                counts["correct"] += 1
                matches[i] = j
            else:
                counts["substitutions"] += 1
    return counts, matches


def lexical_distance(reference, candidate):
    """Bit-parallel Levenshtein distance for a whole job, without a traceback matrix."""
    if len(reference) > len(candidate):
        reference, candidate = candidate, reference
    distance = len(reference)
    if not distance:
        return len(candidate)
    masks = {}
    for index, word in enumerate(reference):
        masks[word] = masks.get(word, 0) | (1 << index)
    high_bit = 1 << (distance - 1)
    positive, negative = ~0, 0
    for word in candidate:
        equal = masks.get(word, 0)
        vertical = equal | negative
        horizontal = (((equal & positive) + positive) ^ positive) | equal
        higher = negative | ~(horizontal | positive)
        lower = positive & horizontal
        distance += bool(higher & high_bit) - bool(lower & high_bit)
        higher = (higher << 1) | 1
        positive = (lower << 1) | ~(vertical | higher)
        negative = higher & vertical
    return distance


def source_sample(seconds):
    value = seconds * RATE
    nearest = round(value)
    return nearest if abs(value - nearest) <= math.ulp(value) else value


def worker_characters(compact):
    # Production inserts spaces between timed fragments. Carry the owner of each
    # character through that join, including decimal separators, signs and apostrophes.
    chars, owners = [], []
    for index, (char, owner) in enumerate(compact):
        previous = compact[index - 1][0] if index else ""
        following = compact[index + 1][0] if index + 1 < len(compact) else ""
        if (
            char.isalnum()
            or (char == "'" and previous.isalnum() and following.isalnum())
            or (char in "+-" and following.isdecimal())
            or (char in ".,:/" and previous.isdecimal() and following.isdecimal())
        ):
            chars.append(char)
            owners.append(owner)
    return "".join(chars), owners


def retokenised_placements(result, full):
    compact = [
        (char, owner)
        for owner, row in enumerate(result["segments"])
        for char in folded(row["text"])
        if not char.isspace()
    ]
    text = folded(result["text"])
    placements = []
    if "".join(char for char, _ in compact) == "".join(text.split()):
        # Preserve literal punctuation when production changed only whitespace.
        # Offsets translate each original full-text token to the supplying rows.
        offsets = [0]
        for char in text:
            offsets.append(offsets[-1] + int(not char.isspace()))
        for match in TOKEN.finditer(text):
            lo, hi = offsets[match.start()], offsets[match.end()]
            if compact[lo][1] == compact[hi - 1][1]:
                placements.append((match.group(), compact[lo][1]))
        return placements

    characters, owners = worker_characters(compact)
    cursor = 0
    for word in full:
        if characters.startswith(word, cursor):
            end = cursor + len(word)
            if owners[cursor] == owners[end - 1]:
                placements.append((word, owners[cursor]))
            cursor = end
    if cursor == len(characters):
        return placements
    # Missing part of a lexical unit gives insufficient support for its timing.
    available = iter("".join(full))
    require(
        result["unplacedWords"] > 0 and all(char in available for char in characters),
        "timed_and_full_text_disagree",
    )
    return None


def segments_for(job, result, full, timing):
    segments = []
    for row in result["segments"]:
        lo = job.start_sample + math.floor(source_sample(row["start"]))
        hi = job.start_sample + min(
            job.sample_count, math.ceil(source_sample(row["end"]))
        )
        segments.append(
            Segment(
                Span(lo, hi),
                tokens(row["text"]),
                row["personID"],
                row["similarity"],
                row["speakerStatus"],
            )
        )
    timed = [word for segment in segments for word in segment.words]
    remaining = iter(full)
    if all(any(token == word for token in remaining) for word in timed):
        return segments, len(full) - len(timed)

    # Full-text tokens determine spelling. Place one only when all its characters
    # are supported by a single actual worker segment. Never invent word times.
    placements = retokenised_placements(result, full)
    for segment in segments:
        segment.words.clear()
    if placements is None:
        timing["unresolved_tokenisation_recordings"] += 1
        return segments, len(full)
    timing["retokenised_recordings"] += 1
    for word, owner in placements:
        segments[owner].words.append(word)
    return segments, len(full) - len(placements)


def fraction(numerator, denominator):
    return {
        "numerator": numerator,
        "denominator": denominator,
        "rate": numerator / denominator if denominator else None,
    }


def milliseconds(samples):
    ordered = sorted(samples)

    def quantile(percent):
        return (
            ordered[math.ceil(percent * len(ordered) / 100) - 1] * 1000 / RATE
            if ordered
            else None
        )

    return {"count": len(samples), "p50": quantile(50), "p95": quantile(95)}


def claim_report(c, coverage):
    eligible = coverage["eligible_enrolled_turns"]
    correct, predictions = c["correct_identities"], c["enrolled_identities"]
    return {
        "enrolled_precision": fraction(correct, predictions),
        "enrolled_recall": fraction(correct, eligible),
        "open_set_precision": fraction(correct, predictions + c["unknown_identities"]),
        "unknown_false_claim_rate": fraction(
            c["unknown_claimed"], coverage["unknown_turns"]
        ),
        "supported_turn_precision": fraction(c["supported"], c["enrolled_claimed"]),
        "supported_turn_recall": fraction(c["supported"], eligible),
        "wrong_or_conflicting_enrolled": c["wrong"],
        "insufficient_correct_coverage": c["partial"],
        "excluded_enrolled_turns_with_claim": c["excluded_enrolled"],
        "overlap_turns_with_claim": c["overlap"],
        "unannotated_claim_samples": c["unannotated_samples"],
    }


@dataclass
class Totals:
    recordings: int = 0
    missing: int = 0
    lexical_edits: int = 0
    lexical_reference_words: int = 0
    words: Counter = field(default_factory=Counter)
    critical_hits: Counter = field(default_factory=Counter)
    critical_total: Counter = field(default_factory=Counter)
    timing: Counter = field(default_factory=Counter)
    start_errors: list[int] = field(default_factory=list)
    end_errors: list[int] = field(default_factory=list)
    coverage: Counter = field(default_factory=Counter)
    names: Counter = field(default_factory=Counter)
    suggestions: Counter = field(default_factory=Counter)

    def add(self, recording):
        self.recordings += recording.recordings
        self.missing += recording.missing
        self.lexical_edits += recording.lexical_edits
        self.lexical_reference_words += recording.lexical_reference_words
        self.words.update(recording.words)
        self.critical_hits.update(recording.critical_hits)
        self.critical_total.update(recording.critical_total)
        self.timing.update(recording.timing)
        self.start_errors.extend(recording.start_errors)
        self.end_errors.extend(recording.end_errors)
        self.coverage.update(recording.coverage)
        self.names.update(recording.names)
        self.suggestions.update(recording.suggestions)

    def report(self):
        words = {
            key: self.words[key]
            for key in ("correct", "substitutions", "deletions", "insertions")
        }
        errors = words["substitutions"] + words["deletions"] + words["insertions"]
        ref = words["correct"] + words["substitutions"] + words["deletions"]
        return {
            "recordings": self.recordings,
            "missing_results": self.missing,
            "lexical_word_error_rate": fraction(
                self.lexical_edits, self.lexical_reference_words
            ),
            "anchored_word_counts": words,
            "anchored_word_error_rate": fraction(errors, ref),
            "critical_recall": {
                k: fraction(self.critical_hits[k], self.critical_total[k])
                for k in KINDS
            },
            "timing": {
                **{
                    k: self.timing[k]
                    for k in (
                        "recordings_without_text_reference",
                        "reference_phrases",
                        "phrases_without_candidate",
                        "unassigned_segments",
                        "unassigned_segment_words",
                        "unlocated_full_text_words",
                        "retokenised_recordings",
                        "unresolved_tokenisation_recordings",
                        "worker_unplaced_word_events",
                    )
                },
                "start_absolute_error_ms": milliseconds(self.start_errors),
                "end_absolute_error_ms": milliseconds(self.end_errors),
            },
            "speaker_coverage": {
                k: self.coverage[k]
                for k in (
                    "eligible_enrolled_turns",
                    "unknown_turns",
                    "excluded_enrolled_turns",
                    "overlap_turns",
                    "eligible_turns_without_timed_output",
                    "unknown_turns_without_timed_output",
                    "unannotated_samples",
                    "worker_overlap_segments",
                )
            },
            "suggestions": claim_report(self.suggestions, self.coverage),
            "names": claim_report(self.names, self.coverage),
        }


def score_phrases(phrases, segments, unlocated, out):
    grouped = defaultdict(list)
    out.timing.update(
        reference_phrases=len(phrases), unlocated_full_text_words=unlocated
    )
    out.words["insertions"] += unlocated
    for segment in segments:
        overlaps = [
            (i, overlap)
            for i, p in enumerate(phrases)
            if (overlap := p.span.intersection(segment.span))
        ]
        if (
            segment.span.length <= MAX_PHRASE
            and len(overlaps) == 1
            and 2 * overlaps[0][1].length > segment.span.length
        ):
            grouped[overlaps[0][0]].append(segment)
        else:
            out.timing.update(
                unassigned_segments=1, unassigned_segment_words=len(segment.words)
            )
            out.words["insertions"] += len(segment.words)
    for index, phrase in enumerate(phrases):
        placed = [s for s in grouped[index] if s.words]
        candidate = [word for s in placed for word in s.words]
        counts, matched = align(phrase.words, candidate)
        out.words.update(counts)
        if placed:
            out.start_errors.append(
                abs(min(s.span.start for s in placed) - phrase.span.start)
            )
            out.end_errors.append(
                abs(max(s.span.end for s in placed) - phrase.span.end)
            )
        else:
            out.timing["phrases_without_candidate"] += 1
        for kind, lo, hi in phrase.critical:
            out.critical_total[kind] += 1
            if lo in matched and all(
                matched.get(i) == matched[lo] + i - lo for i in range(lo, hi)
            ):
                out.critical_hits[kind] += 1


def score_claims(turns, claims, counts):
    unannotated = union_length([s.span for s in claims])
    for turn in turns:
        clipped = [
            (s.person, interval)
            for s in claims
            if (interval := s.span.intersection(turn.span))
        ]
        covered = union_length([interval for _, interval in clipped])
        unannotated -= covered
        if not covered:
            continue
        people = {person for person, _ in clipped}
        if turn.eligible:
            counts["enrolled_identities"] += len(people)
            counts["correct_identities"] += turn.person in people
            counts["enrolled_claimed"] += 1
            if people != {turn.person}:
                counts["wrong"] += 1
            elif 2 * covered < turn.span.length:
                counts["partial"] += 1
            else:
                counts["supported"] += 1
        elif turn.kind == "unknown":
            counts["unknown_claimed"] += 1
            counts["unknown_identities"] += len(people)
        elif turn.kind == "overlap":
            counts["overlap"] += 1
        else:
            counts["excluded_enrolled"] += 1
    counts["unannotated_samples"] += unannotated


def score_speakers(turns, segments, job, threshold, out):
    coverage = out.coverage
    coverage["unannotated_samples"] += job.sample_count - sum(
        t.span.length for t in turns
    )
    coverage["worker_overlap_segments"] += sum(s.status == "overlap" for s in segments)
    for turn in turns:
        if turn.eligible or turn.kind == "unknown":
            category = "eligible" if turn.eligible else "unknown"
            coverage[
                "eligible_enrolled_turns" if turn.eligible else "unknown_turns"
            ] += 1
            if not any(s.span.intersection(turn.span) for s in segments):
                coverage[category + "_turns_without_timed_output"] += 1
        elif turn.kind == "overlap":
            coverage["overlap_turns"] += 1
        else:
            coverage["excluded_enrolled_turns"] += 1
    suggestions = [s for s in segments if s.status == "suggested"]
    score_claims(turns, suggestions, out.suggestions)
    names = [
        s for s in suggestions if threshold is not None and s.similarity >= threshold
    ]
    score_claims(turns, names, out.names)


def unique_fields(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate_reference_field")
    return obj


def evaluate(
    reference: Path, jobs: Path, results: Path, threshold: float | None = None
):
    require(
        threshold is None or (type(threshold) in (float, int) and -1 <= threshold <= 1),
        "invalid_name_threshold",
    )
    require(jobs.is_dir() and results.is_dir(), "missing_input_directory")
    with reference.open("rb") as stream:
        data = stream.read(16 * 1024 * 1024 + 1)
    require(len(data) <= 16 * 1024 * 1024, "reference_limit")
    corpus = json.loads(data, object_pairs_hook=unique_fields)
    require(
        isinstance(corpus, dict)
        and type(corpus.get("version")) is int
        and corpus["version"] == 1
        and corpus.get("referenceKind") in ("authored", "human-held-out")
        and isinstance(corpus.get("recordings"), list)
        and corpus["recordings"],
        "invalid_reference",
    )
    sources = {source: Totals() for source in SOURCES}
    routes = {route: Totals() for route in ROUTES}
    windows = defaultdict(list)
    fingerprints = set()
    capture_routes = {source: {route: Totals() for route in ROUTES} for source in SOURCES}
    for item in corpus["recordings"]:
        require(
            isinstance(item, dict) and item.get("source") in SOURCES,
            "invalid_recording_reference",
        )
        route = item.get("route", "unreported")
        if route is None:
            route = "unreported"
        require(route in ROUTES, "invalid_reference_route")
        key = digest(item.get("jobID"))
        job: Job = load_job(jobs / (key + ".job.json"))
        require(
            job.start_sample is not None and job.source == item["source"],
            "reference_job_identity",
        )
        span = Span(job.start_sample, job.start_sample + job.sample_count)
        windows[
            job.store_id, job.recording_generation, job.continuity_id, job.source
        ].append(span)
        require("phrases" in item, "missing_phrase_reference")
        phrases = (
            None
            if item["phrases"] is None
            else reference_rows(item["phrases"], job, phrases=True)
        )
        turns = reference_rows(item.get("turns"), job, phrases=False)
        out = Totals(recordings=1)
        path = results / (key + ".json")
        try:
            path.lstat()
        except FileNotFoundError:
            out.missing += 1
            full, segments, unlocated = [], [], 0
        else:
            result = load_result(path, job)
            fingerprints.add(naming_fingerprint(result) if "voiceLibraryFingerprint" in result else None)
            full = tokens(result["text"])
            segments, unlocated = segments_for(job, result, full, out.timing)
            out.timing["worker_unplaced_word_events"] += result["unplacedWords"]
        require(
            len(segments) * (len(phrases or []) + len(turns)) <= 2_000_000,
            "alignment_limit",
        )
        if phrases is None:
            out.timing["recordings_without_text_reference"] += 1
        else:
            reference_words = [word for phrase in phrases for word in phrase.words]
            out.lexical_reference_words = len(reference_words)
            out.lexical_edits = lexical_distance(reference_words, full)
            score_phrases(phrases, segments, unlocated, out)
        score_speakers(turns, segments, job, threshold, out)
        sources[job.source].add(out)
        routes[route].add(out)
        capture_routes[job.source][route].add(out)
    for spans in windows.values():
        require(
            union_length(spans) == sum(s.length for s in spans),
            "duplicate_source_samples",
        )
    return {
        "version": 1,
        "reference_kind": corpus["referenceKind"],
        "candidate": "audio_worker_v2",
        "recognition_basis": "full_job_and_time_bounded_phrases",
        "timing_basis": "worker_segment_boundaries",
        "name_basis": "worker_abstains"
        if threshold is None
        else "offline_fixed_threshold",
        "name_threshold": threshold,
        "model_and_enrolment_fingerprint": next(iter(fingerprints)) if len(fingerprints) == 1 else None,
        "sources": {k: v.report() for k, v in sources.items()},
        "routes": {k: v.report() for k, v in routes.items()},
        "capture_routes": {
            source: {route: value.report() for route, value in rows.items() if value.recordings}
            for source, rows in capture_routes.items()
        },
    }


class PrivateArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, '{"error":"invalid_arguments"}\n')


def main():
    parser = PrivateArgumentParser(
        prog="speech_accuracy.score", description=__doc__, allow_abbrev=False
    )
    for name in ("reference", "jobs", "results"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--name-threshold", type=float)
    args = parser.parse_args()
    try:
        report = evaluate(args.reference, args.jobs, args.results, args.name_threshold)
    except (InputError, JobError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 2
    except (OSError, ValueError, TypeError, KeyError, RecursionError):
        print('{"error":"unreadable_input"}', file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
