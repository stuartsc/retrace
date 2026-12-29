# UI Module - Agent Instructions

The Audio settings card in `Views/Settings/LivePreviewDecoderSettingsView.swift` configures only the local live-preview fallback. Display the requested compute mode and the running model separately. A read of preferences or an available Metal device alone cannot verify which model returned words.

`Components/LiveCaptionsPanel.swift` opens an optional, nonactivating panel from Live. It shares the conversation model’s bounded draft stream, keeps it subscribed while the dashboard is hidden, and draws captions in a view with no accessibility text or tooltips. Native window controls and the main transcript retain their own accessibility. Register the panel before attaching words and order it out before releasing its capture protection. A protected recording failure dismisses the panel. Use `LiveConversationTests` for headless visibility, accessibility and subscription coverage. Check actual focus and capture exclusion across displays and Spaces in a scheduled physical run.

You are the **UI** agent responsible for building the SwiftUI interface for Retrace.

The October 21 candidate's Live interval search uses App `LiveContextSearchService`
for bounded pages across saved transcripts, OCR, app/window observations, notes,
markers/ranges and available speaker enrichment. Per-source omissions remain visible.
Copy context uses source-qualified references and repeats App revalidation after
the user reviews its preview. A selected screen can be copied without audio.
`MarkerContextWindowController` supports audio-only markers and explicitly authored
manual/pinned ranges; it joins prior marker playback before replacing/reopening a
window. Coarse recognition anchors are labelled enclosing speech, never exact words.
Speaker corrections retain the full first pass separately and refresh the exact
selected job, including results beyond the first page. They do not change Outlook
enrollment. Settings exposes explicit speech asset preparation, private companion
Keychain configuration and individually granted MCP clients. Opening views reads
App-owned status and saved evidence; it does not activate a model or connection.
Marker range cards consume App-owned `ContextRangePresentationService` results,
never raw stored proposals. Unavailable or unverified sources remove inherited
explanations and times while preserving separate user notes. Edits and pinning
revalidate the exact presentation and preserve origin/provenance. Related source
or policy invalidation clears cards, search results, selections and copy previews
before any awaited refresh; unrelated capture and OCR preserve historical review.
Every source notification still rejects reads in progress. App supplies bounded
process-local dependency identities; unknown or overflowing mutations clear
conservatively. Editor input remains separate. `MarkerContextViewModelTests` and
`LiveContextSearchModelTests` cover durable writes, preserved provenance, held
refreshes, unavailable sources and late results after hiding. Source changes and
authored fixture tests are not installed acceptance. `CompanionWorkspaceModel`
reads validated retained labels even when its transport is unconfigured or offline;
disconnecting does not erase saved corrections or activate a connection.

Live's `LiveTranscriptProjection` orders saved turns and recordings newest first.
`ConversationReading` merges current authorised live utterances with proven
saved revisions for the main reader. Use the store, capture track, generation,
continuity and integer sample ranges. A timestamp or phrase match cannot join
speech or establish a speaker. Keep floating captions bounded to three lines.
The reader shows words, names and their times. **Details** owns the preparation
counts, individual pending recordings, screens and the exact historical actions.
`LiveTranscriptFeed` folds adjacent waiting recordings for display and exposes exact
row IDs for the latest readable saved words and refined words. Every recording
remains addressable. Checking for earlier words uses the existing native cursors,
at most three pages per user action, and obeys the same source and display fences.
`LiveTranscriptReadingViewTests` exercises the dashboard in a window that is never
shown. Its optional PNG export uses authored recordings.
Exact first-pass row proofs collapse repeated batch text into a full-original
disclosure; pending and unmatched rows stay visible, and time/text similarity never
links recordings or speakers. Anonymous cluster labels are scoped to their job;
manual names and unconfirmed suggestions remain distinct. Bounded speaker/audio
pages keep the current reading snapshot until Return to live, which follows the
top. A lazy stack requests the next bounded cursor page near its trailing rows;
there is no 30-minute or 500-record browsing cutoff. Date controls scope explicit
searches only. `LiveTranscriptPresentationPage` and its manual page controls are
removed. Realized native rows are a canonical ordered subset, not the complete
loaded model. Small record payloads remain retained for the current browsing session;
Return to live resets them to the current head page. Selected turns resolve through App `CompanionTurnReference` before screen
selection, Copy or verified source-sample playback; wall-to-screen association is
explicitly approximate. Source/correction invalidation clears affected material.
`LiveTranscriptProjectionTests` covers ordering, provenance, bounded coverage,
history stability and audio-only intervals. Native render fixtures use authored
private SQLite/AAC and retained speaker results. The optional debug-only
`RETRACE_TEST_NATIVE_LIVE_CONTEXT_AX_PROBE=1` holds a visible nonactivating test
panel for 30 seconds for external AX inspection; ordinary runs do not wait.
The Conversation reader pauses when native wheel, keyboard or scrollbar input
moves its viewport into older words. Returning to the newest edge resumes live
words. A gesture at the top and a programmatic scroll leave following unchanged.
The Voice markers action opens the existing Audio
settings editor at both widths. Copy shares App's total reference limit across all
sources and reports omitted-source counts in both preview and copied text.

Native validation inventory updated 22 October: `LiveContextNativeViewTests`
uses a debug-only unencrypted private SQLite owner, canonical migrations and an
initialized sequence row to avoid installed encryption preferences and Rewind
metadata probes. `RETRACE_TEST_NATIVE_LIVE_CONTEXT_INPUT=1` additionally requires
the visible fixture and disabled debug file logging. It observes actual keyboard
and wheel input at both widths, an authored arrival while history stays pinned,
Return to live and initial positioning at the newest end; the fixture must not
repair the viewport before asserting that initial state. `LiveContextSettingsNativeTests`
uses private App owners and the actual polling cards to inspect draft text,
capabilities, native popup tracking and navigation, without creating a client or
starting devices, a listener or playback. `NativeAppKitObservationLoop` starts
`NSApp.run` from a native callback after the async test suspends and ends each
observation after 90 seconds; callers also require an external process watchdog.
Passing an authored interaction run does not prove the installed crash is fixed.
Initial-follow source changes remain under native verification in the Live ledger.

Live audio pages and exact retained-row reads use App's stable `LiveAudioContextReader`;
continuations never cross reader instances. Only typed pre-query `connectionBusy`
admission failures retry within the same refresh (three attempts, cancellable 50/150 ms
backoff). Budget, continuation, closed and other failures remain visible without retry.
Diagnostics record fixed failure categories only on transitions, never source content.
Pending recording messages use selectable text so native reading keys have the same
scoped noneditable responder as completed transcripts. The additional debug-only
`RETRACE_TEST_NATIVE_LIVE_CONTEXT_PENDING_INPUT=1` selector
`testPendingOnlyWorkspaceSupportsNativeReadingInputAtBothWidths` requires the existing
INPUT, VISIBLE and disabled-file-logging flags. It renders 100 private authored pending
rows through the lazy transcript stack and observes a real click, Page Down, arrival,
Return, wheel and second Return at each width for 90 seconds; it never forces focus,
starts capture, or repairs the viewport. Source regressions are not installed acceptance.

The responsive workspace keeps the transcript under one `AnyLayout` child across
the 900-point breakpoint and compact pane switches. Invisible transcript panes
withhold focus, input observation and accessibility children; screen text expansion
still unmounts when its pane hides. `RETRACE_TEST_NATIVE_LIVE_CONTEXT_LAYOUT=1`
selects `testResponsiveWorkspaceRetainsPinnedTranscriptAcrossResizeAndCompactTabs`:
a private 12-second AppKit loop resizes 1480/820, presses actual compact tab actions,
and checks native scroll/document identity, canonical page and reading-row offset,
hidden input and Return to live. It uses authored pending rows and no capture.
The separate real-input fixture remains the keyboard/wheel acceptance path; hidden
compact-pane accessibility requires a separate external AX check, not raw internal
SwiftUI traversal.

Live distinguishes an unfinished check of earlier recordings from proof of more
matching recordings. Visible lazy trailing rows request older pages; an empty partial
page continues only while the footer remains visible, with a cancellable yield
between bounded reads. Background head refreshes preserve retained continuation
and coverage; they do not drain older history. Copy previews and copied material
include the same unresolved coverage notice, including interval-search omissions.
A head refresh cannot satisfy a queued older-page request; one owned refresh still
coalesces duplicate older requests and cancels them on hide or scope invalidation.

**Status**: ✅ Fully implemented with modern SwiftUI design. Timeline, dashboard, search, settings, onboarding, feedback, audio transcripts, and push-to-dictate views all working. Global hotkeys use the user's saved Settings → General configuration; use the menu labels when documenting a smoke sequence instead of assuming default keys. Menu bar integration complete. **Apple Silicon required**.

## Your Directory

The October 1 V23 CPU repair adds `Components/ResourceUsageCard.swift` and a
System Monitor audio-preparation status/Process now control. Views read the
App-owned cached sampler; opening a view must not start another resource loop.
The October 19 recovery candidate shares admission with current/historical OCR.
`SearchViewModel` sends the same committed query to screen and audio readers;
`SpotlightSearchOverlay` opens a freshly validated exact transcript without
substituting a nearby screen. `TranscriptWindowController.showExactSearchResult`
pins that row independently of timeline refresh. The Live workspace now reads
bounded saved transcripts and exact screen context locally; the Operating Brief
client, cache writer, settings and Activity Pulse presentation have been removed.
System Monitor describes shared audio/OCR admission and avoids recommending
higher OCR priority when a backlog is deferred. Process CPU capacity labels wait
for a real sampler baseline instead of presenting the empty snapshot's one-core
placeholder as measured hardware.
`ProcessCPULogReader` bounds diagnostic reads to a 4 MiB tail, 128 KiB records
and 256 samples, rejects symlinks/nonregular files and honours cancellation.
`ProcessCPULogReaderTests` exercises real sparse 2 GiB files, tail ordering,
oversized/unfinished records, cancellation after opening, and a partial native
sampler aggregate followed by a complete retry. `ProcessCPUMonitor` caps its
in-memory window to the same record limit and performs no automatic log rewrite.
Sampler tests inject private paths; debug-only task-local checkpoints never
replace the real reader, process sampler or decoder.
`StorageUsagePresentation` selects the same cached complete/partial report for
Dashboard and Settings. Dashboard no longer runs `du` or presents a screen-only
growth estimate as total storage. Its cancellable five-second cache read starts
no filesystem scan. `StorageUsagePresentationTests` uses real private files and
the native scanner to check audio, rollback copies, incomplete scans and cached
reads. The Info.plist ATS exceptions name only the private primary IP and IPv4/
IPv6 loopback; packaging must copy this reviewed dictionary before signing.

```
UI/
├── Assets.xcassets/
│   ├── AppIcon.appiconset/             # App icon assets
│   └── CreatorProfile.imageset/        # Creator profile image shown in onboarding/milestones
├── Views/
│   ├── Timeline/
│   │   ├── ExactEvidenceView.swift          # Shared exact image/context inspector and retained-media states
│   │   └── EvidenceTextView.swift           # Bounded OCR pages with explicit continuation and provenance
│   ├── FullscreenTimeline/
│   │   ├── SimpleTimelineView.swift      # Active timeline, frame canvas and search selection
│   │   ├── TimelineWindowController.swift # Timeline presentation and focus lifecycle
│   │   ├── SpotlightSearchOverlay.swift # Primary search overlay UI
│   │   └── SearchFilterBar.swift        # Search filters and controls
│   ├── Dashboard/
│   │   ├── DashboardSavedRecordings.swift # Visible recent saved audio with explicit playback before transcription
│   │   ├── DashboardWindowController.swift # Persistent Settings/dashboard destinations and native presentation
│   │   ├── ScreenshotEvidencePreview.swift # Shared immutable evidence selection and verified screenshot preview
│   │   ├── DashboardView.swift          # Dashboard routing, dictation and visual memory
│   │   ├── LiveContextWorkspaceView.swift # Resizable transcript/screen workspace and reviewed copy preview
│   │   ├── LiveContextScrollInteractionObserver.swift # Native reading input and bounded initial following
│   │   ├── TimelineMarkersPanel.swift   # Bounded marker pages and revision-checked edits
│   │   ├── MarkerContextWindowController.swift # Exact marker ranges and joined playback lifetime
│   │   ├── DashboardVoiceLayout.swift   # Dashboard layout, transcript, and screenshot policies
│   │   ├── ChangelogView.swift          # Appcast-powered release notes view
│   │   ├── AnalyticsCard.swift          # Stats widgets
│   │   ├── MigrationPanel.swift         # Import UI
│   │   └── SupportLink.swift            # Twitter/support
│   ├── Audio/
│   │   ├── TranscriptAudioPlayback.swift # Cancellable native playback and bounded recording ranges
│   │   ├── TranscriptRecordingLoader.swift # Bounded pending/activity reads shared by panel open and refresh
│   │   ├── TranscriptContentView.swift  # Continuous transcript display
│   │   └── TranscriptWindowController.swift # Transcript window lifecycle
│   └── Settings/
│       ├── SettingsView.swift           # Settings root and all General/Capture/Storage/Privacy/Power sections
│       ├── AudioSessionSettingsView.swift # App-owned microphone settings and runtime state
│       ├── VoiceMarkerRulesView.swift   # Literal microphone rules and acknowledgement preferences
│       ├── CompanionSettingsView.swift # Explicit private companion configuration and status
│       └── CommandAccessSettingsView.swift # Per-client capabilities, expiry and revocation
├── Components/
│   ├── StorageUsageCard.swift          # Periodic categorized accounting, cached reads and explicit refresh
│   ├── StorageUsagePresentation.swift  # Shared cached totals, unknown/partial states and measurement age
│   ├── AppResourceBundle.swift          # Packaged app resource bundle and SwiftPM/Xcode fallbacks
│   ├── ApplicationTerminationWorkflow.swift # Coalesced startup cancellation and async metrics/service shutdown before Quit
│   ├── TimelineSessionMetrics.swift     # Shared duration/scrub write ownership and acknowledgement across hide/Quit/retry
│   ├── BoundingBoxOverlay.swift         # Text region highlighting
│   ├── SearchEvidenceThumbnailLoader.swift # Bounded exact-source search previews and cancellable row presentation
│   ├── SessionTimeline.swift            # App session visualization
│   ├── DeeplinkHandler.swift            # URL scheme routing
│   ├── ProcessCPUMonitor.swift          # Optional process CPU/memory diagnostics with a bounded recent window
│   ├── ProcessCPULogReader.swift        # Bounded cancellable diagnostic tail reader; never a recording reader
│   ├── ProcessCPUSummaryCard.swift      # System Monitor CPU table/card UI
│   └── ProcessMemorySummaryCard.swift   # System Monitor memory table/card UI
├── ViewModels/
│   ├── EvidenceViewModel.swift           # Cancellable exact selection independent of activity/project queries
│   ├── EvidenceTextViewModel.swift       # One bounded text page, revalidated back/forward navigation
│   ├── SimpleTimelineViewModel.swift     # Active historical timeline state and media loading
│   ├── SearchViewModel.swift
│   ├── DashboardViewModel.swift
│   ├── LiveContextWorkspaceModel.swift   # Bounded local audio/screen reads, pinned history and action revalidation
│   ├── LiveTranscriptProjection.swift  # Chronological turns and original-text provenance
│   ├── LiveContextSearchModel.swift    # Bounded multi-source search and invalidation
│   ├── MarkerContextViewModel.swift    # Validated proposals, manual ranges and pinning
│   ├── CommandAccessViewModel.swift    # Explicit grants and transient bearer presentation
│   └── SettingsViewModel.swift
└── Tests/
    ├── StorageUsagePresentationTests.swift # Real-file complete/partial totals and cache-only presentation
    ├── ProcessCPULogReaderTests.swift   # Real-file size/record bounds, cancellation and no partial-log rewrite prerequisite
    ├── DashboardSavedRecordingsTests.swift # Pending Live recordings and owned refresh/playback lifetime
    ├── ApplicationTerminationWorkflowTests.swift # Async Quit/startup ordering, retry and real SQLite commit-before-close regressions
    ├── TimelineSessionMetricsTests.swift # Real SQLite retry, partial failure, hide/reopen, reconfiguration and timeout acknowledgements
    ├── DashboardScreenshotIdentityTests.swift # Real native/imported SQLite collisions through list and selection policy
    ├── DashboardSettingsRoutingTests.swift # Native offscreen menu/notification and cold/hidden Settings routing
    ├── EvidenceViewModelTests.swift      # Real SQLite retained text, revision refresh and compatibility evidence
    ├── EvidenceTextViewModelTests.swift  # Real SQLite bounded pages, privacy changes and stale completion
    ├── TimelineEvidenceSelectionTests.swift # Exact search/frame selection, late work and timeline pinning
    ├── TimelineOriginalFrameTests.swift # Private SQLite/WAL/HEVC image reads, native canvas/reopen, paging/trim and cancellation races
    ├── SearchEvidenceThumbnailTests.swift # Real SQLite source/privacy/deletion checks before thumbnail exposure
    ├── SearchQueryPreservationTests.swift # Native input/replay, real SQLite dispatch/metrics, exclusions and continuation regressions
    ├── AppResourceBundleTests.swift      # Real app/resource bundle layout and lazy fallback checks
    ├── TestLogger.swift                  # UI behavior + deeplink parsing tests
    ├── HotkeyShortcutTests.swift       # Hold timing and mapping to the shortcuts macOS registers
    ├── HotkeyHoldReleasePolicyTests.swift # Hold-hotkey modifier release regression tests
    ├── DashboardVoiceLayoutTests.swift   # Voice-first dashboard layout policy tests
    ├── DashboardSelectedFrameRefreshTests.swift # Real SQLite selected-frame OCR refresh and cancellation regressions
    ├── LiveContextWorkspaceTests.swift    # Native SQLite pending rows, history stability and cancelled-read ownership
    ├── LiveContextScrollInteractionTests.swift # Native input attribution and following policy
    ├── LiveContextNativeViewTests.swift # Opt-in authored rendering, actual reading input and arrival stability
    ├── LiveContextSettingsNativeTests.swift # Opt-in actual settings controls and polling with private App owners
    ├── NativeAppKitObservationLoop.swift # Shared bounded native event-loop helper; external watchdog required
    ├── ProcessCPUMonitorPolicyTests.swift # System monitor launch-sampling policy tests
    ├── TimelineBackgroundRefreshPolicyTests.swift # Hidden timeline background-work opt-in policy tests
    ├── TranscriptAudioPlaybackTests.swift # Real AAC/SQLite, muted native seeking, completion and cancellation
    ├── TranscriptRecordingVisibilityTests.swift # Saved pending rows, bounded pages, playback and delayed-read ownership
    └── TranscriptCursorPolicyTests.swift # Audio transcript cursor stack regression tests
```

## Feature Requirements

### Transcript audio playback

Root coordinates the UI playback owner, App's configured audio-storage directory accessor and Database's `audio_transcript_playback` metric. No Shared contract or recording format changes are needed. Each playable row owns its original audio range; ambient rows with recordings stay separate. File checks and media loading run off main. Resolve both canonical batch and retained legacy sentence paths using the writer's filename start time; a missing sentence can fall back to its retained batch. Do not create duplicate clips. One panel-owned player seeks to the row start, stops at its end and is cancelled on selection replacement or either close route. Late loads, item callbacks and refreshes cannot revive a closed selection. Metrics contain only categorical outcome/source fields. Finder remains an explicit separate button.

Saved recordings must be visible before transcription completes. `TranscriptRecordingLoader` includes pending/activity rows while preserving the query's latest-pass predicate. The Timeline panel bounds a one-hour window to 1,000 rows with an explicit overflow notice, and refreshes visible stationary selections every fifteen seconds. Initial reads have an owned generation and cancellation lifetime; duplicate callers join without taking ownership. Closing or replacing a source rejects late results. Refresh never raises the panel, starts playback or starts transcription. See `docs/audio-recording-visibility-repair.md` for the explicit authored-AAC test fixture and native encoding limitations in the current execution session.

`DashboardSavedRecordingsModel` retains the previous small recording-page implementation and its playback regressions; the current Live workspace uses `LiveContextWorkspaceModel`. It reads twelve newest audio entries plus one sentinel, retains exact media requests and discloses omissions before filtering missing paths. The eight-second refresh runs only while Live is visible. Source/tab/window invalidation clears rows and stops playback; an old cancelled read remains owned until it finishes, including through rapid reopening. Completed transcript blocks retain their original recording dates. Neither UI path admits background inference.

### Live transcript and screen workspace

The Live tab uses the available content height without dashboard statistic tiles.
Transcript and Screen context start at a 60/40 split with a draggable, accessible
divider; widths below 900 points use Transcript/Screen tabs. `LiveContextWorkspaceModel`
owns one bounded read at a time, keeps cancelled reads until completion and fences
late publication on range, source, tab and window changes. All history is the
browsing default. Optional search dates never reconfigure the transcript browser;
explicit interval handoffs retain their requested scope until Return to live. Pending recordings remain visible before text is prepared. Latest
text time is the saved transcript's end time, never the current clock or pending
capture time. Existing recordings have no speaker identity: the UI says unassigned.
Opening Live starts no transcription, model or network client.

Scrolling or selecting a transcript pauses automatic replacement of the visible
rows. Return to live explicitly restores current pages. Selecting audio scopes
screens to that recording's actual interval; no nearby frame is substituted.
Screen rows keep their source-generation proof and reuse the exact evidence reader.
Source changes clear displayed pixels and playback immediately. Copy context opens
a review preview first and revalidates the complete retained audio rows and exact
screen reference both before preview and before clipboard publication. Playback
also revalidates the latest retained row before reading its saved media range.
Audio rows remain local legacy identities; they are not claimed as V30 immutable
transcript evidence. Historical metric values and shared Outlook services stay intact.

### Application termination

`ApplicationTerminationWorkflow` owns one launch task and one confirmed-Quit drain. Repeated Quit stays `terminateLater` while coordinator shutdown preparation, metrics, cancelled initialization and coordinator shutdown are awaited in that order. Preparation permanently fences recording entry points and cancels owned startup before the join. Startup cancellation checkpoints must prevent a late autostart or window reveal; normal startup runs once. The coordinator's shutdown route preserves recording intent for the next launch. A service shutdown failure replies false, reports that services may be partially stopped and permits a fresh Quit attempt without restarting initialization. Ask, Run in Background and Cancel retain their existing behavior.

`TimelineSessionMetrics` owns duration/scrub increments across hide, reopen and Quit. It bounds pending state to two numeric totals and serializes writes; each acknowledgement consumes only the written increment. A retry therefore retains unacknowledged values without replaying committed ones or clearing a newer session. The timeout remains cooperative: even on expiry the owned writer is cancelled and joined before database closure. A failed flush is logged, and no durable metric success is inferred from it.

`VoiceMarkerStatusModel` reads the App-owned recognition status; opening Live or Settings never creates a view-owned recognizer. A voice acknowledgement requires rereading an active spoken marker, and provisional recognition remains labelled until the durable observation confirms it. Undo uses the current marker revision. Settings saves disabled-default rules through `TimelineMarkerService`; acknowledgement sound is independently default-off. `TranscriptAudioPlayback` acquires the shared acoustic suppression gate before audible start/resume and releases on pause/clear/deinit; muted fixtures acquire no lease. Frame-only timeline players are muted. Actual voice recognition, sound emission and capture ownership remain in App.

Advanced Settings exposes local MCP access through the App-owned `RetraceCommandAccessService`. No capabilities are preselected for a new client. Creation preserves the disabled listener until explicitly enabled; permissions and expiry are per client, and revocation uses the canonical service. The returned bearer is shown once, never logged or persisted by UI, and cleared on dismissal/Settings close (including late creation completion). Clipboard copies are explicit and marked concealed/transient. `CommandAccessViewModelTests` uses a private client store and named pasteboard; it does not alter the installed client configuration or desktop clipboard.

Shortcut reloads call `TimelineWindowController.configure(coordinator:)` again with the same app coordinator. They must retain the existing metric owner and pending drain. A different coordinator requires a separate controller lifetime; replacement is rejected before changing controller state so pending metrics cannot move to another database.

### Progressive recall (Phase 2 scope)

Stuart's September 14 direction is evidence collection and exact replay. Remove project assignment, visit/episode grouping, focus-duration presentation and correction controls from the active UI. Preserve captured data and historical protocol compatibility. Optional bookmarking/selection of evidence is a roadmap possibility only. The standalone Activity & Evidence product surface is being retired in favour of the main Screenshots image/OCR/context inspector.

The Capture settings card owns the existing context opt-in. Its async initial read is fenced against concurrent setting changes; publish the setter acknowledgement only after the coordinator returns. Existing capture preferences and master pause remain authoritative.

Keep exact evidence selection independent of activity queries and correction/projection loading. A search result stays inside the historical timeline; it must not close that window or restore the previous foreground app. Validate the entire source/store/frame/time/revision reference, including already-indexed hits. Missing or denied evidence stays explicitly unavailable; never substitute a nearby frame, current capture or mutable OCR revision.

Evidence presentation uses cancellable async dependencies and request generations. Coalesce duplicate in-flight requests, fence late source/image/OCR/neighbourhood results, and cancel on explicit scrub, new selection or close. Structured text, geometry and context come from the same immutable observation. Unknown ownership and legacy highlight limitations remain explicit. New actions emit safe `progressive_recall_action` or existing screenshot metrics and critical opens record latency.

The initiating async caller owns cancellation of its newly created evidence or text-page task. Cancelling a duplicate caller that merely joined must not cancel the shared request. Guard cancellation cleanup by the request generation so it cannot close a later selection. Keep complete OCR matching out of SwiftUI rendering: calculate the matched source-qualified row IDs in cancellable background work keyed by query, source epoch and row/text revision, then render that result.

V22 canonical writers reject changing a retained native capture timestamp. The deliberate corruption cases in `DashboardScreenshotIdentityTests` disable only their private in-memory fixture's timestamp guard, preserving reader-side rejection coverage for externally altered or legacy rows. Production identity guards must remain enabled.

`SpotlightSearchOverlay` previews resolve the original `SearchResult` proof through the exact evidence service on every row appearance. They do not expose the old memory/disk thumbnail cache or look up media and OCR nodes by bare IDs. A shared actor limits decoding to two concurrent requests and 32 queued requests; Core Graphics resizing runs off main. Per-row pixels are cleared on disappearance, and cancellation plus request identity prevent late publication. Previews show the full verified image without cropping to mutable OCR nodes; exact evidence owns immutable block highlighting. `search.thumbnail.exact` records latency.

### 1. Timeline View (Primary Interface)

**Activation**: **Open Timeline** in the menu bar, or the user's configured global shortcut in Settings → General.

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  [Search Bar]                      [Settings] [•••] │
├─────────────────────────────────────────────────────┤
│                                                     │
│              [Large Frame Preview]                  │
│                  (current frame)                    │
│                                                     │
├─────────────────────────────────────────────────────┤
│  ◄──────────────────────────────────────────────►  │
│  [════════════════════════════════════════════]     │
│  ^                     ^                      ^     │
│  9:00 AM            12:00 PM               3:00 PM  │
│                                                     │
│  [Chrome] [VS Code] [Slack] [Chrome] [Terminal]    │
│   ━━━━━━  ━━━━━━━━  ━━━━━  ━━━━━━━━  ━━━━━━━━━     │
└─────────────────────────────────────────────────────┘
```

**Features**:
- **Horizontal scrolling**: Click and drag, or use arrow keys
- **Zoom levels**: Hour / Day / Week views
- **Frame thumbnails**: Show every Nth frame based on zoom level
- **Session markers**: Color-coded bars showing app usage periods
- **Hover preview**: Show frame thumbnail on hover
- **Click to jump**: Click any point to jump to that timestamp
- **Smooth scrolling**: 60fps animations
- **Keyboard navigation**:
  - `←/→`: Previous/next frame
  - `Shift+←/→`: Jump 1 minute
  - `Cmd+←/→`: Jump 1 hour
  - `Space`: Play/pause auto-scroll
  - `Cmd+K`: Open global recorded-text search
  - `Cmd+F`: Toggle search within the current frame
  - `/`: Focus search bar

**Session Indicators**:
- Each app session is a horizontal bar with:
  - App icon
  - App name
  - Duration
  - Color based on app bundle ID (consistent hashing)
- Click session to filter timeline to that app
- Hover to see metadata (window title, URL if browser)

**Performance**:
- Virtualized scrolling (only render visible thumbnails)
- Lazy load frames as needed
- Cache thumbnails in memory (LRU eviction)
- Background thumbnail generation

### 2. Search View

**Activation**:
- Keyboard shortcut in the timeline: `Cmd+K` (global recorded-text search)
- Click search bar in timeline

`Cmd+F` toggles **Search this frame**; it does not open global search.

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  Search: [error message in chrome         ] [⌘K]   │
│  Filters: [App ▼] [Date ▼] [OCR/Audio ▼]           │
├─────────────────────────────────────────────────────┤
│  Results (142 matches)                              │
│  ┌──────────────────────────────────────────────┐  │
│  │ [Thumbnail] Chrome • 2:34 PM                 │  │
│  │             Error message in console.log     │  │
│  │             ...cannot read property of null  │  │
│  └──────────────────────────────────────────────┘  │
│  ┌──────────────────────────────────────────────┐  │
│  │ [Thumbnail] VS Code • 2:31 PM                │  │
│  │             // TODO: fix error handling      │  │
│  │             throw new Error('message')       │  │
│  └──────────────────────────────────────────────┘  │
│  ...                                                │
└─────────────────────────────────────────────────────┘
```

**Features**:
- **Submission**: Enter submits the question; typing alone does not search. Filter changes after a submission re-run with a 300ms debounce.
- **Filters**:
  - App filter (multiselect dropdown)
  - Date range picker
  - Content type (OCR text / Audio transcription)
- **Result row shows**:
  - Frame thumbnail
  - Timestamp (formatted: "Today 2:34 PM", "Yesterday", "Jan 15")
  - App icon + name
  - Text snippet with **highlighted match**
  - Relevance score (FTS ranking)
- **Click result**: Opens frame viewer with highlights
- **Keyboard navigation**:
  - `↑/↓`: Navigate results
  - `Enter`: Open selected result
  - `Esc`: Close search
  - `Cmd+↑/↓`: Jump to first/last result

Phase 2D query preservation retains the complete original question, including quoted content, Unicode and whitespace, through input, recent-entry persistence/replay, corrective reruns and result continuation. Explicit exclusion chips and app/date/metadata restrictions keep their existing meaning; chip normalization must not normalize the editable question. Recent-entry deduplication keeps its normalized key while storing the original submitted text. A continuation belongs to the committed question, even when an unsubmitted draft changes; changed explicit filters still invalidate its cursor. The former 15-word cap silently discarded suffix conditions and exclusions and has been removed. Runtime validation is tracked separately in the progressive-recall ledger.

`SearchViewModel` has one internal initializer for owned defaults/cache locations and search/metric delivery. The public initializer keeps production defaults and background maintenance. Tests use private defaults/cache files, dormant in-memory services and real SQLite dispatch; do not construct a default coordinator or access the user's recent-search cache. Native field tests call the actual delegate without creating or activating a window and use a private pasteboard.

Search submissions retain the existing `searches` and `filtered_search_query` metrics. Filtered-search metadata is serialized off main as a JSON object with the complete query and filter object; malformed or non-object filters are refused with a content-free diagnostic. The returned discardable task permits deterministic completion checks against an isolated metrics database.

**Deeplinks**:

Format (canonical): `retrace://search?q={query}&t={unix_ms}&app={bundle_id}`
Legacy compatibility: `timestamp={unix_ms}` is also accepted.

Examples:
```
retrace://search?q=error&t=1704067200000
retrace://search?q=password&app=com.google.Chrome
retrace://search?timestamp=1704067200000
```

Implementation:
```swift
// In DeeplinkHandler.swift
func handleURL(_ url: URL) {
    guard url.scheme == "retrace" else { return }

    let params = url.queryParameters
    let timestampMs = params["t"] ?? params["timestamp"]   // support both keys
    let timestamp = timestampMs.flatMap(Int64.init).map { Date(timeIntervalSince1970: TimeInterval($0) / 1000.0) }

    switch url.host {
    case "search":
        let query = params["q"]
        let app = params["app"]

        openSearch(query: query, timestamp: timestamp, app: app)
    case "timeline":
        openTimeline(at: timestamp)
    default:
        break
    }
}
```

**Share functionality**:
- Right-click result → Copy Link
- Generates deeplink to share with others (or paste into notes)

### 3. Frame Viewer with Bounding Box Highlighting

**When**: Opened by clicking a search result

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  ← Back to Results        Chrome • 2:34 PM    [×]   │
├─────────────────────────────────────────────────────┤
│                                                     │
│          ┌─────────────────────────┐               │
│          │  [Screenshot]           │               │
│          │                         │               │
│          │  ┏━━━━━━━━━━━┓         │  <-- Highlighted │
│          │  ┃error message┃         │      bounding   │
│          │  ┗━━━━━━━━━━━┛         │      boxes      │
│          │                         │               │
│          └─────────────────────────┘               │
│                                                     │
│  OCR Text Detected:                                │
│  • "error message" (confidence: 0.98) [MATCH]      │
│  • "console.log"   (confidence: 0.95)              │
│  • "cannot read"   (confidence: 0.92) [MATCH]      │
│                                                     │
│  [< Previous Match]        [Next Match >]          │
└─────────────────────────────────────────────────────┘
```

**Features**:
- **Bounding boxes**: Red rectangles around search matches
- **Hover box**: Show confidence score and full text
- **Multiple matches**: Navigate between matches on same frame
- **Zoom/pan**: Pinch to zoom, drag to pan
- **Copy text**: Right-click box → Copy text
- **OCR list**: Show all detected text regions below frame
- **Keyboard shortcuts**:
  - `Tab`: Next match on frame
  - `Shift+Tab`: Previous match
  - `Cmd++/-`: Zoom in/out
  - `Esc`: Close viewer

**Implementation**:
```swift
struct BoundingBoxOverlay: View {
    let regions: [TextRegion]
    let searchQuery: String
    @State private var hoveredRegion: TextRegion?

    var body: some View {
        GeometryReader { geometry in
            ForEach(regions) { region in
                Rectangle()
                    .stroke(region.matchesQuery ? Color.red : Color.blue, lineWidth: 2)
                    .frame(width: region.width, height: region.height)
                    .position(x: region.x, y: region.y)
                    .onHover { isHovered in
                        hoveredRegion = isHovered ? region : nil
                    }
                    .popover(isPresented: .constant(hoveredRegion == region)) {
                        VStack {
                            Text(region.text)
                            Text("Confidence: \(region.confidence ?? 0, format: .percent)")
                        }
                    }
            }
        }
    }
}
```

### 4. Dashboard View

**Activation**: Default landing screen

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  Retrace Dashboard                    [Settings ⚙]  │
├─────────────────────────────────────────────────────┤
│  ┌──────────────┐  ┌──────────────┐  ┌───────────┐ │
│  │ 2.3M Frames  │  │ 147 GB Total │  │ 127 Days  │ │
│  │ Captured     │  │ Storage Used │  │ Recording │ │
│  └──────────────┘  └──────────────┘  └───────────┘ │
│                                                     │
│  Recent Activity                                    │
│  ┌─────────────────────────────────────────────┐  │
│  │ [Chart: Frames captured per hour]           │  │
│  │                                              │  │
│  └─────────────────────────────────────────────┘  │
│                                                     │
│  Top Apps                                          │
│  1. Chrome         14.2 hours (23%)               │
│  2. VS Code        11.7 hours (19%)               │
│  3. Slack           8.3 hours (14%)               │
│                                                     │
│  ┌─────────────────────────────────────────────┐  │
│  │ Import from Rewind AI                        │  │
│  │ [Scan for Data] or [Select Folder...]       │  │
│  │                                              │  │
│  │ Status: Ready to import                      │  │
│  └─────────────────────────────────────────────┘  │
│                                                     │
│  Made with ♥ by @haseab • x.com/haseab_            │
└─────────────────────────────────────────────────────┘
```

**Analytics Cards**:

1. **Capture Stats**:
   - Total frames captured
   - Frames today / this week
   - Average FPS achieved
   - Deduplication rate

2. **Storage Stats**:
   - Total storage used (GB)
   - Video files vs metadata
   - Frames per GB ratio
   - Estimated time until disk full

3. **Time Tracked**:
   - Days of recording
   - Active vs idle time
   - Longest continuous session
   - Recording uptime %

4. **Search Stats**:
   - Total searchable documents
   - Text regions indexed
   - Average search latency
   - Most searched terms

5. **Activity Chart** (SwiftUI Charts):
   - Line chart: Frames captured per hour (last 7 days)
   - Bar chart: App usage by day
   - Heatmap: Activity by hour of day

6. **Top Apps** (Ranked list):
   - App icon
   - Name
   - Total time in focus
   - Percentage of total
   - Click to filter timeline

7. **Voice Dictation**:
   - Shows configured hold shortcut
   - Lists recent dictation sessions and inserted transcripts
   - Shows target app context and insertion status/errors

**Migration UI**:

```
┌─────────────────────────────────────────────────────┐
│  Import from Third-Party Apps                       │
│                                                     │
│  Available Sources:                                 │
│  ☑ Rewind AI   (43 GB found)   [Import]           │
│  ☐ ScreenMemory (Not installed)                    │
│  ☐ TimeScroll   (Not installed)                    │
│                                                     │
│  Importing from Rewind...                           │
│  ┌─────────────────────────────────────────────┐  │
│  │ ████████████░░░░░░░░░░░░░░░░░░░ 45%         │  │
│  └─────────────────────────────────────────────┘  │
│  2,847 videos processed • 1.2M frames imported     │
│  Estimated time remaining: 3 hours 12 minutes      │
│                                                     │
│  [Pause Import]  [Cancel]                          │
└─────────────────────────────────────────────────────┘
```

**Migration Features**:
- Auto-detect installed apps
- Show data size before import
- Real-time progress bar
- Pausable/resumable
- Shows frames imported, deduplicated
- Error handling (show failed videos)
- "Import Complete" notification

**Support Link**:
- Small footer: "Made with ♥ by @haseab"
- Links to: `https://x.com/haseab_`
- Opens in default browser

### 5. Settings View

**Activation**: `Cmd+,` or click gear icon

**Layout**: Sidebar with categories

```
┌──────────────┬──────────────────────────────────────┐
│ General      │ General Settings                      │
│ Capture      │                                       │
│ Storage      │ Launch at Login:  [✓]                │
│ Privacy      │ Show Menu Bar Icon: [✓]               │
│ Search       │ Theme: [Auto ▼] Light / Dark / Auto  │
│ Advanced     │                                       │
│              │ Keyboard Shortcuts:                   │
│              │ Timeline:  [⌘⇧T]  [Edit]             │
│              │ Search:    [⌘K]   [Edit]             │
│              │                                       │
└──────────────┴──────────────────────────────────────┘
```

#### 5.1 General Settings

- **Launch at login**: Checkbox
- **Show menu bar icon**: Checkbox (status item in macOS menu bar)
- **Theme**: Auto / Light / Dark
- **Keyboard shortcuts**: Customize all shortcuts
- **Voice dictation shortcut**: Hold shortcut used to capture and insert only the speech during key-down/key-up
- **Notification preferences**: When to show notifications

#### 5.2 Capture Settings

- **Capture rate**: 0.5 FPS (default) / 1 FPS / 2 FPS
- **Resolution**: Original / 1080p / 720p / Custom
- **Active display only**: Checkbox (vs all displays)
- **Exclude cursor**: Checkbox
- **Pause when**:
  - Screen locked
  - On battery (< X%)
  - Idle for X minutes

#### 5.3 Storage Settings

- **Storage location**: Folder picker
- **Retention policy**:
  - Keep forever (default)
  - Keep last N days
  - Keep until disk < X GB free
- **Max storage**: Slider (10 GB - 1 TB)
- **Compression quality**: Low / Medium / High / Lossless
- **Auto-cleanup**:
  - Delete frames with no text
  - Delete duplicate frames
  - Delete frames older than X

#### 5.4 Privacy Settings

- **Excluded apps**: Multiselect list
  - Pre-populate: 1Password, Bitwarden, banking apps
  - Add/remove apps
  - Import from file
- **Excluded windows**:
  - Private browsing (default: ON)
  - Incognito mode (default: ON)
  - Custom window titles (regex)
- **Pause recording**: Global hotkey to temporarily stop
- **Delete recent**:
  - Delete last 5 min / 1 hour / 1 day
  - Secure deletion (overwrite)
- **Permissions status**:
  - Screen Recording: [Granted ✓]
  - Accessibility: [Granted ✓]
  - Buttons to open System Settings if denied

#### 5.5 Search Settings

- **Search suggestions**: Show as you type
- **Result limit**: Default 100, max 1000
- **Snippet length**: How many characters around match
- **Include audio**: Search audio transcriptions (when implemented)
- **Ranking**: Relevance vs Recency slider

#### 5.6 Advanced Settings

- **Database optimization**:
  - Vacuum database
  - Rebuild FTS index
  - Repair corrupted segments
- **Encoding**:
  - Hardware acceleration (VideoToolbox)
  - Encoder preset: Fast / Balanced / Quality
  - Async encoding queue size
- **Logging**:
  - Log level: Error / Warning / Info / Debug
  - Log file location
  - [Open Logs Folder]
- **Developer**:
  - Show frame IDs in UI
  - Export database schema
  - Export sample data (anonymized)
- **Danger zone**:
  - Reset all settings
  - Delete all data
  - Uninstall Retrace

### 6. Keyboard Shortcuts Reference

| Shortcut | Action |
|----------|--------|
| `Cmd+Shift+T` | Open Timeline |
| `Cmd+Shift+D` | Open Dashboard |
| `Cmd+Shift+R` | Toggle Recording |
| `Cmd+Shift+M` | Open System Monitor |
| `Ctrl+Space` | Hold Voice Dictation |
| `Cmd+K` | Open global recorded-text search in the timeline |
| `Cmd+F` | Toggle Search this frame |
| `Cmd+,` | Open Settings |
| `/` | Focus search bar |
| `←/→` | Previous/Next frame |
| `Shift+←/→` | Jump 1 minute |
| `Cmd+←/→` | Jump 1 hour |
| `Space` | Play/Pause timeline |
| `Tab` | Next search match |
| `Shift+Tab` | Previous search match |
| `Cmd++/-` | Zoom in/out |
| `Esc` | Close current view |
| `Cmd+Q` | Quit Retrace |

## Design System

### Colors

```swift
extension Color {
    static let retraceAccent = Color.blue
    static let retraceDanger = Color.red
    static let retraceSuccess = Color.green
    static let retraceWarning = Color.orange

    // Session colors (hashed from bundle ID)
    static func sessionColor(for bundleID: String) -> Color {
        let hash = bundleID.hashValue
        let hue = Double(abs(hash) % 360) / 360.0
        return Color(hue: hue, saturation: 0.6, brightness: 0.8)
    }
}
```

### Typography

```swift
extension Font {
    static let retraceTitle = Font.system(size: 28, weight: .bold)
    static let retraceHeadline = Font.system(size: 17, weight: .semibold)
    static let retraceBody = Font.system(size: 15, weight: .regular)
    static let retraceCaption = Font.system(size: 13, weight: .regular)
    static let retraceMono = Font.system(size: 13, weight: .regular, design: .monospaced)
}
```

### Spacing

```swift
extension CGFloat {
    static let spacingXS: CGFloat = 4
    static let spacingS: CGFloat = 8
    static let spacingM: CGFloat = 16
    static let spacingL: CGFloat = 24
    static let spacingXL: CGFloat = 32
}
```

## Performance Requirements

- **Timeline rendering**: 60 FPS scrolling
- **Search results**: <300ms to display (for 100K documents)
- **Frame viewer load**: <100ms
- **Thumbnail generation**: Background queue, low priority
- **Memory usage**: <500 MB for UI (excluding frame cache)
- **Launch time**: <2 seconds cold start

## Dependencies

You depend on:
- `DatabaseProtocol` - Query frames, documents, sessions
- `SearchProtocol` - Full-text search
- `StorageProtocol` - Load frame images
- `MigrationProtocol` - Import progress updates

## Testing Requirements

- SwiftUI Preview for all views
- UI tests for keyboard shortcuts
- UI tests for search flow
- UI tests for timeline navigation
- Accessibility tests (VoiceOver support)

## Resource Packaging

`AppResourceBundle.bundle` caches UI resource resolution. Packaged SwiftPM apps keep `Retrace_Retrace.bundle` under `Contents/Resources`; the generated `Bundle.module` accessor is only a lazy fallback for direct SwiftPM runs. Xcode builds continue to use `Bundle.main`. Do not place resource bundles beside `Contents` in the app root or modify SwiftPM's generated accessor.

## Selected Screenshot Refresh

The screenshot dashboard's latest-page poll does not cover every retained historical selection. `DashboardSelectedFrameRefresher` in `DashboardVoiceLayout.swift` independently reads the selected native frame by ID, coalesces concurrent lookups, and fetches completed OCR nodes only when its text cache is stale. Apply results only to the matching selected ID/source still retained in the list, preserving order and selection. Cancel/invalidate on tab change or window hide, and restart polling when the dashboard reopens. Older OCR requests must not overwrite a newer processing status, and read failures must not be cached as completed empty text. This refresh never promotes queue priority or writes recorded data. Its actual read is measured by `dashboard.selected_frame_refresh` latency.

## Accessibility

- All interactive elements have labels
- Support VoiceOver navigation
- Support Dynamic Type (text scaling)
- Keyboard-only navigation possible
- High contrast mode support

## Files You Own

- `UI/` - All files in this directory
- Do NOT modify files in other modules

## Getting Started

1. Create SwiftUI views starting with `TimelineView`
2. Implement `DeeplinkHandler` for URL routing
3. Build `SpotlightSearchOverlay` with FTS integration
4. Add `BoundingBoxOverlay` component
5. Create `SettingsView` with all preferences
6. Build `DashboardView` with analytics
7. Add keyboard shortcut handling
8. Write UI tests

Focus on getting the timeline + search working first before polishing dashboard/settings.

### Phase 2 structured evidence presentation

`ExactEvidenceView` is shared by the historical timeline and the main Screenshots inspector. The screenshot preview and text inspector use the same selected immutable reference. A current OCR revision is offered explicitly; background refresh never replaces the selected text. `EvidenceTextViewModel` retains one bounded page and opaque previous-page cursors. Back/forward requests revalidate current source, deletion and privacy, coalesce duplicate requests, and fence late results by selection generation. The service records expansion requests/failures; presentation records accepted page outcomes through `daily_metrics` without captured content.

Project assignment, visit grouping, correction forms and the separate Activity & Evidence window are removed. Old backend Codable/storage contracts remain compatible. Full structured-observation projection belongs on a background service/model path, never in SwiftUI `body`; render only bounded fragments and the selected verified highlight ordinals.

Screenshot lists must retain source + frame + capture time + acquired source-generation proof with each row. Key selection, row identity, caches and async admission consistently. A selected row that disappears is unavailable, not permission to select the first remaining row. Bracket source reads and validate the original token at selection/presentation; source reconfiguration invalidates all older work. Reuse exact-thumbnail admission rather than an unvalidated image cache. A disconnected imported OCR request must never fall back to native data with the same numeric ID.

Ordinary Timeline pixels use the same exact reader as search evidence: retained originals before video finalization, then identity-checked archived frames. OCR/processing status and video file size do not authorize or suppress an otherwise valid original. Keep one owned foreground read plus one latest pending selection, join cancellation before another decoder starts, and reconcile image selection after paging, trimming and retained-window reopen. Exact search handoffs retain the immutable `ScreenEvidenceRef` immediately; a failed or cancelled neighbourhood query cannot remove that reference or reacquire it by bare ID. The historical canvas renders the verified `currentImage`; dormant legacy disk-cache/video paths must not substitute pixels.


### Capture-masked recorded screens

A non-nil `FrameMetadata.redactionReason` describes pixels masked before storage. The local history viewer must display the retained masked image and its remaining OCR when independently permitted; it is not a whole-frame access denial. `ExactEvidenceView` explains the saved masking reason and the dashboard labels these rows “Recorded screen”. App owns local admission separately from automatic derivation. Exact source/frame/revision, deletion and cancellation checks still apply.

### Live context candidate

`TimelineMarkersViewModel` retains a bounded page and older/newer cursors; its text filter explicitly searches the displayed page. `TimelineMarkersPanel` routes title/note edits through the same revision-checked `TimelineMarkerService` command as MCP. `MarkerContextViewModel` clears both derived range payloads and the marker header on affected invalidation or failed refresh; the selected identity is retained separately while asynchronous refresh runs. Unsaved editor text stays in view state and never becomes source evidence. `MarkerContextViewModelTests` includes deletion while a detail view is open. Installed acceptance is tracked in the root Live execution ledger.

Routine validation runs through `scripts/validate_noninteractive.py`; it clears native opt-ins and disables live logging. Native settings and AppKit observation loops explicitly reject the noninteractive profile. Visible/input tests require a separately scheduled session.

`LiveConversationModel` receives separate microphone and permitted Mac-audio previews directly from the App owner. The conversation remains visible during bounded saved-history reads. Source capture, successful saves, pending text and worker status use a separate visible-only health read. Only the native word field drawing to a visible window reports presentation time. Offscreen rendering, hidden views and snapshot receipt cannot satisfy the latency gate. Saved history retains lazy, newest-first paging and Return to live. Audio settings uses the App-owned policy and revision check when Stuart changes a source. Local meeting consent is a separate control from recording Mac audio.

### Saved Timeline head repair (13 November)

Ordinary Timeline opens and Go to Now read the latest durable saved rows through
`SimpleTimelineViewModel`'s coalesced current-head owner. Opening does not capture
another screen or run live OCR. Close, scrubbing, exact selection and filtered/date
handoffs invalidate pending reads; wake and visible polling follow only the Now
position. Empty or failed reads remain explicit and cannot label old cached pixels
as live. `TimelineOriginalFrameTests` adds real private SQLite/WAL coverage for
overnight cache refresh, held-read navigation, joined close/reopen and empty heads.
These checks need no visible window or physical capture. Source validation and
installed latency/overnight acceptance remain separate.
