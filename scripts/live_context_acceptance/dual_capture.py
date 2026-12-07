"""Content-free coverage of a measured interval from newly committed audio manifests."""

import base64
import contextlib
import json
import sqlite3
import time

TRACKS = ("microphone", "system")
TICK = 62_500  # ns per sample of the retained 16 kHz mono tracks
MAX_FRAMES = 1_920_000


def clock_edges(mapping, boot, frames):
    """Decode the native AudioPrivacySampleMap and conservatively bracket its two edges."""
    if not isinstance(mapping, dict) or str(mapping.get("boot", "")).lower() != boot:
        raise ValueError("missing_matching_host_clock")
    data = base64.b64decode(mapping["data"], validate=True)
    if not 1 <= len(data) <= 49_152:
        raise ValueError("invalid_clock_map_size")
    offset = 0

    def varint():
        nonlocal offset
        value = 0
        for shift in range(0, 64, 7):
            if offset == len(data):
                break
            byte = data[offset]
            offset += 1
            if shift == 63 and byte > 1:
                break
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError("invalid_clock_map_integer")

    next_frame = nanos = packets = 0
    first = last = previous_end = previous_uncertainty = None
    while offset < len(data):
        frame, count, delta, uncertainty = (varint() for _ in range(4))
        packets += 1
        if (
            frame != next_frame
            or not 0 < count <= frames - frame
            or packets > 4096
            or (nanos and not delta)
            or uncertainty > 10_000_000
        ):
            raise ValueError("incomplete_packet_clock")
        nanos += delta
        if (
            previous_end is not None
            and abs(nanos - previous_end) > TICK + previous_uncertainty + uncertainty
        ):
            raise ValueError("packet_clock_gap")
        if nanos <= uncertainty or nanos > (1 << 64) - 1 - count * TICK:
            raise ValueError("invalid_host_clock")
        if first is None:
            first = nanos + uncertainty
        previous_end = nanos + count * TICK
        previous_uncertainty = uncertainty
        last = previous_end - uncertainty
        next_frame += count
    if next_frame != frames or first >= last:
        raise ValueError("incomplete_packet_clock")
    return first, last


def connect(path):
    # mode=ro observes the active writer's committed WAL. immutable=1 would omit it.
    path = path.resolve(strict=True)
    with path.open("rb") as source:
        header = source.read(20)
    if header.startswith(b"SQLite format 3\0") and header[18:20] == b"\x02\x02":
        # Keep monitor startup from creating a WAL index in a quiescent database.
        if not all(
            path.with_name(path.name + suffix).is_file() for suffix in ("-wal", "-shm")
        ):
            raise ValueError("quiescent_wal_catalogue")
    connection = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.2)
    connection.execute("PRAGMA query_only=ON")
    connection.execute("PRAGMA trusted_schema=OFF")
    if connection.execute(
        "SELECT type FROM pragma_table_list WHERE schema='main' AND name='audio_media_manifests'"
    ).fetchall() != [("table",)]:
        connection.close()
        raise ValueError("manifest_table_unavailable")
    return connection


def bookmark(path):
    with contextlib.closing(connect(path)) as conn:
        return conn.execute(
            "SELECT coalesce(max(rowid),0) FROM audio_media_manifests"
        ).fetchone()[0]


def catalog(path, after, boot, start, end):
    """Bounded rowid reads; the SELECT never requests paths, labels, PCM or text."""
    slices = {source: [] for source in TRACKS}
    errors = {source: set() for source in TRACKS}
    query = """SELECT json_extract(cast(payload as TEXT),'$.source'),
                      json_extract(cast(payload as TEXT),'$.frameCount'),
                      json_extract(cast(payload as TEXT),'$.sampleRate'),
                      json_extract(cast(payload as TEXT),'$.sourceRanges'),
                      json_extract(cast(payload as TEXT),'$.privacySampleMap')
                 FROM audio_media_manifests WHERE rowid>? ORDER BY rowid LIMIT 2001"""
    with contextlib.closing(connect(path)) as conn:
        deadline = time.monotonic() + 8
        conn.set_progress_handler(lambda: int(time.monotonic() > deadline), 10_000)
        for index, (source, frames, rate, ranges, mapping) in enumerate(
            conn.execute(query, (after,))
        ):
            if index == 2000:
                raise ValueError("manifest_limit")
            if source not in TRACKS:
                continue
            try:
                if rate != 16_000 or not 0 < frames <= MAX_FRAMES:
                    raise ValueError("unsupported_media_format")
                begin, finish = clock_edges(json.loads(mapping or "null"), boot, frames)
                if finish <= start or begin >= end:
                    continue
                origin = None
                batch_cursor = 0
                identity = None
                for entry in json.loads(ranges):
                    sample = entry["source"]
                    key = (sample["recordingGeneration"], sample["continuityID"])
                    if origin is None:
                        origin, identity = sample["startSample"], key
                    if (
                        key != identity
                        or entry["batchStartSample"] != batch_cursor
                        or sample["sampleRate"] != rate
                        or sample["startSample"] != origin + batch_cursor
                        or sample["sampleCount"] <= 0
                    ):
                        raise ValueError("recording_discontinuity")
                    batch_cursor += sample["sampleCount"]
                if batch_cursor != frames:
                    raise ValueError("incomplete_source_range")
                slices[source].append(
                    (identity, origin, origin + frames, begin, finish)
                )
            except (KeyError, TypeError, ValueError):
                errors[source].add("unverified_clock_or_range")
    return {
        source: coverage(slices[source], start, end, errors[source])
        for source in TRACKS
    }


def coverage(slices, start, end, errors=()):
    issues = set(errors)
    if not slices:
        issues.add("no_mapped_recordings")
        return {
            "files": 0,
            "unique_frames": 0,
            "continuous": False,
            "issues": sorted(issues),
        }
    if len({s[0] for s in slices}) != 1:
        issues.add("continuity_changed")
    if min(s[3] for s in slices) > start or max(s[4] for s in slices) < end:
        issues.add("unobserved_window_edges")
    cursor = start
    for begin, finish in sorted((row[3], row[4]) for row in slices):
        if begin > cursor and cursor < end:
            issues.add("unobserved_host_interval")
        cursor = max(cursor, finish)
    # Count overlapped files once on each source's integer sample clock.
    unique = 0
    previous = {}
    for identity, lo, hi, _, _ in sorted(slices):
        last = previous.get(identity, lo)
        if lo > last:
            issues.add("missing_source_samples")
        unique += max(0, hi - max(lo, last))
        previous[identity] = max(last, hi)
    return {
        "files": len(slices),
        "unique_frames": unique,
        "continuous": not issues,
        "issues": sorted(issues),
    }
