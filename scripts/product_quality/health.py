"""One bounded, read-only snapshot of native transcription health.

Counts recordings by native source and recording identity. Window membership
uses the latest row start for each recording in the rolling day. Stage counts
can overlap. Global backlog counts indexed queue rows across the whole library.
Resource observations use bounded native minute aggregates from the rolling hour.
"""
from __future__ import annotations

import argparse
from contextlib import closing
from datetime import datetime
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import sys
import time
from typing import BinaryIO, Iterator
import unicodedata


SOURCES = ("microphone", "system")
WINDOWS = {"15m": 900, "1h": 3600, "24h": 86400}
METRICS = (
    "recordings", "probable_quiet_pending", "other_pending", "needs_repair",
    "words", "quality_checked", "context_requested", "context_checked",
    "held_drafts", "words_awaiting_quality", "context_outstanding",
    "quality_promoted", "context_promoted", "pending_without_words", "recorder_marked_blank",
)
TOTAL_BUDGET_SECONDS = 3.0
SQL_LOCK_WAIT_SECONDS = 0.20
COMPARISON_BUDGET_SECONDS = 0.40
LOG_RESERVE_SECONDS = 1.2
MIN_UNIX_SECONDS = -62_135_596_800
MAX_UNIX_SECONDS = 253_402_300_799
BACKLOG_COMPARISON_SECONDS = 86_400
BACKLOG_KEYS = ("pending_rows", "needs_repair_rows")
PENDING_AGES = ("up_to_15m", "over_15m_to_24h", "over_24h_to_7d", "over_7d", "undated_or_invalid", "future")
PENDING_KINDS = ("unclassified_batch", "low_energy_hint", "saved_excerpt", "other_pending")
REPAIR_KINDS = (
    "no_automatic_batch_path", "saved_excerpt", "first_pass_repair_with_words",
    "first_pass_repair_without_words", "other_repair_with_words", "other_repair_without_words",
    "first_pass_repair_unchecked", "other_repair_unchecked",
)
REVIEW_PASSES = ("first_pass", "second_pass", "third_or_later_pass", "unknown_pass")
REVIEW_QUALITY_KINDS = (
    "batched_sentence", "needs_repair", "native_retained_needs_review", "reviewed_excerpt",
    "retained_local", "other_retained_needs_review", "other",
)
REVIEW_REPAIR_KINDS = ("native_first_pass_with_words", "other_with_words", "without_repair_row_words")
REVIEW_CONTEXT_KINDS = ("potential_earlier", "potential_following_only", "no_potential_nearby")
REVIEW_ANCHOR_KINDS = ("saved_raw_start", "canonical_batch_start", "estimated_first_row_start", "unavailable")
MAX_REVIEW_DAYS = 7
REVIEW_NEARBY_MS = 30_000
REVIEW_PATH_BYTES = 4096
NONCANONICAL_BATCH_START = -1
LOG_BYTES_PER_FILE = 1024 * 1024
RESOURCE_ROW_LIMIT = 120
RESOURCE_METADATA_BYTES_PER_ROW = 4096  # Native persistence limit.
SWIFT_DATE_EPOCH_OFFSET = 978307200
RESOURCE_MINUTE_SECONDS = 60
# Wall times come from integer milliseconds. This tolerance only corrects
# floating-point subtraction; it does not admit a millisecond of overlap.
RESOURCE_ROUNDING_SECONDS = 1e-9

# Foundation's whitespacesAndNewlines also includes U+200B, while Python's
# default strip includes the C0 separators U+001C to U+001F.
TRANSCRIPT_WHITESPACE = (
    "\t\n\v\f\r \u0085\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006"
    "\u2007\u2008\u2009\u200a\u200b\u2028\u2029\u202f\u205f\u3000"
)
TRANSCRIPT_SOUND_DELIMITERS = {"(": ")", "[": "]", "*": "*"}
TRANSCRIPT_SOUND_CUES = frozenset({
    "silence", "silent", "blank audio", "blank_audio", "no audio", "no sound", "no speech",
    "background noise", "fire crackling", "water running", "clicking", "door closes", "sighs", "music", "applause",
    "alarm", "background", "beep", "bell", "breathing", "chime", "click", "clapping", "cough", "coughing",
    "crackle", "crackling", "door", "doorbell", "fire", "footstep", "footsteps", "inaudible", "keyboard",
    "knock", "laugh", "laughter", "mouse", "noise", "notification", "ring", "ringing", "sigh", "sound",
    "sounds", "static", "typing", "waves", "wind", "笑", "笑い",
})


# Mirror TranscriptDisplayText.spokenWords' cue rules in the protected
# query process. Only a Boolean returns from this bounded SQLite callback.
def _has_words(text: str | None) -> bool:
    if not text:
        return False
    value = text.strip(TRANSCRIPT_WHITESPACE).lower()
    if value in {"[silence]", "[hallucination]", "[decode_error]", "[blank_audio]",
                 "[no audio]", "[_beg_]"}:
        return False
    if value.startswith("[_tt_") and value.endswith("]"):
        # Swift Character.isNumber sees a digit and its combining marks as
        # one character, including a digit with a keycap variation selector.
        code = value[5:-1]
        if code and code[0].isnumeric() and all(
            c.isnumeric() or unicodedata.category(c).startswith("M") for c in code
        ):
            return False
    if value and value[-1] == TRANSCRIPT_SOUND_DELIMITERS.get(value[0]):
        cue = value[1:-1].strip(TRANSCRIPT_WHITESPACE)
        if cue in TRANSCRIPT_SOUND_CUES:
            return False
    # Foundation's alphanumerics set also includes marks.
    return any(c.isalnum() or (not c.isascii() and unicodedata.category(c).startswith("M")) for c in value)


def _canonical_batch_start(path: str) -> int | None:
    if "\0" in path:
        return None
    # Match the native parser's basename, separator and ASCII digit rules.
    name = path.rsplit("/", 1)[-1]
    match = re.match(r"batch_([0-9]{1,18})_", name)
    return int(match[1]) if match else NONCANONICAL_BATCH_START


# The normal windows and review profile must agree on recording identity,
# readable words and group-level review receipts. Unlinked rows stay distinct.
RECORDING_SQL = "COALESCE(NULLIF(batch_audio_path, ''), audio_path)"
RECORDING_GROUP_SQL = "source, recording, CASE WHEN recording IS NULL OR recording = '' THEN id END"
WINDOW_SCOPE_SQL = """
FROM main.audio_captures INDEXED BY idx_audio_captures_time
WHERE start_time >= :day AND start_time <= :now
  AND source IN ('microphone', 'system')
"""
HAS_WORDS_SQL = """
CASE WHEN typeof(text) = 'text' AND length(CAST(text AS BLOB)) <= 32768
     THEN coalesce(retrace_has_words(CAST(text AS BLOB)), 0) ELSE 0 END
"""
WORDS_SQL = "MAX(has_words AND recording IS NOT NULL AND recording != '')"
QUALITY_CHECKED_SQL = "MAX(pass >= 2 OR instr(flags, ',word_review_v2,') > 0)"
CONTEXT_REQUESTED_SQL = "MAX(instr(flags, ',context_requested_v1,') > 0)"
CONTEXT_CHECKED_SQL = """
MAX(pass >= 3 OR instr(flags, ',context_review_v1,') > 0 OR
    (pass = 2 AND instr(flags, ',word_review_v2,') > 0))
"""
HELD_DRAFT_SQL = """
MAX(has_words AND status = 'needs_repair' AND pass = 1 AND
    instr(flags, ',native_first_pass_pending_v1,') > 0 AND
    instr(flags, ',first_pass_repair_pending_v1,') > 0)
"""

# Count only groups matching the recorder's blank row shape within this scope.
WINDOW_QUERY = f"""
WITH scoped AS MATERIALIZED (
    SELECT id, source, start_time, end_time,
           {RECORDING_SQL} AS recording,
           transcript_status AS status,
           ({HAS_WORDS_SQL}) AS has_words,
           transcription_pass AS pass,
           ',' || COALESCE(quality_flags, '') || ',' AS flags,
           CASE WHEN transcript_status COLLATE BINARY = 'transcribed'
                     AND transcription_pass = 1 AND batch_audio_path IS NULL
                     AND audio_variant COLLATE BINARY = 'raw'
                     AND typeof(audio_path) = 'text' AND audio_path COLLATE BINARY != ''
                     AND quality_flags COLLATE BINARY = 'verified_original_blank_v1'
                     AND text COLLATE BINARY = ''
                     AND typeof(start_time) = 'integer' AND typeof(end_time) = 'integer'
                     AND end_time > start_time
                THEN 1 ELSE 0 END AS blank_marker
    {WINDOW_SCOPE_SQL}
), recordings AS (
    SELECT source, MAX(start_time) AS latest,
           MAX(CASE WHEN recording IS NOT NULL AND recording != ''
                    AND end_time > start_time AND end_time <= :now THEN end_time END) AS saved_end,
           MAX(status = 'pending' AND instr(flags, ',pending_low_energy_v1,') > 0) AS probable_quiet_pending,
           MAX(status = 'pending' AND instr(flags, ',pending_low_energy_v1,') = 0) AS other_pending,
           MAX(status = 'needs_repair') AS needs_repair,
           {WORDS_SQL} AS words,
           MAX(pass = 2 AND has_words) AS quality_promoted,
           MAX(pass = 3 AND has_words) AS context_promoted,
           {QUALITY_CHECKED_SQL} AS quality_checked,
           {CONTEXT_REQUESTED_SQL} AS context_requested,
           {CONTEXT_CHECKED_SQL} AS context_checked,
           {HELD_DRAFT_SQL} AS held_drafts,
           COUNT(*) = 1 AND MAX(blank_marker) AS recorder_marked_blank
    FROM scoped
    GROUP BY {RECORDING_GROUP_SQL}
), periods(label, since) AS (VALUES ('15m', :quarter), ('1h', :hour), ('24h', :day))
SELECT source, label, MAX(latest), MAX(saved_end), count(*), SUM(probable_quiet_pending),
       SUM(other_pending), SUM(needs_repair), SUM(words), SUM(quality_checked),
       SUM(context_requested), SUM(context_checked), SUM(held_drafts),
       SUM(words AND NOT quality_checked), SUM(context_requested AND NOT context_checked),
       SUM(quality_promoted), SUM(context_promoted), SUM(other_pending AND NOT words),
       SUM(recorder_marked_blank)
FROM periods JOIN recordings ON latest >= since
GROUP BY source, label
"""

# Use two time-index seeks per outstanding group. Earlier takes precedence.
# Distinct saved batches can overlap. Source, ordering and spoken words are
# hints here. The native selector also checks origin, current pass and media.
REVIEW_NEARBY_SQL = f"""
SELECT 1 FROM main.audio_captures AS nearby INDEXED BY idx_audio_captures_time
WHERE {{time_bounds}} AND nearby.start_time <= :now
  AND typeof(nearby.start_time) = 'integer' AND typeof(nearby.end_time) = 'integer'
  AND nearby.end_time > nearby.start_time AND nearby.end_time <= :now
  AND nearby.source = r.source AND nearby.transcript_status = 'transcribed'
  AND typeof(nearby.batch_audio_path) = 'text' AND nearby.batch_audio_path != ''
  AND nearby.batch_audio_path != r.recording
  AND ({HAS_WORDS_SQL})
"""
REVIEW_EARLIER_SQL = REVIEW_NEARBY_SQL.format(time_bounds=(
    "nearby.start_time >= r.anchor - :nearby AND nearby.start_time < r.anchor"
))
REVIEW_FOLLOWING_SQL = REVIEW_NEARBY_SQL.format(time_bounds=(
    "nearby.start_time > r.anchor AND nearby.start_time <= r.anchor + :nearby"
))

# The first matching category wins for each group. A saved batch with a
# pass-one sentence wins over a repair row that shares its recording identity.
REVIEW_PROFILE_QUERY = f"""
WITH scoped AS MATERIALIZED (
    SELECT id, source, start_time, {RECORDING_SQL} AS recording,
           transcript_status AS status, ({HAS_WORDS_SQL}) AS has_words,
           transcription_pass AS pass, ',' || COALESCE(quality_flags, '') || ',' AS flags,
           typeof(batch_audio_path) = 'text' AND batch_audio_path != '' AS batched,
           batch_audio_path IS NULL AND typeof(audio_path) = 'text' AND audio_path != ''
               AND transcription_pass = 1 AND transcript_status IS NOT NULL AS raw_path
    {WINDOW_SCOPE_SQL}
), retained_flags AS (
    SELECT *, raw_path AND status = 'needs_review' AS retained_review,
           instr(flags, ',native_first_pass_pending_v1,') > 0 AS native_draft,
           instr(flags, ',windowed_excerpt_without_full_text_v1,') > 0 AS reviewed_excerpt,
           instr(flags, ',retained_local_draft_v1,') > 0 AS retained_local,
           instr(flags, ',first_pass_repair_pending_v1,') > 0 OR
               instr(flags, ',windowed_recording_excerpt_v1,') > 0 AS unfinished
    FROM scoped
), review_rows AS (
    SELECT *, CASE WHEN raw_path AND typeof(start_time) = 'integer' THEN start_time END AS raw_start,
           CASE WHEN retained_review THEN
                CASE WHEN unfinished OR native_draft + reviewed_excerpt + retained_local > 1
                     THEN 'other_retained_needs_review'
                     WHEN native_draft THEN 'native_retained_needs_review'
                     WHEN reviewed_excerpt THEN 'reviewed_excerpt'
                     WHEN retained_local THEN 'retained_local'
                     ELSE 'other_retained_needs_review'
                END
           END AS retained_kind
    FROM retained_flags
), recordings AS (
    SELECT source, recording, MIN(CASE WHEN typeof(start_time) = 'integer' THEN start_time END) AS first_start,
           MIN(raw_start) AS first_raw, MAX(raw_start) AS last_raw,
           MAX(CASE WHEN typeof(pass) = 'integer' THEN pass END) AS highest_pass,
           {WORDS_SQL} AS words, {QUALITY_CHECKED_SQL} AS quality_checked,
           -- Zero wins when any pass-one words lack both junk markers.
           MIN(CASE WHEN pass = 1 AND has_words THEN
                    CASE WHEN status = 'probable_junk' OR instr(flags, ',junk_pattern,') > 0
                         THEN 1 ELSE 0 END
               END) AS pass_one_junk,
           {CONTEXT_REQUESTED_SQL} AS context_requested, {CONTEXT_CHECKED_SQL} AS context_checked,
           {HELD_DRAFT_SQL} AS held_drafts, MAX(status = 'needs_repair' AND has_words) AS repair_words,
           CASE
               WHEN MAX(batched AND pass = 1 AND has_words AND
                        status IN ('transcribed', 'needs_review', 'language_uncertain')) THEN 'batched_sentence'
               WHEN MAX(status = 'needs_repair') THEN 'needs_repair'
               WHEN MAX(retained_review AND has_words) THEN
                    CASE WHEN MIN(retained_kind) = MAX(retained_kind) THEN MAX(retained_kind)
                         ELSE 'other_retained_needs_review' END
               ELSE 'other'
           END AS quality_kind
    FROM review_rows
    GROUP BY {RECORDING_GROUP_SQL}
), parsed AS MATERIALIZED (
    SELECT *, CASE WHEN context_requested AND NOT context_checked AND first_raw IS NULL
                        AND typeof(recording) = 'text'
                        AND length(CAST(recording AS BLOB)) BETWEEN 1 AND :path_bytes
                   THEN retrace_batch_start(CAST(recording AS BLOB)) END AS batch_start
    FROM recordings
), anchor_kinds AS (
    -- A name can predate the window when the first sentence crosses its edge.
    -- Bound this extra lookback while leaving the full 30s around the anchor.
    SELECT *, CASE WHEN context_requested AND NOT context_checked THEN
                CASE WHEN first_raw = last_raw THEN 'saved_raw_start'
                     WHEN first_raw IS NOT NULL THEN 'unavailable'
                     WHEN batch_start BETWEEN :day - :nearby AND first_start THEN 'canonical_batch_start'
                     WHEN batch_start = {NONCANONICAL_BATCH_START} AND first_start IS NOT NULL
                     THEN 'estimated_first_row_start'
                     ELSE 'unavailable' END
              END AS anchor_kind
    FROM parsed
), anchored AS (
    SELECT *, CASE anchor_kind
                   WHEN 'saved_raw_start' THEN first_raw
                   WHEN 'canonical_batch_start' THEN batch_start
                   WHEN 'estimated_first_row_start' THEN first_start
              END AS anchor
    FROM anchor_kinds
), classified AS MATERIALIZED (
    SELECT source,
           CASE WHEN highest_pass >= 3 THEN 'third_or_later_pass'
                WHEN highest_pass = 2 THEN 'second_pass'
                WHEN highest_pass = 1 THEN 'first_pass' ELSE 'unknown_pass' END AS pass_kind,
           CASE WHEN words AND NOT quality_checked THEN quality_kind END AS awaiting_kind,
           CASE WHEN words AND NOT quality_checked THEN
                CASE pass_one_junk WHEN 0 THEN 'unchecked_pass_one_without_junk_flag'
                     WHEN 1 THEN 'unchecked_pass_one_with_junk_flag' END
           END AS unchecked_pass_one_kind,
           CASE WHEN words AND NOT quality_checked AND quality_kind = 'needs_repair' THEN
                CASE WHEN held_drafts THEN 'native_first_pass_with_words'
                     WHEN repair_words THEN 'other_with_words'
                     ELSE 'without_repair_row_words'
                END
           END AS repair_kind,
           anchor_kind,
           CASE WHEN anchor_kind IS NOT NULL THEN
                CASE
                    WHEN anchor IS NULL THEN 'no_potential_nearby'
                    WHEN EXISTS ({REVIEW_EARLIER_SQL}) THEN 'potential_earlier'
                    WHEN EXISTS ({REVIEW_FOLLOWING_SQL}) THEN 'potential_following_only'
                    ELSE 'no_potential_nearby'
                END
           END AS context_kind
    FROM anchored AS r
)
SELECT source, pass_kind, awaiting_kind, unchecked_pass_one_kind, repair_kind, anchor_kind, context_kind, count(*)
FROM classified
GROUP BY source, pass_kind, awaiting_kind, unchecked_pass_one_kind, repair_kind, anchor_kind, context_kind
"""

# Split the same index range used for the global totals. The date bounds also
# keep NULL, nonnumeric and out-of-range starts out of the dated cohorts.
BACKLOG_QUERY = """
SELECT transcript_status, count(*),
       count(CASE WHEN start_time >= :minimum AND start_time < :now THEN 1 END),
       count(CASE WHEN :prior IS NOT NULL AND start_time >= :minimum AND start_time < :prior THEN 1 END),
       count(CASE WHEN :prior IS NOT NULL AND start_time BETWEEN :prior AND :now THEN 1 END)
FROM main.audio_captures INDEXED BY idx_audio_captures_transcript_status
WHERE transcript_status IN ('pending', 'needs_repair')
GROUP BY transcript_status
"""

PROFILE_AGE_SQL = """
CASE
    WHEN typeof(start_time) != 'integer' OR start_time < :minimum OR start_time > :maximum
        THEN 'undated_or_invalid'
    WHEN start_time > :now THEN 'future'
    WHEN start_time >= :quarter THEN 'up_to_15m'
    WHEN start_time >= :day THEN 'over_15m_to_24h'
    WHEN start_time >= :week THEN 'over_24h_to_7d'
    ELSE 'over_7d'
END
"""

# Match the native selector's exact metadata values and batch path predicate.
# Fixed counts avoid sorting. LIMIT -1 OFFSET 0 keeps SQLite from flattening
# the co-routine and evaluating both classifiers again for each of 24 counts.
PENDING_PROFILE_QUERY = f"""
WITH pending AS (
    SELECT {PROFILE_AGE_SQL} AS age,
           CASE
               WHEN quality_flags = 'pending_low_energy_v1' THEN 'low_energy_hint'
               WHEN quality_flags = 'windowed_recording_excerpt_v1' THEN 'saved_excerpt'
               WHEN audio_path LIKE '%batch_%' THEN 'unclassified_batch'
               ELSE 'other_pending'
           END AS kind
    FROM main.audio_captures INDEXED BY idx_audio_captures_transcript_status
    WHERE transcript_status = 'pending'
    LIMIT -1 OFFSET 0
)
SELECT count(*),
""" + ",\n".join(
    f"count(*) FILTER (WHERE age = '{age}' AND kind = '{kind}')"
    for age in PENDING_AGES for kind in PENDING_KINDS
) + "\nFROM pending"

# The automatic selector uses audio_path and SQL LIKE's wildcard underscore.
# Test exact queue metadata before inspecting bounded text.
REPAIR_PROFILE_QUERY = f"""
WITH repairs AS (
    SELECT {PROFILE_AGE_SQL} AS age,
           CASE
               WHEN audio_path IS NULL OR audio_path NOT LIKE '%batch_%' THEN 'no_automatic_batch_path'
               WHEN quality_flags = 'windowed_recording_excerpt_v1' THEN 'saved_excerpt'
               ELSE
                   CASE WHEN instr(',' || COALESCE(quality_flags, '') || ',',
                                   ',first_pass_repair_pending_v1,') > 0
                        THEN 'first_pass_repair' ELSE 'other_repair' END ||
                   CASE WHEN typeof(text) = 'null' THEN '_without_words'
                        WHEN typeof(text) != 'text' OR octet_length(text) > 32768 THEN '_unchecked'
                        ELSE CASE retrace_has_words(CAST(text AS BLOB))
                             WHEN 1 THEN '_with_words' WHEN 0 THEN '_without_words'
                             ELSE '_unchecked' END
                   END
           END AS kind
    FROM main.audio_captures INDEXED BY idx_audio_captures_transcript_status
    WHERE transcript_status = 'needs_repair'
    LIMIT -1 OFFSET 0
)
SELECT count(*),
""" + ",\n".join(
    f"count(*) FILTER (WHERE age = '{age}' AND kind = '{kind}')"
    for age in PENDING_AGES for kind in REPAIR_KINDS
) + "\nFROM repairs"

RESOURCE_QUERY = """
SELECT timestamp,
       CASE WHEN typeof(metadata) != 'text' THEN NULL
            WHEN octet_length(metadata) > :bytes THEN 0
            ELSE CAST(metadata AS BLOB) END
FROM main.daily_metrics INDEXED BY index_daily_metrics_on_type_timestamp
WHERE metricType = 'resource_usage' AND timestamp BETWEEN :hour AND :now
ORDER BY timestamp DESC, rowid DESC
LIMIT :limit
"""


class _DeadlineExceeded(Exception):
    pass


def _check_deadline(deadline: float) -> None:
    if time.monotonic() >= deadline:
        raise _DeadlineExceeded


def _resource_number(value: object) -> float:
    if type(value) not in (int, float):
        raise ValueError
    value = float(value)
    if not math.isfinite(value):
        raise ValueError
    return value


def _resource_optional_number(value: object) -> float | None:
    return None if value is None else _resource_number(value)


def _parse_resource_minute(timestamp: int, metadata: bytes) -> tuple:
    # Swift's Date encoding uses seconds since 2001. SQLite stores Unix
    # milliseconds truncated towards zero.
    minute = json.loads(metadata.decode("utf-8"))
    if abs((_resource_number(minute["timestamp"]) + SWIFT_DATE_EPOCH_OFFSET) * 1000
           - timestamp) > 1.001:
        raise ValueError
    cpu = minute["cpu"]
    elapsed = _resource_number(cpu["elapsedSeconds"])
    sampled = _resource_number(cpu["sampledSeconds"])
    average = _resource_optional_number(cpu.get("cpuPercent"))
    peak = _resource_optional_number(cpu.get("peakCPUPercent"))
    host = _resource_optional_number(minute.get("systemCPUPercent"))
    memory = minute.get("physicalFootprintBytes")
    drops = minute["droppedMinutes"]
    if not 0 <= sampled <= elapsed <= RESOURCE_MINUTE_SECONDS:
        raise ValueError
    if sampled:
        if average is None or peak is None or min(average, peak) < 0:
            raise ValueError
        if average > peak and not math.isclose(average, peak, rel_tol=1e-12):
            raise ValueError
    elif average is not None or peak is not None:
        raise ValueError
    if host is not None and not 0 <= host <= 100:
        raise ValueError
    if memory is not None and (type(memory) is not int or not 0 <= memory < 2**64):
        raise ValueError
    if type(drops) is not int or not 0 <= drops < 2**63:
        raise ValueError
    return elapsed, sampled, average, peak, host, memory, drops


def _resource_cadence(ends: list[float], window: float) -> tuple[float, int]:
    # Receipt cadence is separate from CPU sampling inside a minute.
    cursor = 0.0
    gaps = []
    for end in reversed(ends):
        start = max(0.0, end - RESOURCE_MINUTE_SECONDS)
        if start > cursor:
            gaps.append(start - cursor)
        cursor = max(cursor, end)
    if cursor < window:
        gaps.append(window - cursor)
    return math.fsum(gaps), len(gaps)


def _read_resource_usage(db: sqlite3.Connection, hour_ms: int, now_ms: int, deadline: float) -> dict:
    _check_deadline(deadline)
    table = db.execute("SELECT type FROM main.sqlite_master WHERE name = 'daily_metrics'").fetchone()
    if table != ("table",):
        return {"status": "unavailable", "gaps": ["telemetry_table_missing"]}
    index = db.execute("PRAGMA main.index_xinfo(index_daily_metrics_on_type_timestamp)").fetchmany(4)
    if [column[2:] for column in index] != [
        ("metricType", 0, "BINARY", 1), ("timestamp", 0, "BINARY", 1), (None, 0, "BINARY", 0),
    ]:
        return {"status": "unavailable", "gaps": ["telemetry_index_unavailable"]}
    # octet_length reads the byte size of a column without materialising its
    # payload. Leave telemetry unavailable on SQLite versions without it.
    if sqlite3.sqlite_version_info < (3, 43, 0):
        return {"status": "unavailable", "gaps": ["telemetry_byte_limit_unavailable"]}
    try:
        rows = db.execute(RESOURCE_QUERY, {
            "hour": hour_ms, "now": now_ms, "bytes": RESOURCE_METADATA_BYTES_PER_ROW,
            "limit": RESOURCE_ROW_LIMIT + 1,
        })
    except sqlite3.OperationalError as error:
        _check_deadline(deadline)
        sqlite_error = getattr(sqlite3, "SQLITE_ERROR", 1)
        if getattr(error, "sqlite_errorcode", sqlite_error) != sqlite_error:
            raise
        return {"status": "unavailable", "gaps": ["telemetry_schema_unavailable"]}

    gaps: set[str] = set()
    window = (now_ms - hour_ms) / 1000
    ends: list[float] = []
    app_cpu: list[tuple[float, float, float]] = []
    host_cpu: list[float] = []
    memory: list[tuple[float, int]] = []
    drop_reports: list[int] = []
    rows_read = invalid_rows = oversized_rows = 0
    app_elapsed = 0.0
    next_app_start = next_host_start = window
    app_boundary = app_overlap = host_boundary = host_overlap = 0
    # Keep the newest non-overlapping windows. These aggregates cannot be
    # prorated because they do not record individual sample times.
    for timestamp, metadata in rows:
        _check_deadline(deadline)
        if rows_read == RESOURCE_ROW_LIMIT:
            gaps.add("row_limit")
            break
        rows_read += 1
        if metadata == 0:
            oversized_rows += 1
            continue
        try:
            if type(timestamp) is not int or not isinstance(metadata, bytes):
                raise ValueError
            elapsed, sampled, average, peak, host, footprint, drops = _parse_resource_minute(timestamp, metadata)
        except (ValueError, OverflowError, KeyError, TypeError, AttributeError, RecursionError):
            invalid_rows += 1
            continue

        end = (timestamp - hour_ms) / 1000
        ends.append(end)
        if drops:
            drop_reports.append(drops)
        if footprint is not None:
            memory.append((end, footprint))

        # A startup app window may be shorter than a minute. The host
        # sampler emits only when it measures a full minute to within 1ms.
        if elapsed:
            start = end - elapsed
            if start < -RESOURCE_ROUNDING_SECONDS:
                app_boundary += 1
            elif end > next_app_start + RESOURCE_ROUNDING_SECONDS:
                app_overlap += 1
            else:
                next_app_start = start
                app_elapsed += elapsed
                if sampled:
                    app_cpu.append((sampled, average, peak))

        if host is not None:
            start = end - RESOURCE_MINUTE_SECONDS
            if start < -RESOURCE_ROUNDING_SECONDS:
                host_boundary += 1
            elif end > next_host_start + RESOURCE_ROUNDING_SECONDS:
                host_overlap += 1
            else:
                next_host_start = start
                host_cpu.append(host)

    _check_deadline(deadline)
    cadence_gap, cadence_gap_count = _resource_cadence(ends, window)
    sampled = math.fsum(duration for duration, _, _ in app_cpu)
    for has_gap, label in (
        (not ends, "no_usable_minute_aggregates"),
        (invalid_rows, "malformed_metadata"),
        (oversized_rows, "oversized_metadata"),
        (cadence_gap > 0.001, "cadence_gaps"),
        (app_boundary or host_boundary, "window_edge_aggregates"),
        (app_overlap or host_overlap, "overlapping_aggregates"),
        (sampled < window - 0.001, "app_cpu_sampling_gaps"),
        (len(host_cpu) * RESOURCE_MINUTE_SECONDS < window, "system_cpu_minute_gaps"),
        (len(memory) < len(ends), "app_memory_reading_gaps"),
        (drop_reports, "reported_delivery_drops"),
    ):
        if has_gap:
            gaps.add(label)

    # Scale before summing so even a finite outlier cannot produce infinity.
    max_app_average = max((value for _, value, _ in app_cpu), default=0)
    app_average = None
    if sampled:
        app_average = 0.0
        if max_app_average:
            weight = math.fsum((value / max_app_average) * (duration / sampled)
                               for duration, value, _ in app_cpu)
            app_average = max_app_average * min(1.0, weight)
    return {
        "status": ("partial" if gaps else "ok") if app_cpu or host_cpu or memory else "unavailable",
        "gaps": sorted(gaps),
        "coverage": {
            "window_seconds": window,
            "rows_read": rows_read,
            "valid_minute_aggregates": len(ends),
            "malformed_metadata_rows": invalid_rows,
            "oversized_metadata_rows": oversized_rows,
            "cadence_gap_seconds": cadence_gap,
            "cadence_gap_count": cadence_gap_count,
            "latest_minute_age_seconds": window - ends[0] if ends else None,
            "app_cpu_sampled_seconds": min(window, sampled),
            "app_cpu_unmeasured_seconds": max(0.0, window - sampled),
            "app_cpu_unsampled_seconds_in_accepted_windows": max(0.0, app_elapsed - sampled),
            "app_cpu_window_edge_rows": app_boundary,
            "app_cpu_overlap_rows": app_overlap,
            "system_cpu_window_edge_rows": host_boundary,
            "system_cpu_overlap_rows": host_overlap,
            # Successive values can describe the same drop run. Its start
            # may precede the report window.
            "rows_reporting_delivery_drops": len(drop_reports),
            "largest_reported_delivery_drop_run": max(drop_reports, default=None),
        },
        "app_cpu_one_core_percent": {
            "sample_time_weighted_mean": app_average,
            "peak_sample": max((peak for _, _, peak in app_cpu), default=None),
            "minute_readings": len(app_cpu),
        },
        "system_cpu_whole_machine_percent": {
            "mean_of_measured_minutes": math.fsum(host_cpu) / len(host_cpu) if host_cpu else None,
            "peak_minute_mean": max(host_cpu, default=None),
            "minute_readings": len(host_cpu),
        },
        "app_memory_physical_footprint_bytes": {
            "latest": memory[0][1] if memory else None,
            "latest_age_seconds": window - memory[0][0] if memory else None,
            "peak_sample": max((value for _, value in memory), default=None),
            "point_readings": len(memory),
            "missing_readings_in_valid_aggregates": len(ends) - len(memory),
        },
    }


def _read_queue_profile(db: sqlite3.Connection, now_ms: int, deadline: float, *,
                        query: str, total_key: str, kinds: tuple[str, ...]) -> dict:
    _check_deadline(deadline)
    total, *counts = db.execute(query, {
        "minimum": MIN_UNIX_SECONDS * 1000,
        "maximum": MAX_UNIX_SECONDS * 1000 + 999,
        "now": now_ms,
        "quarter": now_ms - WINDOWS["15m"] * 1000,
        "day": now_ms - WINDOWS["24h"] * 1000,
        "week": now_ms - 7 * WINDOWS["24h"] * 1000,
    }).fetchone()
    _check_deadline(deadline)
    values = iter(counts)
    return {
        "status": "ok",
        total_key: total,
        "age_buckets": {age: {kind: next(values) for kind in kinds} for age in PENDING_AGES},
    }


def _read_pending_profile(db: sqlite3.Connection, now_ms: int, deadline: float) -> dict:
    return _read_queue_profile(db, now_ms, deadline, query=PENDING_PROFILE_QUERY,
                               total_key="pending_rows", kinds=PENDING_KINDS)


def _read_repair_profile(db: sqlite3.Connection, now_ms: int, deadline: float) -> dict:
    if sqlite3.sqlite_version_info < (3, 43, 0):
        return {"status": "sqlite_upgrade_required"}
    return _read_queue_profile(db, now_ms, deadline, query=REPAIR_PROFILE_QUERY,
                               total_key="needs_repair_rows", kinds=REPAIR_KINDS)


def _read_review_profile(db: sqlite3.Connection, now_ms: int, deadline: float, review_days: int) -> dict:
    _check_deadline(deadline)
    sources = {
        source: {
            "recordings": 0,
            "recordings_by_highest_saved_pass": dict.fromkeys(REVIEW_PASSES, 0),
            "words_awaiting_quality": 0,
            "words_awaiting_quality_by_kind": dict.fromkeys(REVIEW_QUALITY_KINDS, 0),
            "words_awaiting_quality_repair_by_kind": dict.fromkeys(REVIEW_REPAIR_KINDS, 0),
            "unchecked_pass_one_without_junk_flag": 0,
            "unchecked_pass_one_with_junk_flag": 0,
            "context_outstanding": 0,
            "context_outstanding_by_neighbor": dict.fromkeys(REVIEW_CONTEXT_KINDS, 0),
            "context_outstanding_by_anchor": {
                anchor: dict.fromkeys(REVIEW_CONTEXT_KINDS, 0) for anchor in REVIEW_ANCHOR_KINDS
            },
        }
        for source in SOURCES
    }
    for source, stage, awaiting, unchecked, repair, anchor, context, count in db.execute(REVIEW_PROFILE_QUERY, {
        "day": now_ms - review_days * WINDOWS["24h"] * 1000,
        "now": now_ms,
        "nearby": REVIEW_NEARBY_MS,
        "path_bytes": REVIEW_PATH_BYTES,
    }):
        counts = sources[source]
        counts["recordings"] += count
        counts["recordings_by_highest_saved_pass"][stage] += count
        if awaiting is not None:
            counts["words_awaiting_quality"] += count
            counts["words_awaiting_quality_by_kind"][awaiting] += count
        if unchecked is not None:
            counts[unchecked] += count
        if repair is not None:
            counts["words_awaiting_quality_repair_by_kind"][repair] += count
        if context is not None:
            counts["context_outstanding"] += count
            counts["context_outstanding_by_neighbor"][context] += count
            counts["context_outstanding_by_anchor"][anchor][context] += count
    _check_deadline(deadline)
    return {"status": "ok", "sources": sources}


def _read_window_sources(db: sqlite3.Connection, as_of_ms: int, deadline: float) -> dict:
    sources = {
        source: {
            "latest_age_seconds": None,
            "last_recording_end_age_seconds": None,
            "windows": {label: dict.fromkeys(METRICS, 0) for label in WINDOWS},
        }
        for source in SOURCES
    }
    _check_deadline(deadline)
    parameters = {
        "now": as_of_ms,
        "quarter": as_of_ms - WINDOWS["15m"] * 1000,
        "hour": as_of_ms - WINDOWS["1h"] * 1000,
        "day": as_of_ms - WINDOWS["24h"] * 1000,
    }
    for source, label, latest, saved_end, *counts in db.execute(WINDOW_QUERY, parameters):
        sources[source]["windows"][label] = dict(zip(METRICS, (count or 0 for count in counts)))
        if label == "24h":
            sources[source]["latest_age_seconds"] = (as_of_ms - latest) / 1000
            if saved_end is not None:
                sources[source]["last_recording_end_age_seconds"] = (as_of_ms - saved_end) / 1000
    return sources


def _previous_review_windows(db: sqlite3.Connection, prior: int, deadline: float) -> dict | None:
    """Drop an expensive comparison before sacrificing the current sample or privacy check."""
    start = time.monotonic()
    limit = min(start + COMPARISON_BUDGET_SECONDS, deadline - LOG_RESERVE_SECONDS)
    if start >= limit:
        return None
    interrupted = False

    def stop() -> int:
        nonlocal interrupted
        interrupted = time.monotonic() >= limit
        return int(interrupted)

    db.set_progress_handler(stop, 1000)
    try:
        earlier = _read_window_sources(db, prior, limit)
        _check_deadline(limit)
    except _DeadlineExceeded:
        return None
    except sqlite3.OperationalError:
        if interrupted:
            return None
        raise
    finally:
        db.set_progress_handler(lambda: int(time.monotonic() >= deadline), 1000)
    return {"as_of_ms": prior, "sources": {key: data["windows"] for key, data in earlier.items()}}


def _read_database(database: Path, now_ms: int, deadline: float, *, privacy_only: bool = False,
                   prior_as_of_ms: int | None = None, profile_pending: bool = False,
                   profile_repairs: bool = False, profile_reviews: bool = False,
                   review_days: int = 1) -> dict:
    _check_deadline(deadline)
    uri = database.absolute().as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True, timeout=SQL_LOCK_WAIT_SECONDS)) as db:
        db.set_progress_handler(lambda: int(time.monotonic() >= deadline), 1000)
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        db.execute("BEGIN")

        # This schema lookup pins the read transaction before any content probe.
        _check_deadline(deadline)
        privacy = db.execute(
            "SELECT type FROM main.sqlite_master WHERE name = ? COLLATE NOCASE",
            ("retrace_audio_privacy_interval",),
        ).fetchone()
        if privacy is not None:
            if privacy != ("table",):
                return {"status": "database_unavailable"}
            if db.execute("SELECT 1 FROM main.retrace_audio_privacy_interval "
                          "WHERE state IS NOT 'cancelled' LIMIT 1").fetchone():
                return {"status": "privacy_blocked"}

        if privacy_only:
            return {"status": "ok"}
        if profile_pending:
            return _read_pending_profile(db, now_ms, deadline)
        # SQLite permits malformed TEXT. Passing it directly to Python can
        # abort every count before the callback gets a chance to check it.
        encoding = db.execute("PRAGMA encoding").fetchone()[0]

        def check_words(raw: bytes) -> bool | None:
            try:
                return _has_words(raw.decode(encoding))
            except UnicodeDecodeError:
                return None

        db.create_function("retrace_has_words", 1, check_words, deterministic=True)
        if profile_repairs:
            return _read_repair_profile(db, now_ms, deadline)
        if profile_reviews:
            def check_batch_start(raw: bytes) -> int | None:
                try:
                    return _canonical_batch_start(raw.decode(encoding))
                except UnicodeDecodeError:
                    return None

            db.create_function("retrace_batch_start", 1, check_batch_start, deterministic=True)
            return _read_review_profile(db, now_ms, deadline, review_days)
        sources = _read_window_sources(db, now_ms, deadline)

        _check_deadline(deadline)
        backlog = dict.fromkeys(BACKLOG_KEYS, 0)
        before_now = dict.fromkeys(BACKLOG_KEYS, 0)
        before_prior = dict.fromkeys(BACKLOG_KEYS, 0)
        from_prior = dict.fromkeys(BACKLOG_KEYS, 0)
        backlog_parameters = {"minimum": MIN_UNIX_SECONDS * 1000, "now": now_ms, "prior": prior_as_of_ms}
        for status, total, baseline, older, recent in db.execute(BACKLOG_QUERY, backlog_parameters):
            key = status + "_rows"
            backlog[key] = total
            before_now[key] = baseline
            before_prior[key] = older
            from_prior[key] = recent
        dated_backlog = {"as_of_ms": now_ms, "before_observation": before_now}
        if prior_as_of_ms is not None:
            dated_backlog["relative_to_previous"] = {
                "as_of_ms": prior_as_of_ms, "before_observation": before_prior,
                "at_or_after_observation": from_prior,
            }
        _check_deadline(deadline)
        ages = [item["latest_age_seconds"] for item in sources.values()
                if item["latest_age_seconds"] is not None]
        result = {
            "status": "ok",
            "latest_age_seconds": min(ages, default=None),
            "sources": sources,
            "global_backlog": backlog,
            "dated_backlog": dated_backlog,
            "resource_usage": _read_resource_usage(db, now_ms - WINDOWS["1h"] * 1000, now_ms, deadline),
        }
        if prior_as_of_ms is not None:
            # Read current receipts for recording rows inside the earlier windows.
            earlier = _previous_review_windows(db, prior_as_of_ms, deadline)
            _check_deadline(deadline)
            if earlier is not None:
                result["previous_review_windows"] = earlier
        return result


# Retrace's file logger uses an ISO timestamp, level, category and file:line.
# Match the message from its beginning. Arbitrary text elsewhere in a log line
# cannot contribute a count.
LOG_LINE = re.compile(
    rb"^\[(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?"
    rb"(?:Z|[+-]\d\d:\d\d))\] (?P<emitter>\[[^\]\r\n]+\] \[[^\]\r\n]+\] "
    rb"[A-Za-z0-9_.-]+):\d+ - "
)
AUDIO_MANAGER_ERROR = "[❌ ERROR] [Processing] AudioProcessingManager.swift".encode("utf-8")
AUDIO_MANAGER_MESSAGE = b"[AudioProcessingManager] "
AUDIO_PERSISTENCE_FALLBACK = b"Raw audio persistence failed; using immediate legacy fallback"
AUDIO_PERSISTENCE_ERRORS = {
    b"Failed to save raw batch audio: ": "media_save_failures",
    b"Failed to insert raw batch DB record: ": "pending_row_registration_failures",
    b"Immediate batch transcription failed: ": "immediate_transcription_errors",
}
AUDIO_COMPLETE = re.compile(
    rb"\[AudioRefinement\] Complete: attempted=(\d{1,9}) deferred=(\d{1,9}) "
    rb"kept=(\d{1,9}) skipped=(\d{1,9}) (\d{1,9}) refined, "
    rb"(\d{1,9}) failed, \d{1,9} sentences"
)
CONTEXT_COMPLETE = re.compile(
    rb"\[ContextualRefinement\] Complete: attempted=(\d{1,9}) deferred=(\d{1,9}) "
    rb"(?:kept=(\d{1,9}) )?"
    rb"(\d{1,9}) refined, (\d{1,9}) skipped, (\d{1,9}) failed, \d{1,9} sentences"
)
LIVE_STATE = re.compile(
    rb"\[LiveDraft\] source=(?:microphone|system) state=(interrupted|resourcePressure)"
    rb"(?: reason=[^\r\n]*)?"
)
LIVE_OVERFLOW = re.compile(rb"\[LiveDraft\] Preview overflow phase=recogniser packetFrames=\d{1,9}")
NATIVE_DRAFT = re.compile(
    rb"\[NativeDraft\] source=(microphone|system) stage=(proof|lookup|save|analyser|queue) outcome=([a-z_]{1,24})"
)
NATIVE_DRAFT_OUTCOMES = {
    b"proof": {
        b"disabled", b"provider_missing", b"save_missing", b"audio_missing", b"mapping_missing",
        b"mapping_split", b"mapping_incomplete", b"ineligible", b"eligible",
    },
    b"lookup": {
        b"disabled", b"no_admission", b"windowed", b"unavailable", b"pressure", b"interrupted",
        b"cancelled", b"request_failed", b"input_timeout", b"ack_timeout", b"interval_gap",
        b"unsliceable", b"empty", b"covered",
    },
    b"queue": {b"full"},
    b"save": {
        b"windowed", b"proof_expired", b"media_changed", b"reader_missing", b"decode_failed",
        b"reader_busy", b"read_budget", b"privacy_check", b"verification_failed",
        b"provider_failed", b"no_result", b"empty", b"invalid", b"stale_row", b"cancelled",
        b"write_failed", b"committed",
    },
    b"analyser": {b"finalise_failed"},
}
GOVERNOR_DENIED = re.compile(
    rb"\[Governor\] Work denied: reason=(audioPacing|measurementsUnavailable|cpuBudget|"
    rb"systemBusy|resourcePressure|activeUse|systemDeferral|closed) waiting=\d{1,5} kinds=([a-zA-Z,]{1,1024})"
)
GOVERNOR_REVIEW = re.compile(
    rb"\[Governor\] Automatic audio review (started|released|revoked)"
    rb"(?: reason=([A-Za-z]{1,24}))?(?: elapsedMs=(\d{1,12}))?"
)
# Mirror BackgroundProcessingGovernor.AutomaticReviewEndReason and reviewTurnBudget.
REVIEW_REVOCATION_REASONS = (
    "liveSpeech", "input", "thermalOrMemory", "measurement", "systemBusy",
    "timeout", "spool", "explicit", "deferral", "shutdown", "caller",
)
REVIEW_TURN_BUDGET_MS = 15_000
# Only a fixed vocabulary survives. A gate decision is made before the
# transaction that either stores new wording or records a retained reading.
INITIAL_READING = re.compile(
    rb"\[AudioRevision\] stage=firstPass reason=(initial|flagged|empty|bounds) "
    rb"before=0 after=\d{1,4} matched=0 coveragePct=na modelConfidencePct=(?:na|100|\d\d?)"
)
REVISION_CHECK = re.compile(
    rb"\[AudioRevision\] stage=(preview|firstPass|quality|context) reason=([a-zA-Z]{1,24}) "
    rb"before=\d{1,4} after=\d{1,4} matched=\d{1,4} "
    rb"coveragePct=(?:na|100|\d\d?) modelConfidencePct=(?P<confidence>na|100|\d\d?) gate=(?P<gate>keep|eligible)"
)
REVISION_REASONS = {
    b"keep": {b"bounds", b"empty", b"flagged", b"confidence", b"repetition", b"protectedTerm",
              b"loss", b"unsupported", b"masking"},
    b"eligible": {b"initial", b"equivalent", b"extensionAccepted", b"correction",
                  b"corroboratedCorrection", b"corroboratedExtension", b"corroboratedTiming"},
}
RECEIPT_ERROR = re.compile(rb"\[AudioRevision\] outcome=review_receipt_(failed|deferred)")
READ_BUDGET = re.compile(
    rb"\[(AudioRefinement|ContextualRefinement)\] phase=(selection|recording|context) "
    rb"reason=read_budget_exceeded outcome=deferred"
)
PREVIEW_SUMMARY = re.compile(
    rb"\[PERF\] audio\.live\.(microphone|system)\.(cold|warm|rollover|windowedFallback)\."
    rb"(sample_to_callback|sample_to_append|append_to_partial|partial_to_draw|sample_to_draw)_ms "
    rb"n=(\d{1,3}) total=(\d{1,12}) latest=(\d{1,10}\.\d)ms p50=(\d{1,10}\.\d)ms "
    rb"p95=(\d{1,10}\.\d)ms min=(\d{1,10}\.\d)ms max=(\d{1,10}\.\d)ms"
)


def _record_review_permit(line: bytes, start: int, counts: dict) -> bool:
    event = GOVERNOR_REVIEW.fullmatch(line, start)
    if not event:
        return False
    state, reason, elapsed_ms = event.groups()
    # Bare events remain countable in older logs. Detailed fields have the
    # exact shape emitted by the native governor for that event.
    if reason is not None or elapsed_ms is not None:
        if state == b"revoked" and reason is not None and elapsed_ms is not None:
            key = reason.decode("ascii")
            if key not in REVIEW_REVOCATION_REASONS:
                return False
            counts["review_revocations_by_reason"][key] += 1
            if key == "timeout" and int(elapsed_ms) >= REVIEW_TURN_BUDGET_MS:
                counts["review_turn_budget_exhaustions"] += 1
        elif state == b"released" and reason is None and elapsed_ms is not None:
            elapsed = int(elapsed_ms)
            releases = counts["review_release_elapsed_ms"]
            releases["samples"] += 1
            releases["at_least_15s"] += int(elapsed >= REVIEW_TURN_BUDGET_MS)
            releases["max"] = elapsed if releases["max"] is None else max(releases["max"], elapsed)
        else:
            return False
    counts["review_permits"][state.decode("ascii")] += 1
    return True


def _record_audio_manager_error(line: bytes, start: int, counts: dict) -> bool:
    if line.startswith(AUDIO_PERSISTENCE_FALLBACK, start):
        if len(line) != start + len(AUDIO_PERSISTENCE_FALLBACK):
            return False
        counts["fallback_invocations"] += 1
        return True
    for marker, key in AUDIO_PERSISTENCE_ERRORS.items():
        if line.startswith(marker, start):
            if not line[start + len(marker):].strip():
                return False
            counts[key] += 1
            return True
    return True


def _record_log_event(line: bytes, prefix: re.Match[bytes], counts: dict, age: float) -> bool:
    start = prefix.end()
    if line.startswith(AUDIO_MANAGER_MESSAGE, start) and prefix["emitter"] == AUDIO_MANAGER_ERROR:
        return _record_audio_manager_error(line, start + len(AUDIO_MANAGER_MESSAGE), counts["audio_persistence"])
    if line.startswith(b"[NativeDraft]", start) and prefix["emitter"].startswith(b"[INFO] [Processing] "):
        draft = NATIVE_DRAFT.fullmatch(line, start)
        if not draft or draft[3] not in NATIVE_DRAFT_OUTCOMES[draft[2]]:
            return False
        source, stage, outcome = (value.decode("ascii") for value in draft.groups())
        # An acknowledged lookup may have words or be empty. Only save records a commit.
        outcomes = counts.setdefault("native_draft", {}).setdefault(source, {}).setdefault(stage, {})
        outcomes[outcome] = outcomes.get(outcome, 0) + 1
        return True
    if line.startswith(b"[Governor] Automatic audio review ", start):
        return _record_review_permit(line, start, counts)
    if line.startswith(b"[AudioRevision] stage=", start):
        # The first reading with no earlier wording is measured, never gated.
        # These observations cannot prove that a database write succeeded.
        initial = INITIAL_READING.fullmatch(line, start)
        if initial:
            reason = initial[1].decode("ascii")
            readings = counts["initial_readings"]
            readings[reason] = readings.get(reason, 0) + 1
            return True
        check = REVISION_CHECK.fullmatch(line, start)
        if not check or check[2] not in REVISION_REASONS[check["gate"]]:
            return False
        if check[1] == b"preview" and (check["confidence"] != b"na" or check[2] in (b"confidence", b"flagged")):
            return False
        if check[2] in {b"corroboratedCorrection", b"corroboratedExtension"} and check[1] != b"quality":
            return False
        if check[2] == b"corroboratedTiming" and check[1] != b"context":
            return False
        if check[2] == b"correction" and check[1] not in (b"quality", b"context"):
            return False
        stage = counts["revision_checks"][check[1].decode("ascii")]
        reasons = stage["kept" if check["gate"] == b"keep" else "eligible"]
        reason = check[2].decode("ascii")
        reasons[reason] = reasons.get(reason, 0) + 1
        return True
    if line.startswith(b"[AudioRevision] outcome=review_receipt_", start):
        receipt = RECEIPT_ERROR.fullmatch(line, start)
        if not receipt:
            return False
        counts["review_receipt_errors"][receipt[1].decode("ascii")] += 1
        return True
    if line.startswith(b"[PERF] audio.live.", start):
        match = PREVIEW_SUMMARY.fullmatch(line, start)
        if not match:
            return False
        n, total = int(match[4]), int(match[5])
        latest, median, p95, low, high = map(float, match.groups()[5:])
        if not (0 < n <= min(200, total) and low <= median <= p95 <= high and low <= latest <= high):
            return False
        # App summaries cover overlapping, rolling samples. Never combine
        # percentiles or count the rotated copy as another observation.
        scope = (match[1] + b"." + match[2]).decode("ascii")
        metric = match[3].decode("ascii")
        group = counts["preview_summaries"].setdefault(scope, {})
        if metric not in group or age < group[metric]["age_seconds"]:
            group[metric] = {"age_seconds": age, "samples": n, "latest_ms": latest,
                             "p50_ms": median, "p95_ms": p95}
        return True
    if line.startswith(b"[AudioRefinement] Complete:", start):
        match = AUDIO_COMPLETE.fullmatch(line, start)
        bucket = counts["audio_refinement"]
        keys = ("attempted", "deferred", "kept", "skipped", "refined", "failed")
    elif line.startswith(b"[ContextualRefinement] Complete:", start):
        match = CONTEXT_COMPLETE.fullmatch(line, start)
        bucket = counts["contextual_refinement"]
        keys = ("attempted", "deferred", "kept", "refined", "skipped", "failed")
    else:
        state = LIVE_STATE.fullmatch(line, start)
        if state:
            key = "interruptions" if state[1] == b"interrupted" else "resource_pressure"
            counts["live_draft"][key] += 1
        elif LIVE_OVERFLOW.fullmatch(line, start):
            counts["live_draft"]["overflows"] += 1
        elif budget := READ_BUDGET.fullmatch(line, start):
            stage = "quality" if budget[1] == b"AudioRefinement" else "context"
            phase = budget[2].decode("ascii")
            phases = counts["read_budget_by_phase"][stage]
            if phase in phases:
                counts["read_budget_exceeded"] += 1
                phases[phase] += 1
        elif line.startswith(b"[Governor] ", start):
            denial = GOVERNOR_DENIED.fullmatch(line, start)
            if denial and b"localAudioRefinement" in denial[2].split(b","):
                # The governor logs the whole queue. This is not the duration
                # of a hold or proof that a specific lane was denied for it.
                reasons = counts["denials_with_review_waiting"]
                key = denial[1].decode("ascii")
                reasons[key] = reasons.get(key, 0) + 1
        return True
    if match is None:
        return False
    bucket["completions"] += 1
    for key, value in zip(keys, match.groups()):
        bucket[key] += int(value or 0)
    return True


def _open_log(path: Path) -> BinaryIO:
    # Never follow a symlink or block on a FIFO supplied in place of a log.
    descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    return os.fdopen(descriptor, "rb")


def _complete_lines(handle: BinaryIO, size: int, gaps: set[str]) -> Iterator[bytes]:
    remaining = min(size, LOG_BYTES_PER_FILE)
    offset = size - remaining
    handle.seek(offset)
    if offset:
        remaining -= len(handle.readline(remaining))
    while remaining:
        line = handle.readline(remaining)
        if not line.endswith(b"\n"):
            gaps.add("incomplete_line")
            break
        remaining -= len(line)
        yield line[:-1]


def _read_logs(directory: Path, now: float, deadline: float) -> dict:
    fields = ("completions", "attempted", "deferred", "refined", "skipped", "failed", "kept")
    counts = {
        "audio_refinement": dict.fromkeys(fields, 0),
        "contextual_refinement": dict.fromkeys(fields, 0),
        "audio_persistence": dict.fromkeys((*AUDIO_PERSISTENCE_ERRORS.values(), "fallback_invocations"), 0),
        "live_draft": dict.fromkeys(("interruptions", "resource_pressure", "overflows"), 0),
        "preview_summaries": {},
        "read_budget_exceeded": 0,
        "read_budget_by_phase": {
            "quality": {"selection": 0, "recording": 0},
            "context": {"selection": 0, "recording": 0, "context": 0},
        },
        "denials_with_review_waiting": {},
        "review_permits": dict.fromkeys(("started", "released", "revoked"), 0),
        "review_revocations_by_reason": dict.fromkeys(REVIEW_REVOCATION_REASONS, 0),
        "review_turn_budget_exhaustions": 0,
        "review_release_elapsed_ms": {"samples": 0, "at_least_15s": 0, "max": None},
        "initial_readings": {},
        "revision_checks": {stage: {"kept": {}, "eligible": {}}
                            for stage in ("preview", "firstPass", "quality", "context")},
        "review_receipt_errors": {"failed": 0, "deferred": 0},
    }
    gaps: set[str] = set()
    seen = set()
    coverage = []
    entries_in_hour = False
    oldest_required = now - WINDOWS["1h"]
    for name in ("retrace.log", "retrace.old.log"):
        _check_deadline(deadline)
        try:
            with _open_log(directory / name) as handle:
                info = os.fstat(handle.fileno())
                if not stat.S_ISREG(info.st_mode):
                    gaps.add("log_unreadable")
                    continue
                identity = (info.st_dev, info.st_ino)
                if identity in seen:
                    gaps.add("rotation_during_read")
                    continue
                seen.add(identity)
                oldest = None
                for line in _complete_lines(handle, info.st_size, gaps):
                    _check_deadline(deadline)
                    prefix = LOG_LINE.match(line)
                    if prefix is None:
                        continue
                    try:
                        iso_timestamp = prefix[1].decode("ascii").replace("Z", "+00:00")
                        timestamp = datetime.fromisoformat(iso_timestamp).timestamp()
                    except (ValueError, OverflowError, OSError):
                        gaps.add("invalid_timestamp")
                        continue
                    if timestamp <= now:
                        oldest = timestamp if oldest is None else min(oldest, timestamp)
                    if oldest_required <= timestamp <= now:
                        entries_in_hour = True
                        if not _record_log_event(line, prefix, counts, now - timestamp):
                            gaps.add("malformed_event")
        except FileNotFoundError:
            if name == "retrace.log":
                gaps.add("current_log_missing")
            continue
        except OSError:
            gaps.add("log_unreadable")
            continue

        if oldest is not None:
            coverage.append(oldest)
        if info.st_size > LOG_BYTES_PER_FILE and (oldest is None or oldest > oldest_required):
            gaps.add("byte_limit")
    if not coverage:
        gaps.add("no_timestamped_log")
    elif min(coverage) > oldest_required:
        gaps.add("hour_start_not_covered")
    elif not entries_in_hour:
        gaps.add("no_entries_in_hour")
    status = "unavailable" if not coverage else ("partial" if gaps else "ok")
    return {"status": status, "gaps": sorted(gaps), **counts}


def _collect(database: Path, log_directory: Path | None, *, now: float | None = None,
             prior_as_of_ms: int | None = None, profile_pending: bool = False,
             profile_repairs: bool = False, profile_reviews: bool = False,
             review_days: int | None = None) -> dict:
    """Collect counters without exposing paths, transcripts or log payloads."""
    selected_profiles = sum((profile_pending, profile_repairs, profile_reviews))
    if selected_profiles > 1:
        return {"status": "invalid_profile"}
    if review_days is not None and (
        not profile_reviews or type(review_days) is not int or not 1 <= review_days <= MAX_REVIEW_DAYS
    ):
        return {"status": "invalid_profile"}
    deadline = time.monotonic() + TOTAL_BUDGET_SECONDS
    now = time.time() if now is None else now
    if not math.isfinite(now) or not MIN_UNIX_SECONDS <= now <= MAX_UNIX_SECONDS:
        return {"status": "invalid_time"}
    try:
        now_ms = math.floor(now * 1000)
        if (type(prior_as_of_ms) is not int or prior_as_of_ms < MIN_UNIX_SECONDS * 1000
                or not 0 < now_ms - prior_as_of_ms <= BACKLOG_COMPARISON_SECONDS * 1000):
            prior_as_of_ms = None
        result = _read_database(database, now_ms, deadline - SQL_LOCK_WAIT_SECONDS,
                                prior_as_of_ms=prior_as_of_ms, profile_pending=profile_pending,
                                profile_repairs=profile_repairs, profile_reviews=profile_reviews,
                                review_days=review_days or 1)
        if result["status"] == "ok":
            if not selected_profiles:
                if log_directory is None:
                    raise ValueError
                result["logs"] = _read_logs(log_directory, now, deadline - SQL_LOCK_WAIT_SECONDS)
            # The first read transaction deliberately pins its snapshot.
            # Catch a hold committed while aggregating or checking logs in a
            # fresh read transaction. This is an as-of check, not a lease.
            fence = _read_database(database, now_ms, deadline, privacy_only=True)
            if fence["status"] != "ok":
                return fence
    except _DeadlineExceeded:
        return {"status": "deadline_exceeded"}
    except (sqlite3.Error, OSError, ValueError) as error:
        if getattr(error, "sqlite_errorcode", None) == getattr(sqlite3, "SQLITE_INTERRUPT", 9) or (
            time.monotonic() >= deadline - SQL_LOCK_WAIT_SECONDS
        ):
            return {"status": "deadline_exceeded"}
        return {"status": "database_unavailable"}

    return result


def collect(database: Path, log_directory: Path | None, *, now: float | None = None,
            prior_as_of_ms: int | None = None, profile_pending: bool = False,
            profile_repairs: bool = False, profile_reviews: bool = False,
            review_days: int | None = None) -> dict:
    """Deny file writes at OS level. SQLite RO alone can recreate missing WAL sidecars."""
    child = """
import json, runpy, sys
from pathlib import Path
database, logs, now, prior_as_of_ms, profile_pending, profile_repairs, profile_reviews, review_days = json.load(sys.stdin)
probe = runpy.run_path(sys.argv[1])['_collect']
result = probe(Path(database), Path(logs) if logs is not None else None,
               now=now, prior_as_of_ms=prior_as_of_ms, profile_pending=profile_pending,
               profile_repairs=profile_repairs, profile_reviews=profile_reviews, review_days=review_days)
print(json.dumps(result, allow_nan=False))
"""
    command = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny file-write*)(deny network*)",
               sys.executable, "-I", "-B", "-c", child, str(Path(__file__).resolve())]
    try:
        arguments = [str(database), str(log_directory) if log_directory is not None else None,
                     now, prior_as_of_ms, profile_pending, profile_repairs, profile_reviews, review_days]
        run = subprocess.run(command, input=json.dumps(arguments).encode(),
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             timeout=TOTAL_BUDGET_SECONDS + 1, check=True, env={"PATH": "/usr/bin:/bin"})
        return json.loads(run.stdout)
    except subprocess.TimeoutExpired:
        return {"status": "deadline_exceeded"}
    except (OSError, ValueError, subprocess.SubprocessError):
        # There is deliberately no unsandboxed fallback for installed data.
        return {"status": "protected_probe_unavailable"}


def _parse_review_days(value: str) -> int:
    try:
        days = int(value)
        if 1 <= days <= MAX_REVIEW_DAYS:
            return days
    except ValueError:
        pass
    raise argparse.ArgumentTypeError(f"expected an integer from 1 to {MAX_REVIEW_DAYS}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", type=Path, required=True)
    parser.add_argument("--log-directory", type=Path)
    profiles = parser.add_mutually_exclusive_group()
    profiles.add_argument("--profile-pending", action="store_true", help="report only pending queue counts by age")
    profiles.add_argument("--profile-repairs", action="store_true", help="report only repair queue counts by age")
    profiles.add_argument("--profile-reviews", action="store_true", help="report only review groups")
    parser.add_argument("--review-days", type=_parse_review_days, metavar=f"1..{MAX_REVIEW_DAYS}",
                        help="rolling days to include with --profile-reviews (default: 1)")
    args = parser.parse_args()
    if args.review_days is not None and not args.profile_reviews:
        parser.error("--review-days requires --profile-reviews")
    if args.log_directory is None and not (args.profile_pending or args.profile_repairs or args.profile_reviews):
        parser.error("--log-directory is required without a queue profile")
    result = collect(args.database, args.log_directory, profile_pending=args.profile_pending,
                     profile_repairs=args.profile_repairs, profile_reviews=args.profile_reviews,
                     review_days=args.review_days)
    print(json.dumps(result, sort_keys=True))
    return 0 if result["status"] == "ok" else 1


if __name__ == "__main__":
    raise SystemExit(main())
