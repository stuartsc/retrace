# PROCESSING Agent Instructions

You are responsible for the **Processing** module of Retrace. Your job is to implement text extraction from captured frames using Vision framework OCR and the Accessibility API, plus local audio transcription/refinement.

**Status**: ✅ Vision OCR and Accessibility API fully implemented. Audio transcription is implemented with whisper.cpp integration, buffering, sentence segmentation, recall-first quality policy, enhancement retry, backfill, and contextual refinement.

## Your Directory

```
Processing/
├── Accessibility/
│   └── AccessibilityService.swift
├── Audio/
│   ├── AudioBackfillManager.swift
│   ├── AudioBufferManager.swift
│   ├── AudioContextualRefinementManager.swift
│   ├── AudioEnhancer.swift
│   ├── AudioProcessingManager.swift
│   ├── AudioRefinementManager.swift
│   ├── AudioSpeechActivityPolicy.swift
│   ├── AudioStoragePolicy.swift
│   ├── AudioTranscriptQualityPolicy.swift
│   ├── AudioTranscriptionRetryPipeline.swift
│   ├── TranscriptRevisionQuality.swift # Compare proposed text with saved words and report content-free measurements
│   ├── MockTranscriptionService.swift
│   ├── NativeSpeechTranscriptionService.swift
│   ├── NativeStreamingSpeechService.swift
│   ├── SentenceSegmenter.swift
│   ├── ReviewModelLoader.swift  # Verify pinned Turbo bytes for scheduled CPU encoder reuse
│   └── WhisperCppTranscriptionService.swift
├── OCR/
│   ├── FullFrameOCRCache.swift
│   ├── OCRTileCache.swift
│   ├── RegionOCRMerger.swift
│   ├── RegionOCRResult.swift
│   ├── TileChangeDetector.swift
│   ├── TileGridConfig.swift
│   ├── TileOCRProcessor.swift
│   └── VisionOCR.swift
├── Tests/
│   ├── Fixtures/
│   │   └── WhisperTimedWords/
│   │       ├── authored.wav
│   │       ├── provenance.json
│   │       └── reference.txt
│   ├── _future/
│   │   ├── AccessibilityTests.swift
│   │   └── VisionOCRTests.swift
│   ├── AudioEnhancementPolicyTests.swift
│   ├── AudioProcessingBackpressureTests.swift
│   ├── AudioProcessingFreshnessTests.swift
│   ├── AudioRefinementSchedulingPolicyTests.swift
│   ├── AudioSpeechActivityPolicyTests.swift
│   ├── AudioStoragePolicyTests.swift
│   ├── AudioTranscriptionCompletenessPolicyTests.swift
│   ├── FrameProcessingWakeSignalTests.swift
│   ├── FrameProcessingSourceReadinessTests.swift
│   ├── HistoricalOCREvidenceTests.swift
│   ├── NativeSpeechTranscriptionServiceTests.swift
│   ├── NativeFirstPassPersistenceTests.swift
│   ├── TestLogger.swift
│   ├── VisionOCRIncrementalTests.swift
│   └── WhisperModelResidencyTests.swift
├── TextMerger/
│   └── TextMerger.swift
├── FrameProcessingQueue.swift
├── FrameProcessingWakeSignal.swift
├── ProcessingManager.swift
└── URLExtractor.swift
```

## Protocols You Must Implement

### 1. `ProcessingProtocol` (from `Shared/Protocols/ProcessingProtocol.swift`)
- Retained-frame OCR with saved metadata; separately requested live Accessibility extraction
- Processing queue management
- Configuration

### 2. `OCRProtocol` (from `Shared/Protocols/ProcessingProtocol.swift`)
- Vision framework text recognition

### 3. `AccessibilityProtocol` (from `Shared/Protocols/ProcessingProtocol.swift`)
- Permission checking
- Text extraction from AX tree

## Current Implementation

- Recovery candidate: `FrameProcessingQueue` registers manual, fresh and historical demand before claiming SQLite work and shares the App governor with audio. Deferred history cannot occupy the only OCR worker; cancellation returns a claim to pending without consuming a retry. `Shared/Models/FrameProcessingLane.swift` and Database's indexed lane queries are coordinated by root. One native job owns a permit until it exits.
- `Tests/AudioBufferTimingTests.swift` checks that PCM batch end times include the final packet duration, shutdown flushes only an unsaved tail, and a second flush cannot duplicate retained overlap. It does not establish a new exact sample-clock or non-overlapping storage contract.
- `AudioBatch.sourceRanges` carries only validated native microphone PCM identity. Adjacent packets coalesce only within the same recording generation, continuity interval and origin; legacy gaps stay unmapped. At most 256 ranges are retained, preserving newest valid provenance. `sourceMappingIncomplete` explicitly discloses omitted or malformed mapping through the persisted callback, even if no ranges remain. Internal byte coordinates preserve valid tails until malformed prefixes age out. Five-second overlap and shutdown flush clip both batch and source offsets. Wall-clock timestamps remain approximate. `AudioBufferSourceRangeTests` covers those offsets, bounds, recovery, discontinuities, malformed identities and shutdown reuse.
- `AudioProcessingManager` optionally joins a `PersistedAudioBatchReceipt` callback only after canonical AAC and its raw pending row commit. Configure its handler before processing starts. Stop joins accepted registration; callback errors retain the recording and expose the separate sticky `hasPersistedBatchCallbackFailure`. The receipt itself does not prove AAC seeking or grant access: App owns current-file verification and sidecar registration. `PersistedAudioBatchCallbackTests` uses private SQLite and authored PCM through the native AAC writer/decoder to cover publication order, joined stop, failure preservation and legacy packets without invented lineage.

- `ProcessingManager` routes saved/captured-frame extraction through a private `RetainedFrameTextExtractor` actor whose only input is retained pixels, saved metadata and OCR configuration. It cannot query live Accessibility; the separately named live-AX APIs remain explicit. Flattened OCR and chrome text are derived from the same ordered regions used for geometry and offsets.
- Complete retained extractions are ordered through cancellation-aware task chaining. Actor reentrancy must not mix previous pixels with a concurrently updated OCR cache or saturate cooperative threads with parallel synchronous Vision waits. Parallel-worker regression fixtures change separate amounts and decisions on real rasterised screens.
- `VisionOCR` uses Apple's Vision framework, an accurate full-frame cache and bounded native-pixel region crops. Expand changed crops to cover complete cached text regions before invalidation. Preserve coordinate transforms and the actual row stride for each frame.
- Full-frame and incremental OCR both disable language correction to preserve identifiers. The incremental crop pixel fraction is a work-area estimate, not a measured energy saving.
- `FrameProcessingQueue` is the existing cross-module integration boundary. Database claims are atomic. Automatic priorities 1–10 are current only for captures made within 60 seconds; older automatic work joins priority 0, negative and NULL-priority work in historical enqueue order. One historical claim follows three current automatic claims when available. Manual priorities above 10 take precedence without consuming or resetting that fairness counter. Displayed positions use the same schedule and count distinct pending frames. The wake signal prevents idle polling latency without losing enqueues during registration.
- Publish OCR text, highlight nodes and completed status through `DatabaseManager.commitFrameOCR` in one transaction. Return deferred/cancelled claims through `releaseFrameProcessingClaim`. Never split those writes into separate awaits.
- Media repair failures publish a durable unavailable reason and failed status through `recordFrameMediaUnavailable`; no repair branch deletes frames, existing OCR/FTS, highlight nodes or extraction revisions. Missing/empty media and integrity failures remain distinct; only explicit deletion or retention owns evidence removal. Finalized missing media counts as failed work, never successful OCR.
- Prefer a readable exact-frame-ID WAL over encoded video even when database metadata says finalized: an active container can still be empty or return an earlier frame. Missing/incomplete live WAL or nonfinalized sources defer at automatic priority 10 without consuming error retries, retaining the 0.5-second backoff; capture-age expiry still sends old work to historical FIFO. An unreadable retained WAL from a prior process falls back to strict encoded reads when metadata is finalized, so damaged evidence cannot cause endless retries. Missing finalized media still reaches the existing terminal failure path without deleting the retained WAL. The source-readiness tests exercise real WAL pixels, SQLite claims, fresh-retry precedence over backlog, restart ownership and completion through the production worker.
- `AudioStoragePolicy` preserves canonical batch recordings and prevents duplicate sentence files. Whisper remains the production transcription backend.
- Whisper keeps the full recognised text and reports how many words have reliable times. Both ordinary and contextual decoding check native segment bounds and return only word intervals with positive duration inside the recording. Incomplete word timing links the full text to the original recording. `WhisperModelResidencyTests` exercises both entry points on the authored audio in `Tests/Fixtures/WhisperTimedWords`. Supply a local model through `RETRACE_WHISPER_WORD_TEST_MODEL_PATH`. The tests check the complete PCM read, timing coverage and word order. Test resources stay in the test target.
- `NativeSpeechTranscriptionService` is an opt-in macOS 26 batch comparison backend, not a production routing change. Exact module asset readiness must be checked in the calling app; locale support alone is insufficient. Tests may explicitly prepare assets for comparison.
- `WhisperModelResidencyTests` explicitly checks permit revocation with English and automatic language detection, then successful context reuse. The vendored v1.8.2 CPU-graph cancellation patch, pin, build instructions and backend limits are under `Vendors/whisper/`. Native optional tests must be run with a real explicit model; ordinary skips are not cancellation acceptance.
- Root-owned capture freshness metrics use `Log.recordLatency` for OCR processing and recent/backlog capture-to-search latency. New product actions must also emit `daily_metrics` as required by the root guide.
- Use continuous-clock duration sleeps, actors for mutable state and background execution for expensive I/O/OCR. Preserve cancellation and drain worker tasks before service teardown.

## Error Handling

Use errors from `Shared/Models/Errors.swift`:
```swift
throw ProcessingError.ocrFailed(underlying: error.localizedDescription)
throw ProcessingError.accessibilityPermissionDenied
throw ProcessingError.imageConversionFailed
```

## Testing Strategy

1. Test OCR with sample images containing text
2. Test OCR with various languages
3. Test Accessibility extraction (mock AX APIs)
4. Test text merging with overlapping content
5. Test queue processing under load
6. Test with empty/blank frames

## Dependencies

- **Input from**: CAPTURE module (CapturedFrame)
- **Output to**: DATABASE (atomic OCR text, nodes and queue completion)
- **Uses types**: `CapturedFrame`, `ExtractedText`, `TextRegion`, `ProcessingConfig`, `AppInfo`

## DO NOT

- Modify any files outside `Processing/`
- Introduce new cross-module imports outside the existing queue integration boundary without root coordination
- Handle storage (that's STORAGE's job)
- Handle search indexing (that's SEARCH's job)
- Handle screen capture (that's CAPTURE's job)

## Performance Targets

- OCR: <500ms per frame on Apple Silicon
- Accessibility extraction: <50ms
- Memory: <200MB during OCR (Vision manages its own memory)
- Queue: Process frames without falling behind at 0.5fps

## Validation

Run `swift test --filter 'VisionOCRIncrementalTests|HistoricalOCRIsolationTests|OCRRepairEvidencePreservationTests|FrameProcessingSourceReadinessTests|FrameProcessingWakeSignalTests|NativeSpeechTranscriptionServiceTests'`. Vision tests render actual CoreText images and exercise the real Vision API. Historical isolation tests inject unrelated live AX while recognizing retained pixels. Repair tests use real SQLite and actual empty-video/decode-all out-of-range errors, including media-disappearance and explicit-deletion races. Native audio comparison requires explicit local fixture/model paths; the normal test run skips those cases.

### V23 CPU governor repair (2026-10-01 source candidate)

`AudioProcessingManager` accepts the App-owned `BackgroundProcessingProtocol`. With a governor, completed AAC recordings and legacy pending rows are durable before model admission; deferred PCM/metadata are not accumulated in a live array. One pending row is loaded after admission. Startup recovery refuses the missing-model mock, and replacing it with a real service wakes retained work. Native initialization is deferred to admitted work. Cancellation leaves rows pending, and repeated model/database errors back off for five seconds.

The manager owns and joins ingestion, admission and inference. Stop flushes accepted partial audio using a joined uncancelled write before cancelling inference; a natural governed stream end does not wait for the next idle period. Native Whisper uses an owned abort token and the permit's thread count (two under Low Power Mode, four otherwise). Pending completion validates the original row and atomically inserts sentence rows/deletes its placeholder; deletion or another completion invalidates a stale result. Backfill uses the same completion/outcome transaction. Interrupted pass-2/pass-3 work exits as deferred without permanently retiring its candidate.

This repair preserves the previous immediate in-memory fallback when AAC or raw-row persistence fails and exposes `hasPersistenceFailure`; it does not claim a new bounded disk-failure retention protocol. Existing low-rate OCR is unchanged by this narrow repair.

`AudioProcessingGovernorTests`, `PendingAudioCommitTests` and `WhisperModelResidencyTests` cover private AAC/SQLite admission, restart, cancellation, exact completion, partial-tail shutdown and model recovery. The opt-in native cancellation/reuse case requires `RETRACE_WHISPER_WORD_TEST_MODEL_PATH` and uses only the bundled authored fixture. Source tests and installed CPU acceptance remain separate receipts.

### October 6 automatic audio freshness repair (source candidate)

October 19 follow-up source candidate: newly saved PCM is classified only after
canonical AAC persistence. The exact `pending_low_energy_v1` hint postpones the
120-second fresh lane; historical/manual work still processes those recordings.
An admitted fresh first pass makes one raw inference. An uncertain result keeps
its text/language in the original `needs_repair` row with
`first_pass_repair_pending_v1`; a separate ambient permit owns enhancement.
On restart, the retained raw candidate participates in ranking and only normalized
and high-pass variants remain. Empty or worse output cannot erase it; readable
speech outranks long captions before completeness is compared. Unmarked legacy
pending/repair rows start with raw and queue enhancement if needed. Persistence-
failure/immediate paths retain three variants in one turn. Manual exhaustive
backfill remains separate, preserves the retained candidate and keeps its full
attempt plan. Decode failure also retains earlier text. Cancellation retains the row and media.
`AudioProcessingFreshnessTests` covers actual AAC persistence/decoding, on-disk
SQLite reopen, quiet/speech ordering and cancelled/worse deferred repair.

The governed first-pass worker gives up to three admitted attempts to the newest
`pending` recordings captured within the previous 24 hours, then one attempt to
the oldest retained `pending`/`needs_repair` recording. When no recent pending row
exists it immediately selects oldest work. Failures and cancelled inference
consume their selected turn; existing error backoff and the same governor permit
remain in force. The in-memory fairness budget lasts for the manager lifetime,
while restart discovers the same durable pending rows and starts with recent work.
Manual backfill, model/thread admission, codecs, exact transactional completion
and recording persistence are unchanged.

`AudioProcessingFreshnessTests` uses private SQLite, the pinned bundled authored
WAV through the production native decoder, and controlled inference/admission
protocol boundaries. It checks recent/old fairness, ongoing interaction deferral,
failed/cancelled oldest work, deletion, joined stop and restart without duplicate
completion. Timed-word regression input also checks complete sentence text,
canonical media and timestamps across reverse recent windows and an old-lane hop,
with no first-pass prompt carryover; this does not measure recognition accuracy.
`RETRACE_AUDIO_FRESHNESS_FIXTURE_AAC` explicitly runs the same cases with the pinned
authored AAC from the audio-visibility validation. An enabled AAC decode failure
is a failure, never a skip; native AAC acceptance remains distinct from the WAV
scheduling regression.

### Searchable local preview excerpts

The independent Audio setting “Make local preview words searchable (trial)” can save a recording-level draft on either native track. At AAC commit, the original PCM must match each entire local decoder window, and the registered store, source, digest and sample ranges must agree. Search uses one contiguous run and labels the full recording as pending. The ordinary raw queue still reads the full original. Window timestamps stay private. Speaker and spoken-marker callbacks receive only their existing inputs.

If the decoder is still working at commit, the first recording that proves the submitted window keeps it across overlapping files. One returned whole window can supply that recording. Each track retains up to 64 fingerprints and eight recording reservations for at most 60 seconds. Reservations hold no PCM and start no inference. A normal stream flush drains that bounded work while live permission holds. Capture stop, opt-out, output revocation, exclusion, edits, deletion, a changed AAC or a completed full pass prevents publication. A full recogniser can proceed immediately while an excerpt is waiting.

### November 13 phased native first-pass candidate (independently off)

`AudioProcessingManager.setNativeFirstPassProvider` is configured before recording,
separately from persisted-media and committed-text callbacks. At most 64 ephemeral
proofs bind one complete microphone source range to its new AAC digest and pending
row. Only an admitted worker waits (at most one second in App) for explicit ordered
native coverage; capture never awaits recognition. Native decoding/frame count and
file digests bracket acceptance. Nonempty covered text uses the existing atomic
pending-row update, FTS hooks and committed notification, retaining
`first_pass_repair_pending_v1` for quiet-time CPU correction. Missing/partial/source-
mismatched proof, a changed file, restart or a stopped native owner falls back to
CPU. The candidate does not infer silent coverage or invent system-audio identity.

`NativeStreamingSpeechService.requestFinalization` coalesces `finalize(through:)`
requests without closing the input stream. Method return is not result delivery;
only the ordered native `resultsFinalizationTime` event confirms continuous
coverage. Tail confirmation occurs only after successful joined analyzer/results
completion and is bounded by the analyzer's consumed sample endpoint. Cancellation
joins finalization before releasing the native session. `NativeFirstPassPersistenceTests`
uses real private AAC and SQLite with controlled native text; it does not establish
Apple recognition quality, helper-process memory or whole-system energy savings.
Both native preview and native reuse gates remain off pending that acceptance.

The audio-delivery integration extends `NativeFirstPassPersistenceTests` with an
explicitly compacting real AAC writer. The test checks the proof hashes the final
compacted bytes, the durable row reports that final size, decoded frame count is
preserved and text is searchable without fresh CPU inference. Ordinary tests
retain the writer's default-off option; production configuration belongs to the
App-owned `AudioWriterPolicy`.
