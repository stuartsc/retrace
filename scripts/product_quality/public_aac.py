"""Load the pinned public native AAC export through the production media decoder."""

from __future__ import annotations

from array import array
from collections.abc import Callable
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import wave

from audio_worker import contract
from product_quality import paced_report as paced
from product_quality import public_windows as windows
from speech_accuracy.saved_sentences import decode_json
from speech_accuracy.score import InputError, require

RECEIPT_LIMIT = 32_000
MEDIA_LIMIT = 2 * 1024 * 1024
FRAME_BYTES = 2
START_MS = 1_000
# Actual first/last sample positions from the second pinned public room replay.
# These differ from the 24-clip export. Never infer a missing final window.
# Container timestamps vary on re-encode. Pin the ordered, independently
# decoded public PCM from two native exports instead of those timestamps.
SECOND_NATIVE_SHA256 = "268d71705f66f18386296a14a9c1c350cf2e9ecc79d3449060705b86a8c68745"
SECOND_ROOM_WINDOWS = (
    (0, 240_000), (160_000, 400_320), (320_320, 560_640), (480_640, 720_960),
    (640_960, 881_280), (801_280, 1_041_600), (961_600, 1_201_920),
    (1_121_920, 1_362_240), (1_282_240, 1_522_560), (1_442_560, 1_682_880),
    (1_602_880, 1_843_200), (1_763_200, 2_003_520), (1_923_520, 2_042_135),
)
STORE_ID = "f77e3c9c-c27e-400a-9f7f-18950e74bc77"
GENERATION_ID = "45ef0de7-e043-4c1e-937e-963c796d470b"
CONTINUITY_IDS = {
    "adjacent": "75198012-0fc8-41b6-a790-291eb0b8de6f",
    "room": "3cfdc85c-0abd-4e5d-8c3e-c653663d5474",
}


@dataclass(frozen=True)
class PairedAAC:
    job: contract.Job
    pcm: bytes
    keep_start: int
    keep_end: int


@dataclass(frozen=True)
class _Member:
    start: int
    end: int
    sha256: str
    byte_count: int
    native_pcm: bytes


def _sha256(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def _read(root: Path, name: str, limit: int, digest: str, category: str) -> bytes:
    try:
        return windows.file_bytes(root / name, limit, digest, category)
    except OSError:
        raise InputError(category) from None


def _inventory(root: Path, receipt_sha256: str, pack_digest: str, geometry: dict) -> dict:
    require(stat.S_ISDIR(root.lstat().st_mode), "aac_receipt_directory")
    require(isinstance(receipt_sha256, str) and contract.HEX.fullmatch(receipt_sha256), "aac_receipt_digest")
    data = _read(root, "receipt.json", RECEIPT_LIMIT, receipt_sha256, "aac_receipt_digest")
    receipt = paced.fields(decode_json(data), {
        "version", "packSHA256", "sampleRate", "channels", "pcmFormat", "windows",
    })
    require(paced.integer(receipt["version"]) == 1 and receipt["packSHA256"] == pack_digest
            and paced.integer(receipt["sampleRate"]) == contract.RATE
            and paced.integer(receipt["channels"]) == 1 and receipt["pcmFormat"] == "s16le",
            "aac_receipt_pack")
    expected = {(cohort, index): bounds for cohort, ranges in geometry.items()
                for index, bounds in enumerate(ranges)}
    rows = receipt["windows"]
    require(isinstance(rows, list) and len(rows) == len(expected), "aac_receipt_coverage")
    inventory = {}
    for raw in rows:
        row = paced.fields(raw, {"cohort", "index", "startFrame", "endFrame", "pcm", "media"})
        require(isinstance(row["cohort"], str), "aac_receipt_coverage")
        key = (row["cohort"], paced.integer(row["index"]))
        require(key in expected and key not in inventory, "aac_receipt_coverage")
        bounds = (paced.integer(row["startFrame"]), paced.integer(row["endFrame"]))
        require(bounds == expected[key], "aac_receipt_window")
        inventory[key] = row
    return inventory


def _artifact(root: Path, row: dict, role: str, name: str, limit: int, exact_size: int | None = None) -> tuple[str, bytes]:
    part = paced.fields(row[role], {"file", "bytes", "sha256"})
    size = paced.integer(part["bytes"], least=1, most=limit)
    digest = part["sha256"]
    require(part["file"] == name and isinstance(digest, str) and contract.HEX.fullmatch(digest), "aac_artifact_identity")
    require(exact_size is None or size == exact_size, "aac_artifact_size")
    data = _read(root, name, size, digest, "aac_artifact_digest")
    require(len(data) == size, "aac_artifact_size")
    return digest, data


def _stage_members(root: Path, scratch: Path, inventory: dict, guard: Callable[[], None]) -> dict:
    members = {}
    staged = set()
    for (cohort, index), row in inventory.items():
        guard()
        start, end = row["startFrame"], row["endFrame"]
        name = f"{cohort}-{index:02}"
        # The Swift exporter checks the native AAC track and packet table before
        # recording this exact decoded size and binding both outputs by digest.
        pcm_size = FRAME_BYTES * (end - start)
        _, native_pcm = _artifact(root, row, "pcm", name + ".pcm", pcm_size, exact_size=pcm_size)
        sha256, media = _artifact(root, row, "media", name + ".m4a", MEDIA_LIMIT)
        if sha256 not in staged:
            path = scratch / (sha256 + ".m4a")
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(media)
            staged.add(sha256)
        members[cohort, index] = _Member(start, end, sha256, len(media), native_pcm)
    return members


def _job(cohort: str, start: int, spans: tuple[tuple[int, _Member, int, int], ...]) -> contract.Job:
    start_ms = START_MS + start * 1_000 // contract.RATE
    media = [{
        "sha256": member.sha256,
        "byteCount": member.byte_count,
        "offsetSamples": first - member.start,
        "countSamples": last - first,
        "startMilliseconds": start_ms + (first - start) * 1_000 // contract.RATE,
        "mediaID": _sha256(f"{cohort}:{index}:{member.sha256}".encode("ascii")),
    } for index, member, first, last in spans]
    value = {
        "version": 2,
        "storeID": STORE_ID,
        "source": "microphone",
        "recordingGeneration": GENERATION_ID,
        "continuityID": CONTINUITY_IDS[cohort],
        "startSample": start,
        "startMilliseconds": start_ms,
        "media": media,
    }
    canonical = json.dumps(value, sort_keys=True, separators=(",", ":")).encode("ascii")
    return contract.Job.parse(value, _sha256(canonical))


def _decode(job: contract.Job, scratch: Path, ffmpeg: str, guard: Callable[[], None]) -> bytes:
    guard()
    path = scratch / "decoded.wav"
    contract.decode_window(job, scratch, path, ffmpeg=ffmpeg)
    with wave.open(str(path), "rb") as reader:
        require(reader.getparams()[:3] == (1, FRAME_BYTES, contract.RATE)
                and reader.getnframes() == job.sample_count, "aac_decoded_geometry")
        data = reader.readframes(job.sample_count)
    require(len(data) == FRAME_BYTES * job.sample_count, "aac_decoded_geometry")
    return data


def _verify_native_clock(native: bytes, decoded: bytes) -> None:
    originals, restored = array("h"), array("h")
    originals.frombytes(native)
    restored.frombytes(decoded)
    if sys.byteorder != "little":
        originals.byteswap()
        restored.byteswap()
    anchored = False
    previous = originals[0]
    for expected, actual in zip(originals, restored, strict=True):
        if abs(expected - actual) > 1:
            raise InputError("aac_native_clock")
        # With a one-point tolerance, an adjacent change greater than two
        # excludes both one-frame offsets even if either decoder rounds away
        # from the other. Flat or almost flat media cannot prove that clock.
        if abs(expected - previous) > 2:
            anchored = True
        previous = expected
    require(anchored, "aac_native_clock_ambiguous")


def _decode_original(job: contract.Job, native: bytes, scratch: Path, ffmpeg: str,
                     guard: Callable[[], None]) -> bytes:
    guard()
    # Inspect the uncropped WAV from the same primitive used by decode_window.
    # decode_window itself always writes the requested length, hiding surplus
    # decoded samples from the final AAC packet.
    path = contract._decode_media(job.media[0], scratch, scratch, ffmpeg)
    try:
        with wave.open(str(path), "rb") as reader:
            frames = reader.getnframes()
            # For the pinned native export FFmpeg removes packet padding and
            # yields exactly the Swift receipt's valid sample count.
            require(reader.getparams()[:3] == (1, FRAME_BYTES, contract.RATE)
                    and frames == job.sample_count, "aac_uncropped_geometry")
            data = reader.readframes(frames)
        require(len(data) == FRAME_BYTES * frames, "aac_uncropped_geometry")
    finally:
        path.unlink()
    _verify_native_clock(native, data)
    return data


def _paired(cohort: str, ranges: tuple, members: dict, scratch: Path, ffmpeg: str,
            guard: Callable[[], None]) -> tuple[PairedAAC, ...]:
    decoded = []
    for index, (start, end) in enumerate(ranges):
        member = members[cohort, index]
        job = _job(cohort, start, ((index, member, start, end),))
        decoded.append(_decode_original(job, member.native_pcm, scratch, ffmpeg, guard))

    pairs = []
    reads = windows.read_plan(ranges, "pair_midpoint")
    for index, read in zip(range(0, len(ranges), 2), reads, strict=True):
        first = members[cohort, index]
        spans = ((index, first, read.start, read.end),)
        expected = decoded[index]
        if index + 1 < len(ranges):
            second = members[cohort, index + 1]
            cut = (first.end + second.start) // 2
            spans = ((index, first, read.start, cut), (index + 1, second, cut, read.end))
            expected = (decoded[index][:FRAME_BYTES * (cut - first.start)]
                        + decoded[index + 1][FRAME_BYTES * (cut - second.start):])
        job = _job(cohort, read.start, spans)
        require(job.sample_count == read.end - read.start, "aac_pair_geometry")
        pcm = _decode(job, scratch, ffmpeg, guard)
        require(pcm == expected, "aac_pair_crop")
        pairs.append(PairedAAC(job, pcm, read.keep_start, read.keep_end))
    return tuple(pairs)


def load_aac(root: Path, receipt_sha256: str, ffmpeg: str, workdir: Path,
             guard: Callable[[], None]) -> dict[str, tuple[PairedAAC, ...]]:
    """Verify the complete native export and return production-decoded paired reads.

    ``receipt_sha256`` is the trusted digest of the Swift public export. ``root``
    is read-only. All staging owned by this loader is placed in a fresh private
    subdirectory of ``workdir`` and removed before returning.
    """
    return _load_pinned(root, receipt_sha256, ffmpeg, workdir, guard, windows.PCM_SHA256, windows.WINDOWS)


def load_second_aac(root: Path, receipt_sha256: str, ffmpeg: str, workdir: Path,
                    guard: Callable[[], None]) -> tuple[PairedAAC, ...]:
    """Load only the 23-clip room cohort, including its final single recording."""
    return _load_pinned(root, receipt_sha256, ffmpeg, workdir, guard,
                        paced.ADDITIONAL_PCM_SHA256, {"room": SECOND_ROOM_WINDOWS})["room"]


def _load_pinned(root: Path, receipt_sha256: str, ffmpeg: str, workdir: Path,
                 guard: Callable[[], None], pack_digest: str, geometry: dict) -> dict[str, tuple[PairedAAC, ...]]:
    private = workdir.lstat()
    require(stat.S_ISDIR(private.st_mode) and private.st_uid == os.getuid()
            and private.st_mode & 0o077 == 0, "aac_private_workdir")
    guard()
    inventory = _inventory(root, receipt_sha256, pack_digest, geometry)
    with tempfile.TemporaryDirectory(prefix="public-aac-", dir=workdir) as directory:
        scratch = Path(directory)
        members = _stage_members(root, scratch, inventory, guard)
        if pack_digest == paced.ADDITIONAL_PCM_SHA256:
            native = hashlib.sha256()
            for index in range(len(SECOND_ROOM_WINDOWS)):
                native.update(members["room", index].native_pcm)
            require(native.hexdigest() == SECOND_NATIVE_SHA256, "aac_second_native_digest")
        return {cohort: _paired(cohort, ranges, members, scratch, ffmpeg, guard)
                for cohort, ranges in geometry.items()}
