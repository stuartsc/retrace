# STORAGE Agent Instructions

Exact native audio playback decodes immutable bytes on a serial utility queue and preserves the signed Int16 converter and buffer size. The 24-bit conversion for staged Apple Lossless replacements is separate. `ExactAudioDecoderTests` compares competing task priorities with an independent AVAudioFile reader on a native queue.

Storage owns local media I/O, HEVC segment writing, screenshot WAL recovery, audio segment files and storage health. Depend on `Shared` protocols and models; database publication remains behind `DatabaseProtocol`.

**Status:** HEVC encoding uses AVAssetWriter/VideoToolbox, interframe compression, default GOP 30, and a synthetic 30 fps encoded timebase. Audio is stored as AAC `.m4a` (16 kHz mono). Encryption is not currently implemented in this module. Performance and monthly storage targets are targets, not measured guarantees.

## Files and ownership

```
Storage/
├── StorageManager.swift                 # StorageProtocol implementation, capture/recovery writer factories
├── StorageModuleError.swift             # Storage-specific errors
├── IncrementalSegmentWriter.swift       # Normal capture writer; lossless WAL before encoding
├── SegmentWriterImpl.swift              # Video-only writer; recovery keeps the original WAL
├── ImageExtractor.swift                 # Frame/image extraction
├── ExactFrameReader.swift               # Exact evidence decoding and typed unavailable states
├── ImageExtractor.swift.bak             # Existing backup; not production source
├── Audio/
│   ├── AACContainerCompactor.swift        # Strict new-file padding removal; unknown profiles unchanged
│   ├── AudioFileDecoder.swift
│   ├── ExactAudioDecoder.swift           # Immutable AAC, 24-bit ALAC and tagged PCM at native sample offsets
│   ├── RecordingPCM.swift                # Exact 16 kHz mono recovery when native AAC is unavailable
│   ├── AudioMediaReplacementWriter.swift # Exclusive verified 24-bit ALAC staging and retained frame mappings
│   └── AudioSegmentWriter.swift
├── FileManager/
│   ├── DirectoryManager.swift
│   └── StorageHealthMonitor.swift
│   └── StorageUsageMonitor.swift        # Bounded periodic metadata scan, categories, volume free space
├── VideoEncoder/
│   ├── HEVCEncoder.swift
│   └── FrameConverter.swift
├── WAL/
│   ├── WALManager.swift                 # Capture persistence, identity map, active/quarantine lifecycle
│   ├── WALFramePayload.swift            # Pixels in one WAL record: LZ4 behind a signature, or raw
│   ├── WALRecoveryReader.swift          # Validated metadata scan and one-frame pixel reads
│   └── RecoveryManager.swift            # Journaled recovery and atomic database publication
└── Tests/
    ├── AACContainerCompactorTests.swift
    ├── AudioEncoderRecoveryTests.swift    # Real writer, encoder faults, disk errors and exact recording bytes
    ├── RecordingPCMTests.swift            # Canonical format, integer equality, malformed files and strict readers
    ├── DirectoryManagerTests.swift
    ├── HEVCEncoderTests.swift
    ├── ExactFrameReaderTests.swift
    ├── ExactWALFrameTests.swift
    ├── StorageManagerTests.swift
    ├── StorageUsageMonitorTests.swift   # Real file, hard-link, symlink, sparse-file and scan lifecycle checks
    ├── WALManagerCompressedPayloadTests.swift # Compressed, raw, mixed, truncated and damaged records in every reader
    ├── WALRecoveryTests.swift
    └── TestLogger.swift
```

The storage root is configurable through `AppPaths`. Screen video lives under `chunks/YYYYMM/DD/{timestampID}` (extensionless MP4); recovery files live under `wal/active_segment_{timestampID}/`. The timestamp-based path ID is distinct from the database `video.id`. Never substitute one for the other.

Strict encoded-frame reads retry a stale image generator once, then reject a timestamp mismatch instead of returning a neighboring capture. Explicitly tolerant playback remains available. `StorageManagerTests` covers this with a real HEVC timestamp gap.

Exact screen evidence uses `ExactFrameReader` and `WALManager.readExactFrame`. Encoded reads create fresh image generators, validate finite sample timestamps and expected dimensions, check source-file stability, and propagate cancellation. WAL evidence requires a conflict-free database frame ID map and a validated record boundary; capture index is never a fallback. Timestamp tolerance is at most the native database's one millisecond precision. The dedicated exact-media tests encode real HEVC samples and write real binary WAL records; these fixtures do not establish installed-app latency.

## Recovery invariants

- Normal capture writes `frames.bin` and `metadata.json`; `frame_id_map.bin` records exact database frame ID to byte offset mappings.
- A record's 36-byte header is the same for raw and compressed pixels. `dataSize == bytesPerRow * height` means raw, as every earlier version wrote. Any other size must carry the `RWZ4` signature and unpack to exactly the raw size; otherwise it is an error, never a short raw frame. The writer falls back to raw when LZ4 fails or saves nothing. LZ4 has no checksum, so a changed byte inside a payload that still unpacks to the right size is not noticed, as with raw pixels.
- A failed append is cut off `frames.bin` again, so the next frame does not follow a partial record. If the cut fails too, the append throws `StorageError.fileWriteFailed` and the pipeline takes that writer out of use.
- `metadata.json` is replaced atomically and written before `frames.bin` exists. One unreadable file makes `listActiveSessions` throw, which stops recovery of every session.
- `HEVCEncoder.finalize()` throws again after a failed close. Returning would make `IncrementalSegmentWriter` delete the recovery folder of a video that was never finished.
- Recovery scans headers and metadata without loading raw pixels. It unpacks each compressed record, one at a time, and treats the first that fails as the damaged tail, so the good frames before it are still published. Encoding reads one validated frame at a time; each output chunk holds at most 150 metadata descriptors. Individual frames have a 256 MiB limit at their raw size, checked before anything is unpacked (including supported 8K BGRA); unsupported or corrupt input is retained.
- Sessions created by the current WALManager belong to live capture and are excluded from `listRecoverableSessions`; `listActiveSessions` remains inclusive for orphan bookkeeping.
- `isLiveSession` reports current-manager ownership, not filesystem presence. Retained incomplete journals must not be mistaken for writers that will append more pixels.
- Recent or old WAL files above 512 MiB are recoverable; size and age alone must never trigger quarantine or deletion.
- `recovery-progress.json` records output identity before encoding, finalized video metadata before database publication, and completion after atomic database commit and successful OCR enqueue. File and directory synchronization persist journal transitions.
- Recovery uses the video-only `createRecoverySegmentWriter()` path. Creating a second raw WAL would cause duplicate recovery after a crash; the original WAL already supplies durability.
- Database publication uses `commitRecoveredFrames`: stable mapped frame IDs, original video path plus frame index, and output video path plus frame index make retry idempotent. Never use second-resolution timestamps to identify frames.
- Partial encoding, corrupt/truncated tails, missing output, failed publication, and failed enqueue retain the source WAL. Complete valid prefixes can be published without deleting a damaged tail.
- The caller that creates coalesced recovery owns its cancellation; passive joiners must not cancel that shared work. Check cancellation before publication, after enqueue before the committed checkpoint, and before source cleanup, including when an enqueue callback consumes cancellation. Retain the WAL and verified output for idempotent retry.
- Do not delete source files or claim success until all encoded output and database mappings are confirmed. Existing quarantine pruning is separate from active recovery; no production files are touched by unit/integration tests.

## Coding and validation

Use async/await and actors for I/O. Keep filesystem, SQLite, decoding and encoding work off the main/UI actor. Log user/action-scoped recovery progress with `Log` and `.storage`; never log screenshot pixels or extracted private content. New user actions require daily metrics under root instructions; this recovery change repairs an existing startup action.

Tests must use real binary WAL files, FileManager, SQLite and media encoding, including a valid sparse WAL above 512 MiB, corrupt/truncated tails, exact identity mapping and interrupted/retried publication. Run focused checks with `swift test --jobs 4 --filter WALRecoveryTests`, coordinating SwiftPM access with other agents. StorageTests also links Database for real integration checks; production Storage depends only on Shared.

Only edit Storage unless an explicit cross-module assignment authorizes a narrow protocol change. Keep this file current when files or recovery semantics change.

HEVC encoder availability, hardware preference and actual usage are separate. Both recording writers explicitly prefer hardware and permit software fallback. `HEVCEncoderTests` exercises native encode/decode with that preference. The standalone VideoToolbox probe in `scripts/audio_storage_audit/mac_media_probe.swift` verifies only its own sessions. AVAssetWriter does not expose that measurement.


The V23 `AACContainerCompactor` removes only zero padding from the specific native
M4A structure accepted by its strict parser, adjusting existing chunk offsets
without decoding/re-encoding or changing packets, priming, metadata or timing.
It runs only before a new writer output is published and before final size is
returned. Unsupported formats are unchanged; denied atomic staging retains a
verified complete original or complete compacted file. Library writer defaults
remain off. The audio-delivery candidate's App-owned policy explicitly enables
new production output and supplies one restart-scoped rollback setting; private
test containers remain off. No historical compaction scan is introduced.
`AACContainerCompactorTests` compares real native packet/cookie/priming data,
decoded PCM and seeks, and checks malformed profiles, symlinks and denied staging.
Component receipts are in `docs/fixtures/repair-20261113-aac`; whole-app integration
acceptance is separate in `docs/audio-delivery-integration-20261113.md`.

`AudioMediaReplacementTests` uses the authored onset corpus to verify every retained 24-bit integer sample across a mid-file removal and a correction two seconds before the cutoff. The storage primitive stages a new media generation. The privacy owner must separately publish the retained mappings, revoke deleted ranges across overlapping files and retire the originals.
