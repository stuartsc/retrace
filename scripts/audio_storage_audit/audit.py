"""Report audio allocation and source coverage for one page of a V23 library snapshot."""

import argparse
from collections import defaultdict
from contextlib import ExitStack, closing
from dataclasses import asdict, dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import stat
import struct
import time
from uuid import UUID

TRACKS = ("microphone", "system")
MAX_ID = 2**63 - 1
MAX_ROWS = 512
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
APPLE_EPOCH = 978_307_200
RECOVERY_PATH = re.compile(
    r"(?:audio/[0-9]{4}/[0-9]{2}/[0-9]{2}/)?"
    r"batch_([1-9][0-9]{0,18})_(microphone|system)_"
    r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}_recovery\.wav"
)
RECOVERY_HEADER = struct.Struct("<4sI4s4sIHHIIHH4sI4sI")
MAX_RECOVERY_PCM_BYTES = 960_000 * 2


class AuditError(ValueError):
    """A content-free reason a snapshot could not be audited."""


@dataclass
class Track:
    captureRows: int = 0
    rowsWithoutMediaPath: int = 0
    referencedPaths: int = 0
    regularFiles: int = 0
    allocatedBytes: int = 0
    aacAllocatedBytes: int = 0
    recoveryPCMFiles: int = 0
    recoveryPCMAllocatedBytes: int = 0
    multipleCaptureReferences: int = 0
    missingOrUnsafeFiles: int = 0
    pathsWithoutManifest: int = 0
    manifestFiles: int = 0
    mappedFileFrames: int = 0
    uncoveredFileFrames: int = 0
    allChannelZeroCaptureFiles: int = 0
    allChannelZeroCaptureAllocatedBytes: int = 0
    blankRetirementsMeasured: int = 0
    blankFilesSharingExtents: int = 0
    blankStagingAllocatedBytesRetired: int = 0
    blankVolumeObservations: int = 0
    latestObservedVolumeFreeChange: int | None = None
    overlappingSourceCopyFrames: int = 0
    sourceGapFramesWithinSample: int = 0


def snapshot_stamp(path):
    info = path.lstat()
    if path != path.resolve() or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise AuditError("invalid_snapshot_database")
    if any(os.path.lexists(str(path) + ext) for ext in ("-wal", "-shm", "-journal")):
        raise AuditError("snapshot_has_transaction_sidecars")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


def database(stack, path, deadline):
    initial = snapshot_stamp(path)

    def check_stability():
        if initial != snapshot_stamp(path):
            raise AuditError("snapshot_changed")

    stack.callback(check_stability)
    db = stack.enter_context(
        closing(
            sqlite3.connect(
                path.as_uri() + "?mode=ro&immutable=1", uri=True, timeout=0.1
            )
        )
    )
    db.execute("PRAGMA trusted_schema=OFF")
    db.execute("PRAGMA query_only=ON")
    db.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024)
    db.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
    return db


def ordinary_tables(db, required):
    for name, columns in required.items():
        rows = db.execute(
            "SELECT type FROM pragma_table_list WHERE schema='main' AND name=?", (name,)
        ).fetchall()
        actual = {
            r[0] for r in db.execute("SELECT name FROM pragma_table_info(?)", (name,))
        }
        if rows != [("table",)] or not set(columns.split()) <= actual:
            raise AuditError("unsupported_schema")


def uuid(value):
    if not isinstance(value, str) or len(value) != 36:
        raise ValueError("invalid UUID")
    return str(UUID(value))


def integer(value, minimum, maximum):
    if type(value) is not int or not minimum <= value <= maximum:
        raise ValueError("invalid range")
    return value


def media_parts(value):
    if not isinstance(value, str) or len(value.encode()) > 2048:
        return ()
    parts = value.split("/")
    if (
        len(parts) < 2
        or parts[0] != "audio"
        or not value.endswith((".m4a", ".aac"))
        or "\\" in value
        or "\0" in value
        or any(p in ("", ".", "..") for p in parts)
    ):
        return ()
    return parts


def recovery_source(path):
    if isinstance(path, str) and len(path) <= 160:
        match = RECOVERY_PATH.fullmatch(path)
        if match and int(match[1]) <= MAX_ID:
            return match[2]
    return None


def recovery_frames(fd, size):
    """Match Storage/Audio/RecordingPCM.swift without reading the samples."""
    pcm_bytes = size - RECOVERY_HEADER.size
    if not 2 <= pcm_bytes <= MAX_RECOVERY_PCM_BYTES or pcm_bytes % 2:
        return None
    expected = RECOVERY_HEADER.pack(
        b"RIFF", size - 8, b"WAVE", b"fmt ", 16, 1, 1, 16_000, 32_000, 2, 16,
        b"RTp1", 0, b"data", pcm_bytes,
    )
    if os.pread(fd, RECOVERY_HEADER.size, 0) == expected:
        return pcm_bytes // 2
    return None


def media_stat(root_fd, parts, recovery):
    with ExitStack() as stack:
        parent = root_fd
        try:
            for component in parts[:-1]:
                parent = os.open(component, DIR_FLAGS, dir_fd=parent)
                stack.callback(os.close, parent)
            info = os.stat(parts[-1], dir_fd=parent, follow_symlinks=False)
            if not stat.S_ISREG(info.st_mode):
                return None, None
            if not recovery:
                return info, None
            if info.st_nlink != 1:
                return None, None
            fd = os.open(
                parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent
            )
            stack.callback(os.close, fd)
            opened = os.fstat(fd)
            if (
                not stat.S_ISREG(opened.st_mode) or opened.st_nlink != 1
                or (opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino)
            ):
                return None, None
            frames = recovery_frames(fd, opened.st_size)
            checked = os.fstat(fd)
            if (
                frames is None
                or (checked.st_size, checked.st_mtime_ns, checked.st_ctime_ns, checked.st_nlink)
                != (opened.st_size, opened.st_mtime_ns, opened.st_ctime_ns, opened.st_nlink)
            ):
                return None, None
            return checked, frames
        except OSError:
            return None, None


def manifest(db, path, native):
    """Compare the manifest's bytes with its stored hash and its indexed ranges."""
    if db is None:
        return None
    rows = db.execute(
        """SELECT id,payload_digest,CASE WHEN length(payload)<=65536 THEN payload END
           FROM audio_media_manifests WHERE relative_path=? LIMIT 2""",
        (path,),
    ).fetchall()
    if not rows:
        return None
    if len(rows) != 1:
        raise ValueError("nonunique manifest")
    mid, digest, payload = rows[0]
    if not isinstance(payload, bytes) or hashlib.sha256(payload).digest() != digest:
        raise ValueError("invalid manifest digest")
    value = json.loads(payload)
    if (
        uuid(value["id"]) != uuid(mid)
        or uuid(value["nativeStoreID"]) != native
        or value["source"] not in TRACKS
        or value["relativePath"] != path
        or value["sampleRate"] != 16000
        or not re.fullmatch(r"[a-f0-9]{64}", value["sha256"])
    ):
        raise ValueError("invalid manifest identity")
    frames = integer(value["frameCount"], 1, 16000 * 3600)
    ranges = value["sourceRanges"]
    if not isinstance(ranges, list) or not 1 <= len(ranges) <= 256:
        raise ValueError("invalid range count")
    indexed = db.execute(
        """SELECT ordinal,recording_generation,continuity_id,start_sample,end_sample,
                  approximate_origin,batch_start_sample FROM audio_media_ranges
           WHERE manifest_id=? ORDER BY ordinal LIMIT 257""",
        (mid,),
    ).fetchall()
    if len(indexed) != len(ranges):
        raise ValueError("incomplete range index")
    spans = []
    per_clock = defaultdict(list)
    mapped = previous_end = 0
    for ordinal, (item, row) in enumerate(zip(ranges, indexed)):
        source = item["source"]
        length = integer(source["sampleCount"], 1, 960000)
        start = integer(source["startSample"], 0, MAX_ID - length)
        offset = integer(item["batchStartSample"], previous_end, frames - length)
        generation, continuity = (
            uuid(source["recordingGeneration"]),
            uuid(source["continuityID"]),
        )
        origin = source["approximateOrigin"]
        if type(origin) not in (int, float) or not math.isfinite(origin):
            raise ValueError("invalid clock")
        clock = origin + APPLE_EPOCH
        if (
            source["sampleRate"] != 16000
            or (row[0], uuid(row[1]), uuid(row[2]), row[3], row[4], row[6])
            != (ordinal, generation, continuity, start, start + length, offset)
            or type(row[5]) not in (int, float)
            or not math.isclose(row[5], clock, rel_tol=0, abs_tol=1e-6)
        ):
            raise ValueError("range index mismatch")
        spans.append(((generation, continuity), clock, start, start + length))
        per_clock[generation, continuity].append((start, start + length, clock))
        previous_end, mapped = offset + length, mapped + length
    for intervals in per_clock.values():
        intervals.sort()
        if any(
            left[1] > right[0] or left[2] != right[2]
            for left, right in zip(intervals, intervals[1:])
        ):
            raise ValueError("conflicting mapping within file")
    zero = value.get("originalZeroCoverage")
    if zero is not None:
        if (not isinstance(zero, dict)
                or integer(zero.get("version"), 1, 1) != 1
                or zero.get("track") != value["source"]
                or len(ranges) != 1 or mapped != frames
                or zero.get("samples") != ranges[0]["source"]
                or ranges[0]["batchStartSample"] != 0):
            raise ValueError("invalid all-channel zero coverage")
        original = zero["originalFormat"]
        integer(original["sampleRate"], 8000, 384000)
        integer(original["channels"], 1, 32)
    return value["source"], frames, mapped, spans, zero is not None, value["sha256"]


def tally_coverage(track, groups):
    for intervals in groups.values():
        ordered = sorted(intervals)
        end = ordered[0][0]
        for lo, hi in ordered:
            track.sourceGapFramesWithinSample += max(0, lo - end)
            track.overlappingSourceCopyFrames += max(0, min(end, hi) - lo)
            end = max(end, hi)


def audit(root: Path, limit: int = 128, before: int = MAX_ID) -> dict:
    if not 1 <= limit <= MAX_ROWS or not 0 <= before <= MAX_ID:
        raise AuditError("invalid_page_bounds")
    root = root.absolute()
    try:
        if root != root.resolve() or not root.is_dir():
            raise AuditError("invalid_snapshot_root")
        with ExitStack() as stack:
            root_fd = os.open(root, DIR_FLAGS)
            stack.callback(os.close, root_fd)
            deadline = time.monotonic() + 8
            db = database(stack, root / "retrace.db", deadline)
            ordinary_tables(
                db,
                {
                    "audio_captures": "id source audio_path batch_audio_path",
                    "schema_migrations": "version",
                    "evidence_store": "storeID source identity",
                },
            )
            if db.execute(
                "SELECT upper(type),pk FROM pragma_table_info('audio_captures') WHERE name='id'"
            ).fetchone() != ("INTEGER", 1):
                raise AuditError("unsupported_capture_key")
            if db.execute("SELECT max(version) FROM schema_migrations").fetchone() != (
                23,
            ):
                raise AuditError("unsupported_native_version")
            stores = db.execute(
                "SELECT storeID FROM evidence_store WHERE source='native' AND identity='native' LIMIT 2"
            ).fetchall()
            if len(stores) != 1:
                raise AuditError("invalid_store_identity")
            native = uuid(stores[0][0])
            ctx_path = root / "context/context.db"
            if ctx_path.parent.is_symlink() or ctx_path.is_symlink():
                raise AuditError("invalid_snapshot_database")
            ctx = database(stack, ctx_path, deadline) if ctx_path.exists() else None
            if ctx is not None:
                ordinary_tables(
                    ctx,
                    {
                        "context_metadata": "singleton native_store_id",
                        "audio_media_manifests": "id relative_path payload_digest payload",
                        "audio_media_ranges": "manifest_id ordinal recording_generation continuity_id start_sample end_sample approximate_origin batch_start_sample",
                    },
                )
                if ctx.execute("PRAGMA application_id").fetchone()[
                    0
                ] != 1381253976 or ctx.execute("PRAGMA user_version").fetchone()[
                    0
                ] not in range(2, 6):
                    raise AuditError("unsupported_context_version")
                identities = ctx.execute(
                    "SELECT native_store_id FROM context_metadata WHERE singleton=1 LIMIT 2"
                ).fetchall()
                if len(identities) != 1 or uuid(identities[0][0]) != native:
                    raise AuditError("context_store_mismatch")
            rows = db.execute(
                "SELECT id,source,audio_path,batch_audio_path FROM audio_captures WHERE id<=? ORDER BY id DESC LIMIT ?",
                (before, limit + 1),
            ).fetchall()
            has_retirements = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='retrace_verified_blank'").fetchone()
            retirements = {}
            if has_retirements and rows:
                ordinary_tables(db, {"retrace_verified_blank": "row_id path digest extent_shared staging_allocated free_change"})
                keys = [row[0] for row in rows[:limit]]
                marks = ",".join("?" for _ in keys)
                for rid, path, digest, shared, allocated, change in db.execute(
                    f"SELECT row_id,path,digest,extent_shared,staging_allocated,free_change FROM retrace_verified_blank WHERE row_id IN ({marks})",
                    keys,
                ):
                    if recovery_source(path) or shared is None or allocated is None:
                        continue
                    integer(shared, 0, 1)
                    integer(allocated, 0, MAX_ID)
                    if change is not None:
                        integer(change, -MAX_ID, MAX_ID)
                    if path in retirements or not isinstance(digest, str) or re.fullmatch("[a-f0-9]{64}", digest) is None:
                        raise AuditError("invalid_allocation_receipt")
                    retirements[path] = (rid, digest, shared, allocated, change)
            return summarise(root_fd, ctx, native, rows, limit, deadline, retirements)
    except AuditError:
        raise
    except (
        sqlite3.Error,
        OSError,
        ValueError,
        TypeError,
        OverflowError,
        RuntimeError,
    ) as error:
        raise AuditError("snapshot_unreadable_or_malformed") from error


def summarise(root_fd, ctx, native, rows, limit, deadline, retirements):
    tracks = {source: Track() for source in TRACKS}
    newest_observation = {}
    row_sources = {row[0]: row[1] for row in rows[:limit]}
    refs = defaultdict(list)
    media = {}
    unsafe = other = 0
    for _, source, audio, batch in rows[:limit]:
        if source in tracks:
            tracks[source].captureRows += 1
            tracks[source].rowsWithoutMediaPath += not audio and not batch
        else:
            other += 1
        for path in {audio, batch} - {None, ""}:
            recovery = recovery_source(path)
            parts = path.split("/") if recovery else media_parts(path)
            if parts:
                refs[path].append(source)
                media[path] = (parts, recovery)
            else:
                unsafe += 1
    groups = {source: defaultdict(list) for source in TRACKS}
    origins = {}
    ambiguous = invalid = 0
    unassigned = {}
    infos = {}
    aliases = defaultdict(int)
    for path in refs:
        if time.monotonic() > deadline:
            raise AuditError("snapshot_read_budget_exhausted")
        info, _ = infos[path] = media_stat(root_fd, *media[path])
        if info:
            aliases[info.st_dev, info.st_ino] += 1
    for path, references in refs.items():
        if time.monotonic() > deadline:
            raise AuditError("snapshot_read_budget_exhausted")
        info, recovery_frame_count = infos[path]
        _, recovery = media[path]
        try:
            proof = manifest(ctx, path, native)
        except (KeyError, TypeError, ValueError, OverflowError, RecursionError):
            invalid += 1
            proof = None
        sources = set(references)
        if recovery:
            sources.add(recovery)
        if proof:
            sources.add(proof[0])
            if recovery and proof[1] != recovery_frame_count:
                invalid += 1
                proof = None
        if (
            len(sources) != 1
            or references[0] not in tracks
            or (info and (info.st_nlink != 1 or aliases[info.st_dev, info.st_ino] > 1))
        ):
            ambiguous += 1
            if info:
                unassigned[info.st_dev, info.st_ino] = (info.st_blocks * 512, recovery)
            continue
        name = references[0]
        track = tracks[name]
        track.referencedPaths += 1
        track.multipleCaptureReferences += len(references) > 1
        if info:
            track.regularFiles += 1
            allocated = info.st_blocks * 512
            track.allocatedBytes += allocated
            if recovery:
                track.recoveryPCMFiles += 1
                track.recoveryPCMAllocatedBytes += allocated
            else:
                track.aacAllocatedBytes += allocated
        else:
            track.missingOrUnsafeFiles += 1
        if proof is None:
            track.pathsWithoutManifest += 1
            continue
        _, frames, mapped, spans, all_zero, digest = proof
        if all_zero and not recovery:
            track.allChannelZeroCaptureFiles += 1
            receipt = retirements.get(path)
            if receipt:
                rid, measured_digest, shared, allocated, change = receipt
                if digest != measured_digest or row_sources[rid] != name or (not shared and allocated != 0):
                    raise AuditError("invalid_allocation_receipt")
                track.blankRetirementsMeasured += 1
                track.blankFilesSharingExtents += shared
                track.blankStagingAllocatedBytesRetired += allocated
                if change is not None:
                    track.blankVolumeObservations += 1
                    if rid > newest_observation.get(name, 0):
                        newest_observation[name] = rid
                        track.latestObservedVolumeFreeChange = change
            if info:
                track.allChannelZeroCaptureAllocatedBytes += info.st_blocks * 512
        track.manifestFiles += 1
        track.mappedFileFrames += mapped
        track.uncoveredFileFrames += frames - mapped
        for clock_key, origin, lo, hi in spans:
            key = (name, clock_key)
            if key in origins and origins[key] != origin:
                raise AuditError("conflicting_source_clock")
            origins[key] = origin
            groups[name][clock_key].append((lo, hi))
    for name, track in tracks.items():
        tally_coverage(track, groups[name])
    return {
        "version": 1,
        "rowsRead": min(limit, len(rows)),
        "otherSourceRows": other,
        "nextMaxRowID": rows[limit][0] if len(rows) > limit else None,
        "manifestStoreAvailable": ctx is not None,
        "tracks": {name: asdict(track) for name, track in tracks.items()},
        "unassignedPaths": ambiguous,
        "unassignedAllocatedBytes": sum(allocated for allocated, _ in unassigned.values()),
        "unassignedRecoveryPCMAllocatedBytes": sum(
            allocated for allocated, recovery in unassigned.values() if recovery
        ),
        "invalidPathReferences": unsafe,
        "invalidManifestPaths": invalid,
        "verifiedBlankEligibleBytes": 0,
        "blankEvidence": {
            "preEncodeZeroAllOriginalChannels": "observedForReportedFiles" if any(t.allChannelZeroCaptureFiles for t in tracks.values()) else "unavailableInV23",
            "healthySourceClock": "unproven",
            "allReferences": "unverified",
            "readersDrained": "unverified",
            "mediaContent": "unverified",
        },
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--snapshot-root", type=Path, required=True)
    parser.add_argument("--limit", type=int, default=128)
    parser.add_argument("--max-row-id", type=int, default=MAX_ID)
    args = parser.parse_args()
    try:
        print(
            json.dumps(
                audit(args.snapshot_root, args.limit, args.max_row_id), sort_keys=True
            )
        )
    except AuditError as error:
        print(json.dumps({"error": str(error)}))
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
