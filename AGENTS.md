# Retrace - Agent Guide

For transcription, read the [29 December handoff](docs/transcription-handoff-20261229.md) and the [operator checks](scripts/product_quality/README.md). The [23 December checkpoint](docs/transcription-handoff-20261223.md) describes the preceding scheduling work. Treat a review attempt, a retained draft, a published revision and measured accuracy as separate outcomes.

The [public AAC comparison](scripts/product_quality/PUBLIC_WINDOWS.md) uses `scripts/product_quality/public_aac.py`, `word_placement.py`, `word_join.py` and their `test_*.py` checks for headless measurement only. Keep these out of the shipping audio worker and personal recording paths.

`App/Tests/ContinuousPreviewLoadTests.swift` is an opt-in headless comparison of
the two local preview tracks. Use the pinned authored WAVs, the bundled Tiny
model and `RETRACE_PREVIEW_LOAD_CYCLES` set to 1–240. Set `RETRACE_PREVIEW_LOAD_SWEEP=1`
for twelve different offsets after a pause. Log aggregate observations only. A complete input window does not prove its last word was heard. Compare
the final controller text and the starting phrase separately. Process CPU and
main-actor scheduling are separate from installed energy and on-screen latency.

## Codex model choices

Use GPT-6.2 Astra for diagnosis, design decisions, orchestration and release judgement. Prefer GPT-6.2 Sol for implementation, test writing and routine programming. Apply the effort levels below to both models and reuse worker findings to conserve Stuart’s weekly credit.

## Existing development credentials

If an unrelated credential is already present in this non-production project,
flag it privately without showing its value and continue the requested work.
Leave the credential and its handling unchanged for Stuart to decide separately.
The existing Rewind importer has already been reported. Do not repeat the alert
unless the risk changes. Keep secrets out of new changes, logs and messages.
An active production exposure still needs immediate escalation.

## Reasoning effort

Match effort to what’s uncertain and what a wrong patch would cost.

- Low: mechanical edits with an obvious verification step.
- Medium: scoped features, reproducible bugs, and routine refactors.
- High: a clear hypothesis that needs tracing across several components.
- Extra High (`xhigh`): competing explanations, cross-service changes, or
  changes to billing, permissions, or migrations where mistakes are costly.
- Max: Extra High has narrowed the problem, but a consequential question
  remains. State the question and what evidence would resolve it.

Start with the cheapest check that could settle the issue. Escalate when
the evidence warrants it. If subagents are available, delegate one specific
investigation at the recommended effort while continuing independent work.
Otherwise, tell me which setting to select and why, and carry on with any
work you can verify.

Finish with what you changed, what you tested, and anything still unverified.

> **Standard**: This file follows the [AGENTS.md](https://agents.md) specification - a vendor-agnostic standard for AI agent guidance. For human-readable project information, see [README.md](README.md).

Retrace is a local-first screen recording and search application for macOS, inspired by Rewind AI. It captures screens, extracts text via OCR, and makes everything searchable—all locally on-device.

**Status**: Core screen capture (CGWindowListCapture), OCR (Vision), full-text search (FTS5), HEVC encoding, Rewind import, audio transcription, and push-to-dictate are working. Vector search is planned for a future release.

**Recovery baseline (installed 2026-10-20, superseded by the Live trial below):** build **2610.19.6**, source `63ddce2`, retains the Timeline/capture recovery and keeps periodic capture timers in common run-loop modes. The reviewed app-only installation completed at 11:37:01 Brisbane, preserving the previous app, V23 and all nine checked preferences. The installed executable, native library, five backends and strict signature matched the verified candidate. New saved screenshots and microphone AAC, OCR completions and one new transcript were verified. The audio restart gap was 12.123 seconds; the 29-minute separation between saved screenshots began on the previous build. See the [recovery ledger](docs/recovery-20261019.md). The wider V24–V32 candidate in `/Users/stuartbond/backintime` remains separate.

**Recovery-baseline acceptance (20 October):** all 179 Capture tests passed (two intentional skips), including native default/tracking-mode and invalidation checks; independent review and a clean optimized build passed. Installed .6 diagnostics showed accepted periodic captures through the initial five-minute observation, but the native sample did not exercise menu tracking. Computer control was unavailable at that checkpoint; recent Timeline visibility was user-reported on .5. The first five complete CPU windows averaged 20.68% of one core with a 205.55% sample peak, and text still lagged. Sustained capture, installed tracking-mode behavior, audio/OCR throughput, spoken accuracy, matched performance and the 20% CPU target remain independent acceptance checks.

**Saved-audio display repair (2026-10-03, installed 6 October):** pending microphone recordings were being saved but omitted from the Timeline panel and the Live transcript presentation. The narrow UI repair exposes saved audio before text preparation and keeps explicit playback independent of transcription. Build **2610.6.1** now shows and plays newly recorded audio in both surfaces. See the [audio visibility ledger](docs/audio-recording-visibility-repair.md) for source checks and the [freshness repair ledger](docs/audio-transcription-freshness-repair.md) for combined installation evidence.

**Recent audio queue repair (2026-10-06, local trial):** installed build **2610.6.1**, source `5077841`, adds fair recent-first selection after governor admission and includes the saved-audio display repair. V23 and persisted settings are preserved. A brief explicit processing run completed a new AAC as probable silence, then returned to automatic mode. This verifies native queue progress, not new spoken-phrase accuracy or matched CPU performance. See the [freshness repair ledger](docs/audio-transcription-freshness-repair.md) for validation and disclosed restart gaps.

**Microphone input repair (installed 2026-10-07, local trial 2610.6.2):** live diagnosis found the running capture session still attached to the built-in microphone after macOS selected the Studio Display microphone. With the laptop lid closed, sampled files decoded to digital silence. The narrow repair follows the exact default input, preserves its stream and joins input teardown. All 38 focused tests, source review and a separate clean optimized build pass. The user installed source `0dbdbe3` in the normal signing-capable Terminal; native input startup and fresh nonzero AAC samples are verified, with V23 and checked settings preserved. Physical input switching, sleep/wake and new-build rendered UI acceptance remain open because computer use is unavailable. See the [microphone input ledger](docs/microphone-input-repair.md). A saved file or running capture session alone is not proof of usable speech.

---

## Quick Reference

The [live conversation delivery journal](docs/live-conversation-delivery.md) records the signed preview replays, clean builds and outstanding Mac acceptance checks. The signed two-track replay uses private AAC and SQLite in `scripts/live_preview_benchmark/Sources/LivePreviewBenchmark/PreviewWorkload.swift`. Its observation tests live in `scripts/live_preview_benchmark/Tests/LivePreviewBenchmarkTests/`. The shared native fallback and its Metal device regression are documented in [the Whisper build notes](Vendors/whisper/README.md). Floating captions and capture exclusions are covered in the UI and Capture module guides.

- **Live context and markers (21 October)**: [docs/live-context-markers-plan.md](docs/live-context-markers-plan.md) preserves the recovered plan and execution ledger. Work is isolated in `/Users/stuartbond/backintime-live-context` from the installed V23 recovery source. Root coordinates Shared/App/Database/UI interfaces; workspace, marker, companion and MCP acceptance are recorded separately.

**Live local trial status (22 October, 06:14 Brisbane):** signed **2610.22.5** is installed; final metadata at **4:20 after launch** verifies V23 and advancing frame/audio records. Full54 passed **1,699 tests, 20 explicit skips, zero failures**, a fresh optimized build, responsive54 and pending54b. Actual Load older increased 100→178 recordings without timeout, preserving its anchor and explicit incomplete coverage; a later unchanged page does not prove cursor progress. Installed keyboard, Return, responsive/privacy and pinned-arrival checks pass within scope; Live was left Following live. Original pending54 remains failed with unresolved attribution; its unchanged-binary rerun used longer observation intervals. Voice markers/MCP remain off and companion unconfigured. Broader gates remain in the [Live ledger](docs/live-context-markers-plan.md).

The Live candidate shares `TimelineMarkerEditCommand` and `TimelineMarkerService.updateMarker` between the marker panel and MCP. Edits are revision checked and durable-idempotent; they change title/note only, preserving original audio anchors and later verbatim recognition. `ContextRangePresentationService` is the validated read boundary for derived ranges. `LiveContextSearchService` enforces independent source grants for inherited text even when invoked by another command handler. Companion eligibility and delivery catalogs are separate from the V23 recording schema; automatic candidate polling does not write read metrics.

`Shared/Models/CompanionDelivery.swift`, `Database/Companion/CompanionDeliveryDatabase.swift` and `Database/Context/CompanionCandidatePersistence.swift` own bounded active delivery, immutable retained history and explicit enrollment candidates. `App/Companion/CompanionBatchPlan.swift`, `CompanionBatchReconciler.swift` and `CompanionRefreshPass.swift` own uncovered audio fragments, restart recovery and delivery progress under refresh pressure. Their private-store regressions are `CompanionDeliveryDatabaseTests`, `CompanionEligibilityTests` and `CompanionDeliveryRecoveryTests`. `Shared/Models/ExactOCRRepair.swift`, `Database/ExactOCRRepairPersistence.swift` and `App/ExactOCRRepair{Service,Pixels}.swift` provide the shared exact UI/MCP repair path; prior text survives rejected/cancelled commits. These source additions are not installed acceptance.

`Shared/Models/CompanionTurn.swift` binds a selected turn to its native store,
retained original result digest and correction revision. `App/Companion/CompanionTurnResolver.swift`,
`CompanionSpeakerChanges.swift` and `CompanionTurnPlayback.swift` retain full original
first-pass proofs, assemble registered source PCM, and separate cheap invalidation
from joined output stop. Wall-clock association and model alignment remain approximate.
`CompanionTurnReferenceTests` and `CompanionTurnPlaybackTests` use private retained
results/AAC; native muted playback is explicitly opt-in. Root owns factories and
policy/deletion/retention drains; SQLite callbacks never await a playback or source read.

`Shared/Models/NativeAnnotations.swift`, `Database/NativeAnnotationPersistence.swift`,
`App/NativeAnnotationService.swift` and `App/RetraceCommands/RetraceAnnotationCommands.swift`
share exact native annotation validation between timeline actions and MCP. The
annotation epoch uses TEMP state, preserving the V23 persistent schema. Full linked
scope, grants and current revisions constrain global comment/tag mutations;
destructive commands require a bound preview and retain attachment files. Private
regressions live in `NativeAnnotationPersistenceTests` and `NativeAnnotationServiceTests`.

`App/Tests/RetracePrivateTransportAcceptanceTests.swift` explicitly exercises the deployed private MCP gateway and tunnel against temporary marker/client state, including retries, stale previews and revocation. `App/Tests/CompanionPrivateTransportAcceptanceTests.swift` explicitly submits two authored jobs through the real `CompanionController` transport/import path, checking acknowledgement, retained offline evidence and invalidation. Both are opt-in and require disabled debug file logging; companion credentials arrive through an inherited pipe. They are separate from installed-App acceptance. `UI/Tests/LiveContextNativeViewTests.swift`, `LiveContextSettingsNativeTests.swift` and `NativeAppKitObservationLoop.swift` own the authored native workspace/settings fixtures and bounded AppKit observation; see `UI/AGENTS.md` for their input and isolation requirements.

- **Recovery implementation (19 October)**: [docs/recovery-20261019.md](docs/recovery-20261019.md). Root coordinates Shared/App/Processing/Database/Search/UI/Storage contracts in the isolated recovery checkout; installation and acceptance are separate.
- **Capture display local trial**: `Capture/Metadata/CapturedWindowGeometry.swift` unifies routing and attribution; `CaptureSamplingDiagnostics.swift` provides bounded categorical rejection counts. `CaptureDisplaySelectionTests`, `DisplaySwitchMonitorTests` and the capture sequencing/admission tests cover native CG geometry, real Foundation notifications and owned stop/restart boundaries. Source validation and sustained installed capture-gap acceptance are separate.
- **On-demand storage accounting** (scans begin only for a visible total or the Refresh button): `Shared/Models/StorageUsage.swift`, `Shared/Protocols/StorageUsageReportingProtocol.swift`, `Storage/FileManager/StorageUsageMonitor.swift`, `App/StorageUsageService.swift` and `App/Tests/StorageUsageServiceTests.swift` own bounded metadata scans and joined shutdown. The UI reads cached reports; allocated totals do not imply reclaimable APFS space.
- **Audio and metadata search**: `App/AudioSearch.swift` performs bounded native audio FTS on the owned reader and validates an ephemeral exact row proof before opening. `ProgressiveRecallSearchTests` and `UI/Tests/SearchQueryPreservationTests.swift` cover real SQLite phrase/exclusion/date/latest-pass matching and the shared query field. Speaker search, semantic integration and immutable V30 audio references remain separate.
- **Fresh processing and audio timing**: `Shared/Models/FrameProcessingLane.swift` coordinates manual/current/historical OCR admission. `Processing/Tests/AudioBufferTimingTests.swift` checks real PCM batch timing and duplicate shutdown-tail prevention. Governed OCR keeps one stable worker through power-setting changes.
- **Whisper device discovery**: `Vendors/whisper/tests/lazy-metal-library.cpp` checks that CPU device discovery compiles no shaders and concurrent Metal sessions share one shader library. `Vendors/whisper/tests/lazy-metal-validation.json` records the comparison.
- **Native CPU cancellation**: `Vendors/whisper/patches/v1.8.2-cancellable-cpu-graphs.patch` pins the narrow native repair; its README and LICENSE record build/dependency/provenance requirements. `WhisperModelResidencyTests` checks real English and automatic-language cancellation followed by successful reuse. Public headers and the five ggml backends remain unchanged.
- **Explicit spare-Mac worker**: `scripts/audio_worker/{contract.py,speakers.py,outlook_backend.py,__main__.py,runtime-pins.json}` and its tests implement one bounded immutable job with pinned offline models and read-only Outlook voice matching. [Worker instructions](scripts/audio_worker/README.md) describe the worker contract; the Live candidate's `App/Companion/` owns durable transport/import. Worker output, native integration, installed acceptance and calibrated automatic naming remain separate checks.

- **Installed-version CPU repair**: [docs/installed-cpu-protection.md](docs/installed-cpu-protection.md). The October 1 branch isolates resource monitoring and audio admission against V23; source tests, installed checks and matched performance acceptance remain separate.

- **Module-Specific Instructions**: Each module has its own `AGENTS.md` file in its directory
- **Human Documentation**: [README.md](README.md) and [CONTRIBUTING.md](CONTRIBUTING.md)
- **Updates and Release Status**: [CHANGELOG.md](CHANGELOG.md)
- **Product Roadmap**: [docs/roadmap.md](docs/roadmap.md)
- **Progressive Recall Plan**: [docs/progressive-recall-plan.md](docs/progressive-recall-plan.md) (Phase 2A/2B local trial; 2C feed/bootstrap and 2D question/benchmark/native-admission checkpoints uninstalled; index/worker integration and acceptance tracked separately)
- **Progressive Recall Validation**: [docs/progressive-recall-validation.md](docs/progressive-recall-validation.md) (baseline, fixed questions, implementation and scoped Mac acceptance)
- **Capture Audit and Validation**: [docs/capture-improvements-validation.md](docs/capture-improvements-validation.md) (implementation, performance measurements and local-trial evidence)

---

The [offline speech and speaker evaluator](scripts/speech_accuracy/README.md) reads explicitly supplied worker jobs, results and independently labelled sample ranges. It reports lexical and time-anchored errors, opening words, critical terms, speaker precision, recall, abstentions and incorrect names for unknown voices. Use a held-out human corpus and an independently fixed naming threshold to assess release accuracy.

## Project Commands

### Build & Test

```bash
# Build all targets
swift build

# Run all tests
swift test

# Run specific module tests
swift test --filter DatabaseTests

# Run specific test
swift test --filter testSpecificMethod

# Clean build artifacts
rm -rf .build/
```

For debug test runs beside an installed app, set `RETRACE_TEST_DISABLE_FILE_LOGGING=1` at process launch to keep diagnostic file reads/writes out of the live log directory. Console and unified logging remain available. Release builds ignore this test switch. An inherited `sandbox-exec` profile can remove native helper bundle metadata even when it only denies log writes; use the process-local switch for native identity tests.

---

## Project Structure

```
retrace/
├── AGENTS.md                    # This file - main agent coordination
├── .env.example                 # Template for local release credentials (copy to .env)
├── README.md                    # Human-readable project overview
├── CHANGELOG.md                 # Maintained fixes, improvements and release status
├── CONTRIBUTING.md              # Contribution guidelines
├── Package.swift                # Swift Package Manager configuration
├── docs/                        # Product and data-access documentation
│   ├── DATA_ACCESS.md           # Local database/audio/screen data access notes
│   ├── capture-improvements-validation.md # Phase-one implementation, benchmark and rollout evidence
│   ├── progressive-recall-plan.md # Phase 2A/2B local trial; 2C feed and 2D question/benchmark checkpoint uninstalled
│   ├── progressive-recall-validation.md # Baseline, fixtures and acceptance ledger
│   ├── fixtures/progressive-recall/ # Reviewed Cedar JPEGs/oracle, Word RTFs and phase2d authored ranking corpus
│   └── roadmap.md               # Product thesis, differentiation, and roadmap
├── scripts/                     # Build/release/validation scripts
│   ├── release.sh               # End-to-end release automation
│   ├── create-release.sh        # Release build + packaging helper
│   ├── recall_benchmark/        # Offline authored-corpus evaluator, pins, tests and reproduction guide
│   ├── check_no_nanoseconds_sleep.sh # Guardrail for Task.sleep(nanoseconds:)
│   ├── validate_sleep_wake_stability.sh # Sleep/wake soak validation workflow
│   └── validate_darkwake_watchdog.sh # Automated darkwake watchdog regression validation
│
├── Shared/                      # CRITICAL: Shared types and protocols
│   ├── Logging.swift            # Central log utility (Log.debug/info/warning/error)
│   ├── AppPaths.swift           # Application path configuration
│   ├── CapturedURLPolicy.swift  # Shared metadata URL/label scrubbing and opaque navigation identity
│   ├── Models/                  # Data types used across modules
│   │   ├── Frame.swift          # FrameID, CapturedFrame, VideoSegment
│   │   ├── Activity.swift       # Immutable focus events, coverage, corrections and feed contracts
│   │   ├── Evidence.swift       # Source-qualified references, snapshots and typed exact resolution
│   │   ├── StructuredScreenObservation.swift # Immutable OCR blocks, channels, ranges and unknown ownership
│   │   ├── ScreenEvidenceExpansion.swift # Bounded exact text fragments and opaque revision-bound continuation
│   │   ├── ScreenEvidenceFeed.swift # Native feed identity, leased bootstrap and blocked lexical/vector work
│   │   ├── ScreenEvidenceAdmission.swift # Native writer/policy fences, bounded attempts and unpublished artifact receipts
│   │   ├── Text.swift           # ExtractedText, OCRTextRegion
│   │   ├── TextRegion.swift     # OCR text region types
│   │   ├── Search.swift         # SearchQuery, SearchResult
│   │   ├── Segment.swift        # Segment data model
│   │   ├── Config.swift         # Configuration types
│   │   ├── Errors.swift         # Error types
│   │   ├── Audio.swift          # Audio capture/transcription types and versioned preparation metadata
│   │   ├── Dictation.swift      # Push-to-dictate config/session model types
│   │   ├── FilterCriteria.swift # Timeline/search filter criteria
│   │   ├── Source.swift         # Data source enum (native, rewind, etc.)
│   │   ├── Tag.swift            # Tag model types
│   │   └── Comment.swift        # Segment comment and attachment models
│   └── Protocols/               # Module interfaces
│       ├── DatabaseProtocol.swift
│       ├── ActivityStoreProtocol.swift # Canonical activity/feed/correction writer interface
│       ├── EvidenceStoreProtocol.swift # Immutable screen snapshot/store registry interface
│       ├── ScreenEvidenceFeedStoreProtocol.swift # Atomic bounded native feed consumption; no result acceptance
│       ├── ScreenEvidenceAdmissionStoreProtocol.swift # Native admission transactions and Capture configuration bracket
│       ├── StorageProtocol.swift
│       ├── CaptureProtocol.swift
│       ├── ProcessingProtocol.swift
│       ├── AudioCaptureProtocol.swift
│       ├── TranscriptionProtocol.swift
│       ├── SearchProtocol.swift
│       └── MigrationProtocol.swift
│
├── Database/                    # SQLite + FTS5 storage
│   ├── AGENTS.md                # Module-specific agent instructions
│   ├── DatabaseManager.swift    # Main database coordinator
│   ├── DatabaseConnection.swift # SQLite connection helpers
│   ├── FramePipelinePersistence.swift # Atomic OCR, claims and recovery
│   ├── ActivityPersistence.swift # Durable context, feed/checkpoints and corrections
│   ├── ActivityScreenLinkPersistence.swift # Proven capture-to-activity associations
│   ├── ScreenEvidencePersistence.swift # Immutable screen/extraction snapshots and receipts
│   ├── ScreenEvidenceFeedPublication.swift # V22 reference/state feed publication and status
│   ├── ScreenEvidenceAdmissionPersistence.swift # Native writer/policy admission and bounded unpublished artifacts
│   ├── ScreenEvidenceFeedConsumerPersistence.swift # Leased keyset bootstrap, atomic work/checkpoints and bounded compaction
│   ├── LegacyOCRBackfillPersistence.swift # Bounded, resumable OCR node-text maintenance
│   ├── RetentionPersistence.swift # Bounded frame cleanup and guarded video deletion
│   ├── FTSManager.swift         # Full-text search management
│   ├── RecallSearchRevisionHooks.swift # Connection-local FTS revision tracking for compatible readers
│   ├── Schema.swift             # Current schema definition
│   ├── Migrations/              # Schema migration scripts (including audio/dictation)
│   ├── Queries/                 # Query implementations (including audio transcripts/dictation sessions)
│   ├── TestSupport/             # Test-only typed C bridge for defensive SQLite reader checks
│   └── Tests/                  # App integration, dictation, and refinement policy tests
│
├── Storage/                     # File I/O, HEVC encoding
│   ├── AGENTS.md
│   ├── StorageManager.swift
│   ├── ExactFrameReader.swift   # Identity-checked encoded-frame evidence reads
│   ├── ImageExtractor.swift     # Extract frames from video files
│   ├── IncrementalSegmentWriter.swift
│   ├── SegmentWriterImpl.swift
│   ├── FileManager/             # File system utilities
│   ├── VideoEncoder/            # HEVC video encoding
│   ├── WAL/                     # WALManager, WALFramePayload, RecoveryManager, WALRecoveryReader
│   └── Tests/
│
├── Capture/                     # CGWindowListCapture integration
│   ├── AGENTS.md
│   ├── CaptureManager.swift
│   ├── ActivityMonitor.swift    # Independent bounded activity observer/persistence lifecycle
│   ├── ScreenCapture/           # Screen capture implementation
│   ├── Deduplication/           # Perceptual hash deduplication
│   ├── Metadata/                # AppInfoProvider, BrowserURLExtractor
│   ├── Audio/                   # Microphone/system audio capture
│   └── Tests/
│
├── Processing/                  # OCR and text extraction
│   ├── AGENTS.md
│   ├── ProcessingManager.swift
│   ├── FrameProcessingQueue.swift # Async frame processing queue
│   ├── FrameProcessingWakeSignal.swift # Cancellation-safe worker notifications
│   ├── URLExtractor.swift       # URL extraction from OCR text
│   ├── OCR/                     # Vision framework OCR
│   ├── Accessibility/           # Accessibility API integration
│   ├── TextMerger/              # Text merging utilities
│   ├── Audio/                   # Whisper pipeline; opt-in NativeSpeechTranscriptionService
│   └── Tests/
│
├── Search/                      # Full-text search
│   ├── AGENTS.md
│   ├── SearchManager.swift
│   ├── IngestionManager.swift   # Search index ingestion
│   ├── QueryParser/             # Query parsing (app:, date:, -exclude)
│   ├── Ranking/                 # Result ranking implementation
│   ├── VectorSearchTODO/        # Planned for Release 2 (excluded from build)
│   └── Tests/
│
├── Migration/                   # Import from other apps
│   ├── AGENTS.md
│   ├── MigrationManager.swift
│   └── Importers/               # Source-specific importers (Rewind)
│
├── App/                         # Main application coordinator
│   ├── AppCoordinator.swift     # Central coordinator (orchestrates all modules)
│   ├── LiveAudioContextReader.swift # Stable read-only audio pagination, coalesced opening and joined close
│   ├── RecordingLifecycle.swift # Coalesced startup and cancellation/teardown ownership
│   ├── ScreenEvidenceAdmissionCoordinator.swift # App-owned native policy/configuration bridge and categorical metrics
│   ├── ProgressiveRecallService.swift # Local exact evidence access, bounded text expansion and current privacy checks
│   ├── ActivityTimelineProjection.swift # Legacy episode projection retained for compatibility; no assignment UI
│   ├── DataAdapter.swift        # Data layer adapter (DB queries, transformations)
│   ├── ServiceContainer.swift   # Dependency injection container
│   ├── AppLifecycle.swift       # App lifecycle management
│   ├── ModelManager.swift       # Model management
│   ├── OnboardingManager.swift  # First-run onboarding flow
│   ├── RetentionManager.swift   # Data retention policies
│   ├── Dictation/               # Push-to-dictate buffer, manager, target context, insertion service
│   └── Tests/
│
└── UI/                          # SwiftUI interface
    ├── AGENTS.md
    ├── RetraceApp.swift         # App entry point
    ├── ContentView.swift        # Root content view
    ├── Components/              # Reusable UI components (MenuBarManager, HotkeyManager, etc.)
    ├── ViewModels/              # View models (Dashboard, Search, Timeline, Feedback)
    ├── Views/
    │   ├── Dashboard/           # App usage analytics and dictation history views
    │   ├── Audio/               # Transcript panel and cancellable per-entry audio playback
    │   ├── FullscreenTimeline/  # Timeline scrubbing & playback (10 views)
    │   ├── Timeline/            # Shared exact evidence image/context and bounded text views
    │   ├── Search/              # Search UI (SearchView, ResultRow, FrameViewer)
    │   ├── Settings/            # Settings panel
    │   ├── Onboarding/          # Onboarding flow
    │   └── Feedback/            # Feedback form & submission
    └── Tests/
```

---

### Capture improvement validation files

- Database: `FramePipelinePersistenceTests.swift`, `RetentionPersistenceTests.swift`, `LegacyOCRBackfillPagingTests.swift`; `Migrations/V19_ProcessingQueueFrameIndex.swift` adds queue/document/video lookup indexes, and `Migrations/V20_OCRBackfillState.swift` stores the per-database maintenance cursor.
- Storage: `WALRecoveryTests.swift` exercises large WAL, retries, damaged tails and live-session exclusion.
- Processing: `VisionOCRIncrementalTests.swift`, `FrameProcessingWakeSignalTests.swift`, `NativeSpeechTranscriptionServiceTests.swift`.
- Capture: `AudioFormatConverterTests.swift` exercises actual AVFoundation/CoreMedia conversion and stream draining; `CaptureStreamLifecycleTests.swift` covers stream ownership, cancellation, restart and display-switch ordering using real AsyncStreams.
- App: `RetentionPathValidationTests.swift` exercises real filesystem path/symlink guards; `FrameDeletionRoutingTests.swift` verifies native timeline deletion and rollback through the database API; `StartupRecoverySequencingTests.swift` covers recovery-before-worker startup, shutdown, journal preservation, bounded orphan snapshots, live placeholder ownership and cancellable bounded OCR maintenance using real SQLite and filesystem journals. `LiveVideoWriterFailureTests.swift` runs the real capture pipeline through failed database writes, a full disk while closing a video, and an unwritable recovery file.

### Progressive recall implementation and validation

`App/Tests/ScreenEvidenceExpansionTests.swift`, `ScreenEvidenceFeedIntegrationTests.swift`, `ProgressiveRecallSearchTests.swift`, `EvidenceResolutionTests.swift`, `RecallCoordinatorRoutingTests.swift`, `ActivityTimelineProjectionTests.swift` and `RecordingLifecycleTests.swift` cover bounded exact text, local-only feed bookkeeping/disclosure denial, constrained/source-aware search, exact navigation, source failure propagation, legacy projection compatibility and cancelled device startup. `DiagnosticFileLoggingTests.swift` exercises the real file backend in private temporary directories, including disabled creation/append/read/rotation and debug process-launch admission. Database, Capture, Processing, Storage and UI inventories list their module regressions. `Database/Tests/RenderedRecallFixture.swift` supplies native-rendered JPEGs to real Vision/HEVC/SQLite pipeline tests; the reviewed on-disk copies and oracle are under `docs/fixtures/progressive-recall/`.

`App/Tests/ProgressiveRecallBenchmarkTests.swift` binds eight reviewed JPEGs and twelve fixed questions to actual Vision/SQLite exact references. It uses private in-memory storage, refuses media lookup and can exclusively export an authored snapshot beneath `/tmp`. Run with `RETRACE_TEST_DISABLE_FILE_LOGGING=1`. `scripts/recall_benchmark/{benchmark.py,test_benchmark.py,model-pins.json,README.md}` evaluate that snapshot with pinned offline CPU models; they are developer tools, never a production index/worker or an agent disclosure grant. The dataset, reviewed images, `vision-export.json` and retained `measurement-20260916/` artifacts live in `docs/fixtures/progressive-recall/phase2d/`. The raw v1 run is immutable; a documented Q11 oracle ambiguity leaves eleven questions for interpretation. Root owns benchmark/Shared coordination; UI owns complete-question dispatch and its isolated native-input regressions.

`App/Tests/ScreenEvidenceAdmissionIntegrationTests.swift` exercises the native policy bridge, local-only unpublished-artifact endpoints, cancellation/metric-delayed reads and coalesced owning-service initialization/cleanup against private SQLite. Its debug initialization boundary skips unrelated native/audio/storage setup; it never substitutes the policy owner or database. Capture and Database own their lifecycle/mutation/rollback regressions. The admission contract grants no model scheduling, agent disclosure or index readiness.

Capture context is independently opt-in (`activityContextEnabled`, default false), exposed in Capture settings, and obeys master recording pause. Source-backed search hits must retain their immutable evidence reference or selection proof; never resolve a hit by bare numeric ID. Screenshots/OCR and timeline selection use exact evidence without project assignment or visit grouping. Existing correction records remain for compatibility; the assignment workflow is outside the active scope. Implementation and automated evidence do not establish installed Mac acceptance; see the validation ledger.

## Module Ownership & Responsibilities

### October 1 CPU protection ownership

`Shared/Protocols/BackgroundProcessingProtocol.swift` and
`Shared/Models/BackgroundProcessingContext.swift` define owned native permits,
thread limits and cancellation. `Shared/Models/ResourceUsage.swift` and
`Shared/Protocols/ResourceUsageProviding.swift` define cheap cached CPU snapshots.
App owns `BackgroundProcessingGovernor`, `ResourceProcessingPolicy`,
`ResourceUsageMonitor`, `BackgroundTranscriptionService` and
`ManualAudioWorkOwner`. Explicit repair ownership includes the full database
tail, even after the native permit has returned. Recording, direct dictation
and existing screen OCR retain their existing route in this narrow branch.
`InstalledCPUGovernorTests`, `InstalledManualRefinementTests` and
`ManualAudioWorkOwnerTests` cover lifecycle
integration; governor/resource tests cover pressure, cancellation, bounded
delivery, rolling measurement coverage and scheduling. Final validation after
actor/protocol changes requires clean debug and optimized builds.

`App/ThermalPressure.swift` reads `com.apple.system.thermalpressurelevel`. Use it, not
`ProcessInfo.thermalState` alone, to decide whether macOS is holding the processor back:
`thermalState` still reports `.fair` at level 2. `App/Tests/ThermalPressureTests.swift` uses the
real notification service under a private name. The governor's heat rules defer only durable work.

`BackgroundProcessingMonitorDelay` remains in `App/BackgroundProcessingGovernor.swift`.
The source mitigation replaces only the governor monitor's one-second task sleep
with a one-shot native dispatch timer, joining cancellation through its serial
queue before returning and awaiting each resource refresh before rearming.
`DispatchTime` excludes system sleep, so wake can retain the remaining one-second
delay. `App/Tests/BackgroundProcessingMonitorDelayTests.swift` contains six actual
native timer regressions covering cancellation before/after registration, firing,
held event/cancel handlers, the joined finalizer and repeated lifetime cleanup.
`App/Tests/BackgroundProcessingGovernorTests.swift` adds two held-resource-read
tests for refresh/rearm ordering and concurrent close/reopen fences. Its opt-in
`testNativeObserverSustainedWakeAndJoinedRestart` uses
`RETRACE_TEST_NATIVE_GOVERNOR_SOAK=1` for 90 seconds of native observation and joined
restart. The mitigation awaits clean validation; the preceding full28 suite
(1,657 tests, 15 skips, zero failures) predates it. The unchanged optimized
governor31 probe passed in 93.996 seconds, establishing isolated nonreproduction
only, not the cause or repair of the installed assertion.

`Shared/Models/RetraceOperations.swift` and `App/RetraceOperationsService.swift`
provide content-free health/backlog responses from existing App owners, with the
observation interval, CPU freshness, scheduler wait reason and explicit unavailable
queues. Reading does not initialize a companion/voice owner or scan files. The
saved-audio queue count remains unknown until bounded observation is implemented.
`App/Tests/RetraceOperationsTests.swift` checks inert reads and real governor/grant
behavior; native command reads emit categorical operations-read metrics.
`App/Tests/RetentionOutputDrainTests.swift` uses private SQLite deletion to verify
that retention joins invalidated native output outside its transaction before
reporting completion, without changing the live retention preferences.

| Module         | Directory     | Agent File             | Responsibility                                                     |
| -------------- | ------------- | ---------------------- | ------------------------------------------------------------------ |
| **DATABASE**   | `Database/`   | `Database/AGENTS.md`   | SQLite schema, FTS5, CRUD operations, migrations                   |
| **STORAGE**    | `Storage/`    | `Storage/AGENTS.md`    | File I/O, HEVC video encoding (working, not optimized), encryption |
| **CAPTURE**    | `Capture/`    | `Capture/AGENTS.md`    | CGWindowListCapture API, frame deduplication, metadata/audio capture |
| **PROCESSING** | `Processing/` | `Processing/AGENTS.md` | Vision OCR, Accessibility API, audio transcription/refinement      |
| **SEARCH**     | `Search/`     | `Search/AGENTS.md`     | Query parsing, FTS5 queries, result ranking (no vector search yet) |
| **MIGRATION**  | `Migration/`  | `Migration/AGENTS.md`  | Import from Rewind AI (Rewind only, others planned)                |
| **APP**        | `App/`        | —                      | Coordinator, DI container, data adapter, lifecycle, dictation      |
| **UI**         | `UI/`         | `UI/AGENTS.md`         | SwiftUI interface (timeline, dashboard, settings, search, audio)   |

**Rule**: Each agent should **ONLY** modify files in their assigned module directory. Cross-module changes require explicit coordination.

---

## Coding Conventions

### Language & Style

- **Language**: Swift 5.9+
- **Async/Await**: Required for all I/O operations
- **Actors**: Use for stateful classes needing synchronization
- **Sendable**: All public APIs must be `Sendable`
- **Value Types**: Prefer structs/enums over classes

### Module Boundaries

1. **Depend only on protocols** - Import from `Shared/Protocols/` only
2. **Use shared types** - All cross-module data uses `Shared/Models/`
3. **No direct imports** - Never import from another module's directory
4. **Protocol conformance** - Each module implements its protocol from `Shared/`

### Error Handling

- Use error types from `Shared/Models/Errors.swift`
- Throw specific errors, not generic ones
- Add new error cases to your module's directory only

### Testing

- **Write tests first** - Follow TDD: RED → GREEN → REFACTOR
- **Test locations**: `{Module}/Tests/`
- **Test against protocols** - Not implementations
- **Mock dependencies** - Using protocol conformance

### ⚠️ CRITICAL: Test with REAL Input Data, Not Fake Structures

Many tests "play cop and thief" - creating fake data structures and validating the fake data they created. This provides **zero confidence** about real system behavior.

**USELESS** — tests that Swift can assign struct fields:

```swift
let appInfo = AppInfo(bundleID: "com.apple.Safari", ...)
let result = AccessibilityResult(appInfo: appInfo, ...)
XCTAssertEqual(result.appInfo.bundleID, "com.apple.Safari")  // circular
```

**USEFUL** — tests that exercise real system APIs:

```swift
let tables = try await database.getTables()
XCTAssertTrue(tables.contains("segment"))  // validates real SQLite schema
```

**What makes a test useful:**

- ✅ Tests real system APIs (SQLite, FileManager, Vision OCR)
- ✅ Uses real production input (real screenshots, real OCR output)
- ✅ Validates end-to-end workflows (screenshot → OCR → database → search)
- ❌ NOT testing struct field assignment or string concatenation

---

## Architecture & Data Flow

### Data Flow by Module

```
CAPTURE Module:
  Input:  CGWindowListCapture API (every 2 seconds)
  Output: CGImage + AppInfo metadata → deduplication (~95% filtered)

STORAGE Module (Video Path):
  Input:  CGImage stream
  Output: .mp4 file (HEVC encoded) → {AppPaths.storageRoot}/videos/

PROCESSING Module (OCR Path):
  Input:  CGImage
  Output: ExtractedText with OCRRegion[] (bounds + text)

DATABASE Module:
  Input:  AppInfo + ExtractedText + Video metadata
  Output: Core tables:
    • segment (app/window context)
    • frame (screenshot metadata)
    • node (OCR bounding boxes)
    • searchRanking (FTS5 full-text index)
    • doc_segment (linking table)
    • video (file metadata)

SEARCH Module:
  Input:  Query string (with filters: app:, date:, -exclude)
  Output: SearchResult[] with frameId + snippet + highlighting
```

### Database Relationships

```sql
segment (1) ──< (N) frame (N) >── (1) video
                    │
                    └──< (N) node

frame (1) ──< (1) doc_segment >── (1) searchRanking_content
```

### Architecture Diagram

```
                +---------------------------+
                |        App Layer          |
                |  (Integration + UI)       |
                +------------+--------------+
                             |
     +-----------------------+-----------------------+
     |                       |                       |
     v                       v                       v
+----------------+     +------------------+     +----------------+
|    Capture     |     |   Processing     |     |     Search     |
|    Module      |     |     Module       |     |     Module     |
+-------+--------+     +--------+---------+     +-------+--------+
        |                       |                       |
        v                       v                       v
+----------------+     +------------------+     +----------------+
|    Storage     |     |    Database      |     |    Database    |
|    Module      |     |     (FTS)        |     |   (Vectors)    |
+----------------+     +------------------+     +----------------+
```

---

## Tech Stack

| Component           | Technology              | Notes                                  |
| ------------------- | ----------------------- | -------------------------------------- |
| Language            | Swift 5.9+              | Actors, async/await, Sendable required |
| UI Framework        | SwiftUI                 | Fully implemented                      |
| Screen Capture      | CGWindowListCapture     | Legacy API, no privacy indicator       |
| Video Encoding      | VideoToolbox (HEVC)     | Hardware encoding on Apple Silicon     |
| OCR                 | Vision framework        | macOS native OCR                       |
| Database            | SQLite + FTS5           | Full-text search built-in              |
| Encryption          | CryptoKit (AES-256-GCM) | Optional on-device encryption          |
| Audio Transcription | whisper.cpp             | Local transcription pipeline           |
| Vector Search       | Runtime not selected    | Inactive; pinned MiniLM/PyTorch benchmark is developer-only |

---

## System Requirements

- **macOS**: 13.0+ (Ventura or later)
- **Hardware**: **Apple Silicon required** (M1/M2/M3) - Intel not supported
- **Permissions**:
  - Screen Recording permission (required)
  - Microphone permission (required for dictation/audio capture)
  - Accessibility permission (required for app context extraction)

---

## Performance Targets

- **CPU**: <20% of single core during capture
- **Memory**: <1GB total app usage
- **Storage**: ~15-20GB per month of continuous use
- **Search**: <100ms for keyword search
- **OCR**: <500ms per frame on Apple Silicon

---

## Debug Logging

Use `Shared/Logging.swift` (`Log.debug`, `Log.info`, `Log.warning`, `Log.error`) with the correct category.

### Writing Debug Logs

```swift
Log.debug("[TIMELINE] Play button tapped", category: .ui)
Log.info("[TIMELINE] Playback started at \(position)", category: .ui)
```

### Best Practice: Scope Logs to User Actions

Prefer event-scoped logging over high-frequency frame-by-frame logging during normal debugging.

### Debugging Philosophy: Trace Execution First

**When debugging, add logging to trace the actual execution path BEFORE making assumptions.**

Don't assume you know which code is running. Add logs at each layer to verify:

```swift
Log.debug("[VM] Calling coordinator", category: .ui)
Log.debug("[COORDINATOR] Calling adapter", category: .app)
Log.debug("[ADAPTER] Taking FILTERED path", category: .database)  // Reveals which path
```

Then check which path actually executes and fix the right code.

---

## Critical Rules for All Agents

### 1. Stay In Your Lane

- **ONLY** modify files in your assigned directory
- **NEVER** modify files in `Shared/` without explicit coordination
- **NEVER** modify another agent's directory

### 2. Depend Only on Protocols

- Import from `Shared/` only
- Never import from another module's directory
- Your implementation must conform to protocols in `Shared/Protocols/`

### 3. Use Shared Types

- All data passed between modules uses types from `Shared/Models/`
- Don't create duplicate types - use what exists
- If you need a new shared type, document the need (don't create it)

### 4. Testing is Mandatory

- Write tests BEFORE implementation (TDD)
- Test against protocols, not implementations
- Cover edge cases thoroughly
- All tests must pass before submitting changes

### 5. Keep AGENTS.md Up-to-Date

- **Whenever you add, rename, move, or delete files/directories**, update the relevant `AGENTS.md` (root or module-level) in the **same commit**
- This includes: new Swift files, new subdirectories, new model/protocol types in `Shared/`, and changes to module structure
- If you notice AGENTS.md is out of date while working, fix it immediately — don't leave it for later
- The project structure tree, module ownership table, and shared type listings must always reflect reality

### 6. Main Thread & Hang Prevention (Mandatory)

- Treat the main thread as **UI-only**: state publication, view updates, input handling, and presentation.
- **Never** do blocking work on main for timeline/search open paths, startup checks, or settings pickers.
- Move heavy work off main (`Task.detached`, actors, background queues): SQLite/file validation, OCR, screenshot capture, metadata/icon lookup, image decode, and large layout calculations.
- **Do not use blocking primitives on UI paths**: `DispatchSemaphore.wait()`, `DispatchQueue.sync`, `Thread.sleep`, or equivalent blocking waits.
- For duplicate triggers (`onAppear` + controller calls), **coalesce** with an in-flight task/join pattern; do not silently skip important loads.
- In SwiftUI render paths (`body`, cell builders), avoid synchronous system/file APIs (`NSWorkspace`, `FileManager`, SQLite, image decoding). Use async caches/view models.
- Keep list/grid identity stable (`result.id`, model IDs). Avoid index-based IDs and avoid forcing full subtree recreation via generation `.id(...)` on large containers.
- Guard geometry/preference-driven state writes with an epsilon to prevent layout/preference feedback loops.
- Cache expensive derived layout data (timeline/treemap block geometry) with explicit invalidation keys (snapshot revision, frame count, zoom, etc.).
- Prefer natural `@Published` updates; avoid manual broad invalidation (`objectWillChange.send()`) unless there is a documented, minimal-scope reason.
- Instrument critical UX paths with `Log.recordLatency` and watch p50/p95 (timeline open, search open, live screenshot/OCR, picker validation). Regressions should block merge.
- Required smoke checks before merge for UI/perf-sensitive changes:
  - Timeline close → reopen (prerendered path): no stale tape, no hitching.
  - Search overlay open and navigate: no full-grid teardown thrash.
  - Settings/storage picker validation: no UI freeze while verifying paths.

### 7. Daily Metrics Instrumentation (Mandatory)

- **Any newly added feature or user action must add `daily_metrics` instrumentation in the same change**.
- Add a new `DailyMetricsQueries.MetricType` (and metadata schema) when no existing metric accurately represents the action.
- Wire the metric emission at the action entry/outcome points (for example: opened, submitted, succeeded, failed/no-results where applicable).

### 8. Keep the Changelog Current

- Update `CHANGELOG.md` in the same change as every meaningful bug fix or improvement. Describe the resulting behavior and include relevant validation or a link to its evidence.
- Add dated entries under **Unreleased** while changes are in development. A passing build or test suite does not establish installation or release.
- Record a **Local trial** only after verifying the installed build and launch; include the build identifier, date and comparison/rollback notes when available. Local trials remain under Unreleased until an actual release.
- Move shipped entries into a dated, versioned **Released** section only after verifying the release. Preserve the distinction between implemented, installed for local assessment, and released.
- Keep the changelog and linked validation notes available to Git; do not place release history only in ignored local notes.

---

## Additional Resources

- **AGENTS.md Specification**: https://agents.md
- **Contribution Guide**: [CONTRIBUTING.md](CONTRIBUTING.md)
- **Human README**: [README.md](README.md)

---

_This file follows the AGENTS.md standard for AI agent guidance. Last updated: 2026-10-22_


<claude-mem-context>
# Memory Context

# [backintime] recent context, 2026-08-26 3:26pm GMT+10

Legend: 🎯session 🔴bugfix 🟣feature 🔄refactor ✅change 🔵discovery ⚖️decision 🚨security_alert 🔐security_note
Format: ID TIME TYPE TITLE
Fetch details: get_observations([IDs]) | Search: mem-search skill

Stats: 20 obs (4,412t read) | 563,302t work | 99% savings

### Jun 15, 2026
S1236 Live Audio UI fixes + Sync/Refining button clarification + repaired audio visibility in Retrace app (Jun 15 at 3:22 AM)
S806 Understanding the purpose of pretool hooks in the project — do we need all of them? (Jun 15 at 3:22 AM)
### Jun 22, 2026
S1237 Live Audio UI fixes — scrollable history, Sync/Refining button clarification, repaired audio row labels — shipped to Retrace.app (Jun 22 at 8:18 AM)
### Jul 2, 2026
S1741 Dictation UX / OCR repair product-shape fix — hide legacy backfill from user-facing UI (Jul 2 at 5:00 AM)
### Aug 26, 2026
49834 2:15p 🔵 Audio audit partial results: 701K filesystem files, 879K DB paths, 177K missing files
49837 2:16p 🔵 Multiple analysis commands launched: word source code search, audio queries, unreferenced file details, duplicate detection, dbstat
49844 2:18p 🔵 User questioned pretool hook system purpose and necessity
49848 2:19p 🔵 Audio file storage analysis for Retrace application
49853 2:20p 🔵 User questions purpose and necessity of pretool hooks
49857 2:21p 🔵 User inquiry about pretool hooks purpose and necessity
49859 " 🔵 Investigation of audio segment writing and transcript rendering code paths
49860 2:22p 🔵 Audio processing pipeline uses writeAudioSegment across 5 managers with consistent pattern
49862 " 🔵 Primary session investigating Retrace app storage and git diffs for audio pipeline
49865 2:24p 🔵 User inquiring about pretool hooks purpose and necessity
49871 2:25p 🔵 Audio transcription system architecture and data scale discovered
49878 2:26p 🔵 Multi-pass audio transcription pipeline architecture with version tracking
49879 " 🔵 Audio storage and repair policy tests executing
49881 2:27p 🔵 Audio storage and repair policy tests compiling
49882 " 🔵 Waiting for audio policy tests compilation to complete
49884 " 🔵 Audio policy tests fail compilation - missing AudioStoragePolicy type
49886 2:28p 🔵 User inquiring about pretool hooks purpose and necessity
49888 2:29p 🔴 Running audio policy tests after patch application
49889 " 🔵 Waiting for audio policy tests compilation after patch
49891 2:30p 🔵 Audio policy tests compilation in progress

Access 563k tokens of past work via get_observations([IDs]) or mem-search skill.
</claude-mem-context>

## Noninteractive validation (13 November repair)

For background transcript review, keep an admission, a request to stop, a released
permit and a published comparison distinct. Run `LocalQualityReplayTests` with
`RETRACE_LOCAL_QUALITY_REPLAY_MODEL` pointing to the existing Turbo model,
`RETRACE_LOCAL_QUALITY_REPLAY_METAL=1` and `RETRACE_LOCAL_QUALITY_REPLAY_QUEUED=1`
on mains power with Low Power Mode off to exercise the automatic context filter
and a waiting saved recording. This authored fixture uses private SQLite and AAC.
It measures the review and the saved job's wait separately from live preview.

Use `AutomaticReviewBacklogTests` to exercise the coordinator, real AAC media,
SQLite and retained wording with 208,338 pending rows. The injected model and
grant clock test scheduling and publication only. `BackgroundProcessingGovernorTests`
covers the single shorter rest after a committed same-day review, including a
post-release CPU reading, lost grants, sleep, new saved speech and low power.
`AudioRefinementSchedulingPolicyTests` checks that the extra turn cannot take
the regular slot reserved for history. Measure real speed separately.

Run `python3 scripts/validate_noninteractive.py debug` for routine tests, optionally with `--filter`; run `release` for a separate optimised build. The runner clears all inherited Retrace opt-ins, disables live file logging, limits Swift concurrency to two and preserves 20 GiB disk headroom. Never use visible windows, native input, AppKit activation or computer use during ordinary validation. Schedule physical acceptance separately. `scripts/test_validate_noninteractive.py` checks environment isolation.

`App/LiveTranscriptionController.swift`, `Shared/Models/LiveTranscription.swift` and `App/Tests/LiveTranscriptionControllerTests.swift` implement the independent default-off microphone draft preview. The controller consumes a bounded secondary subscription to existing PCM and joins native cancellation. The independent `nativeFirstPassReuseTrialEnabled` gate is also off: `Shared/Models/NativeFirstPass.swift`, `App/NativeFirstPassCoverage.swift` and the Processing worker can reuse only explicitly finalized, exact microphone sample coverage tied to a newly saved AAC digest. Reused text remains a searchable `needs_repair` row for separate quiet-time CPU correction; incomplete/system coverage retains CPU fallback. Drafts cannot trigger markers. Source inactivity joins the recognizer until packets return. `NativeFirstPassCoverageTests` and `NativeFirstPassPersistenceTests` cover controlled native output, private AAC/SQLite and restart/cancellation/deletion. The opt-in continuous framework coverage test and recognition/energy acceptance remain separate. See `docs/phased-native-first-pass-20261113.md`.

`App/Tests/LiveTranscriptionNativeTests.swift` is a separate opt-in silent replay of the checked-in, hash-pinned Karen Australian English PCM fixture. Set `RETRACE_LIVE_DRAFT_NATIVE_TEST=1` for real native streaming timings and a critical-negation phrase check; unavailable assets skip without download. A passing authored replay is not physical speech p95 or whole-system energy acceptance.

`Shared/Models/AudioPreparationStatus.swift` contains bounded first-pass/review queue observations with observation times and lower-bound counts. `AudioTranscriptionQueries.getPendingAudioSummary` reads at most 1001 indexed candidates per lane; `AudioProcessingManager` caches observations every 30 seconds. Live and operations snapshots consume this cache, never scan files or count an entire audio table in view code.


`App/AudioWriterPolicy.swift` snapshots the single production rollback preference
`audioContainerPaddingCompactionDisabled` when `ServiceContainer` is constructed.
New production AAC output is compacted by default in the audio-delivery candidate;
private in-memory/test containers explicitly retain ordinary AAC output. All five
writer factories (startup, private tests, initialization/backfill, refinement and
model-upgrade backfill) use the same immutable policy. `AudioSegmentWriter` itself
still defaults the option off. `AudioWriterPolicyTests` uses private preferences
and real AAC to check default, rollback, stable ownership and untouched existing
files. `NativeFirstPassPersistenceTests` additionally binds the final compacted AAC
digest and byte size to searchable pending native text. Native speech gates remain
off. This source integration is not installed; see
`docs/audio-delivery-integration-20261113.md` for the build/acceptance state.
