# CAPTURE Agent Instructions

You are responsible for the **Capture** module of Retrace. Your job is to implement screen capture using **CGWindowListCapture**, frame deduplication, app metadata extraction, and local microphone/system audio capture.

`ScreenCapture/CaptionWindowCapture.swift` protects the optional floating captions panel by window ID. The recorder, Timeline live OCR and feedback screenshot read the same registration before and after capture. When a panel or a window privacy rule is active, the recorder admits a bounded WindowServer inventory and sends only the cleared window IDs and owner PIDs to the native compositor. Missing inventory refuses that sample. A later inventory can shrink the permitted set. Masking operates on those filtered pixels. The Mac-audio-only stream also omits the Retrace process from its application allow-list. `Tests/CaptionWindowCaptureTests.swift` exercises opening, closing, missing inventories, background windows appearing after policy checks, ID reuse and failed capture. Physical compositor, display and Spaces checks require a scheduled interactive session.

**Status**: ✅ Screen capture fully implemented using CGWindowListCapture API (legacy, no privacy indicator). Audio capture is implemented for microphone and system audio, with user consent handling and meeting detection.

## Your Directory

```
Capture/
├── CaptureManager.swift           # Main CaptureProtocol implementation
├── ActivityMonitor.swift          # Independent bounded activity observation and durable coverage events
├── ScreenCapture/
│   ├── CGWindowListCapture.swift  # Legacy CGWindowList API wrapper
│   ├── CapturePollingTimer.swift # Main-run-loop common-mode timer shared by initial and rescheduled capture
│   ├── ScreenPixelConverter.swift # Display colours to stored BGRA; converts only the rows that changed, byte-identical to a whole draw. Shrinks an oversized picture, and only when it changed
│   ├── StoredPictureSize.swift   # The size a screen's picture is kept at: never more dots than its panel or the configured maximum
│   ├── DisplayMonitor.swift       # Track available displays
│   ├── DisplaySwitchMonitor.swift # Detect display changes
│   ├── PrivateWindowMonitor.swift # Detect private browsing
│   └── PermissionChecker.swift    # Screen recording permission
├── Deduplication/
│   ├── FrameDeduplicator.swift    # DeduplicationProtocol implementation
│   └── PerceptualHash.swift       # dHash helper (not used by FrameDeduplicator)
├── Metadata/
│   ├── AppInfoProvider.swift      # Get active app info via NSWorkspace
│   ├── CaptureAttribution.swift   # Capture-time sequencing and system context adapter boundary
│   ├── CapturedWindowGeometry.swift # Shared visible-window selection and deterministic largest display overlap
│   ├── CaptureSamplingDiagnostics.swift # Fixed rejection counters and bounded asynchronous diagnostic delivery
│   └── BrowserURLExtractor.swift  # Extract URL from browsers (AX API)
├── Audio/
│   ├── AudioCaptureManager.swift  # Dual-source audio capture coordinator
│   ├── AudioCaptureSampleClock.swift # Native PTS and sleep-aware clock mapping for both tracks, converted sample offsets and bounded queue loss
│   ├── AudioFormatConverter.swift # Stateful AVAudioConverter resampling and PCM layout conversion
│   ├── ConsentDialogHelper.swift  # Audio recording consent dialog helpers
│   ├── MeetingDetector.swift      # Meeting-app detection
│   ├── MicrophoneAudioCapture.swift # Microphone capture
│   ├── MicrophoneCaptureHardware.swift # Exact default-input UID, queued native session and owned device observation
│   ├── SystemAudioPrivacyGate.swift # Revocable native app/child-process filters and local meeting consent
│   └── SystemAudioCapture.swift   # Permitted ScreenCaptureKit audio with joined inventory observation
└── Tests/
    ├── AccessibilityInspectorTest.swift
    ├── AudioCaptureSampleClockTests.swift # Actual native PCM, callback delay, discontinuity and source sample identities
    ├── AudioFormatConverterTests.swift
    ├── SystemAudioPrivacyTests.swift # Positive native app selection, nested helper/consent revocation and private browser audio
    ├── AudioStreamBufferingPolicyTests.swift
    ├── MicrophoneInputRoutingTests.swift # Default input switching, joined stop/restart and real native PCM continuity
    ├── ActivityContextPrivacyTests.swift
    ├── ActivityApplicationIdentityTests.swift # Directly launched nonactivating native apps, process lifetimes and unknown-notification attribution
    ├── ActivityObservationBufferTests.swift # Bounded delivery, privacy and notification-revision admission
    ├── ActivityMonitorAttributionTests.swift # Real SQLite/native-window AX route, stable visits, navigation and stale enrichment
    ├── ActivityMonitorLatencyTests.swift # Real SQLite acknowledgement timing and failed-append metric suppression
    ├── InstalledActivityAdapterTests.swift # Opt-in native adapter/observer acceptance using actual visible applications; bounded temporary SQLite only
    ├── BrowserURLAppleScriptCoordinatorTests.swift
    ├── CaptureStreamLifecycleTests.swift # Real AsyncStream generation, cancellation and drain regressions
    ├── CaptureConfigurationAdmissionTests.swift # Real SQLite policy claims/receipts across serialized native-source configuration boundaries
    ├── CaptureMetadataRetentionTests.swift # CoreGraphics/stream regression for delayed metadata attribution
    ├── CaptureContextSequencingTests.swift # Pixel capture bracketed by identity, notification revision and lifecycle admission
    ├── CaptureSamplingSourceTests.swift # Screenshot admission independent of held optional AX document reads; exact-visit enrichment reuse
    ├── CapturePollingTimerTests.swift # Native default/tracking mode cadence and invalidation without device access
    ├── ScreenPixelConverterTests.swift # Byte equality with a whole draw across profiles, padding, odd sizes and changed rows; shrinking once per changed picture
    ├── StoredPictureSizeTests.swift # Size rule for real panels, no known panel and odd sizes; a masked window stays black after shrinking
    ├── CaptureDisplaySelectionTests.swift # Native CG geometry decoding, invalid windows and consistent display routing
    ├── DisplaySwitchMonitorTests.swift # Real Foundation activation events, held registration and stop/restart ownership
    ├── ObservedWindowGenerationTests.swift # Real WindowServer identity and process/session generation invalidation
    ├── DeduplicationTests.swift
    ├── SemanticPixelDeduplicationTests.swift # Reviewed JPEG/native text edits, SIMD/noise/stride regressions and opt-in resolution benchmarks
    ├── TestLogger.swift
    ├── WindowChangeCapturePolicyTests.swift
    ├── SystemWindowPolicyTests.swift # WindowServer chrome (non-zero layer, by executable path) stays out of pixels without counting as a privacy redaction
    └── _future/
        └── PrivateWindowDetectorTests.swift
```

## System Requirements

- **macOS 13.0+** required
- **Apple Silicon only** (M1/M2/M3) - Intel not supported
- **Permissions**: Screen Recording + Accessibility

## Protocols You Must Implement

### 1. `CaptureProtocol` (from `Shared/Protocols/CaptureProtocol.swift`)
- Permission checking
- Start/stop capture
- Frame streaming via `AsyncStream<CapturedFrame>`
- Display info

## Key Implementation Details

### Capture attribution and activity observation

- Capture routing, attribution and AX document revalidation use one checked WindowServer window selector; transparent/degenerate windows cannot choose a different display. Largest visible overlap selects a display with deterministic ties, independently of AX permission. Startup monitoring uses the source actually opened, registers bounded activation hints before reconciliation, and fences callbacks by session. Native AX registrations own their callback context through MainActor source removal; Stop can veto installation that has not yet run. The observation task is not joined from CaptureManager's lifecycle queue because an already-admitted callback may be queued behind it.
- `CaptureSamplingDiagnostics` records only fixed admission outcomes and bounded counters every 30 seconds. One asynchronous log write and one coalesced pending summary bound delivery even if the file sink stalls. Sampling acceptance precedes outer recording-generation/deduplication/storage admission; these counts are not retained frames, capture coverage or time spent working. Existing exact-context, inventory, notification-revision and elapsed-time checks remain required.
- Native application snapshots share a MainActor registry of at most 256 observed process lifetimes, matched by `NSRunningApplication.isEqual` and the captured positive PID. LaunchServices launch dates are optional. Terminated handles and changed PIDs are refused; eviction replaces only the least recently used token. Keep this registry independent of ordinary window/focus/lifecycle resets. Diagnostics use fixed current/workspace/AX route and availability codes, with bounded counts for transitions suppressed during the 30-second emission interval. The production diagnostic writer runs on a dedicated utility serial queue; file locks and rotation must stay off MainActor and the cooperative executor.
- An unavailable focus notification remains a content-free `notified-app-unavailable` gap at its observation time. Explicit reconciliation can sample the current application and records a fresh sample; it must not relabel an unidentified historical notification as a later application.
- `CGWindowListCapture` brackets the actual pixel read with permitted process, observed window generation, title, and display samples. A bounded, opaque signature of the visible window inventory also guards background-window privacy changes. Unknown or changing context drops that capture; the next scheduled capture can retry. Redacted pixels retain the reason and display only. Optional AX document reads remain outside screenshot admission. A screenshot carries a document/URL only from `CapturedDocumentEnrichment`: the enrichment `ActivityMonitor` already accepted for the exact same window visit (process and window generation, title, display, adapter), read under a lock with no AX call. Otherwise it keeps the permitted base window context with absent document/pane/URL fields, and the exact document comparison conservatively refuses a screenshot link. The monitor clears that enrichment on a new base window, app focus, reset or pause. Later enrichment must never be borrowed to fill historical screenshot metadata. Chrome's AX window title adds " - Google Chrome[ – Profile]" to the WindowServer title; `AppInfoProvider.accessibilityTitle` accepts only that app-name suffix, for browsers.
- `CaptureSamplingSourceTests` runs the actual capture sampler and pixel sequencer against authored external metadata and native-rendered fixture pixels. A held optional document lookup cannot delay screenshot admission or erase app/window/title attribution. The inventory-only overload replaces the external WindowServer read for these tests; production hashing and all admission guards remain unchanged. Inventory/application changes still reject before pixels. Tests never enumerate user windows or request screen permissions.
- Initial capture and window-change rescheduling share `CapturePollingTimer`, registered in the main run loop's common modes so menu/mouse tracking cannot suspend periodic sampling. The original timer invalidation, capture interval, in-flight guard and capture/privacy admission remain in their existing owners. `CapturePollingTimerTests` exercises actual native default/event-tracking modes and invalidation; it opens no device, reads no desktop and sends no input events.
- macOS can draw a screen larger than its panel and shrink the result, and a capture has the drawn size. `StoredPictureSize` limits the stored picture to the larger of `CaptureConfig.maxResolution` and the panel's own size. Masking always runs first, at full size; `CGWindowListCapture.storedPicture` is the only way from a picture to stored pixels and keeps that order. `CapturedFrame` width, height and row length describe the stored picture, so nothing later may assume they match the screen.
- `CaptureManager` preserves the metadata attached to those pixels. Delayed forwarding must never replace historical metadata with the current frontmost app or window.
- `CaptureManager` serializes historical-evidence admission initialization, explicit/current-configuration startup, runtime settings, owner shutdown and display-source changes on the same lifecycle queue. Admitted configuration changes durably prepare an inactive epoch before assignment or native permission/source awaits and activate only the exact successfully applied transition. Failure or cancellation joins exact-token revocation; failed startup also joins source/stream cleanup. A cancelled queued caller owns no transition and cannot revoke another configuration. Recording pause preserves historical authority; application-owner shutdown ends it independently of whether capture is running. App installs a fresh owning session after opening SQLite. Standalone managers without the injected admission bridge grant no derived authority.
- `CaptureConfigurationAdmissionTests` exercises that handoff with a real in-memory SQLite database and authored CoreGraphics/AsyncStream input. The Capture-internal source and lifecycle environment replace only native permission/display/device boundaries, so these tests never start screen timers or inspect user applications. Policy decisions use the production database; held acknowledgements follow actual commits. Cases cover startup/runtime failure, permission denial, cancellation before admission and after activation commit, A→B→A, fresh writer incarnations, current-configuration queue ordering, hardware-free initialization and ordinary pause.
- At default/high deduplication sensitivity, a frame that the coarse pixel grid would discard also receives a bounded local high-contrast check. Native 16-byte SIMD operations create a changed-pixel bit mask for each 32px tile row; six adjacent pairs over three rows retain the frame. The exact RGB contrast cutoff remains 48, with alpha ignored. Both paths honor `bytesPerRow`, including unaligned rows and omitted final padding; low-contrast differences and isolated pixel noise remain suppressible. Lower sensitivity keeps the existing threshold behavior. This is pixel-change detection, not a guarantee that every semantic edit can be recognized.
- `ActivityMonitor` observes activity independently from screenshot admission. Notifications first preserve safe app-level identity; a later window or AX sample has its own sampling time and provenance. The bounded stream records loss, administrative changes, permission/observer failure, and recovery as explicit coverage events.
- Title/move AX callbacks retain the observed window generation and its observer subscription. Focus, destruction, and lifecycle boundaries invalidate that generation; periodic reconciliation still restores observer coverage. Every relevant callback also advances a separate ephemeral notification revision across metadata/pixel sampling, including A → B → A transitions that return to identical context after the observation queue drains.
- Window samples and AX document enrichment retain their notification revision through enqueue and consumption. Stale reads cannot become current just because the app, title, generation, and related event still match. One document read may run at a time; later signals retain one pending resample so unchanged titles cannot suppress real document navigation. That retry samples the current application through reconciliation and retains `document-enrichment-retry` provenance; it never replays an older application snapshot as a new activation.
- `activity.notification_to_durable` measures monotonic elapsed time from observation through successful store acknowledgement. The stored `persistedAt` timestamp precedes transaction writes/commit and is not a durable-latency endpoint. `ActivityMonitorLatencyTests` holds a real SQLite writer's acknowledgement and checks failed-append suppression; installed latency percentiles remain a separate acceptance measurement.
- Exact frame links require the currently durable activity event and matching process, observed window generation, document, pane, display, and capture time. Pending observations, dropped events, pause, exclusion changes, and stale enrichment invalidate that link; nearest-time matching is prohibited.
- Native enrichment reads a stable, uniquely matched focused AX window's `AXDocument`. URLs and labels pass through `CapturedURLPolicy`; document navigation identifiers are opaque hashes. Generic support does not establish app-specific acceptance: Word, Excel, ChatGPT, Codex, Claude Chat/Cowork/Code, Cursor editor/Agents, Finder, browser, and meeting workflows still require installed-app fixtures and manual acceptance.
- `ActivityMonitorAttributionTests` uses real SQLite with controlled external observation/AX boundaries. Pixel sequencing and deduplication fixtures use CoreGraphics, CoreText, and ImageIO. These tests do not establish live notification latency, matched Timely behavior, or production capture overhead; those measurements remain separate acceptance checks.
- `ActivityApplicationIdentityTests` compiles authored temporary AppKit helpers and launches their executables directly with activation prohibited. Native handles establish missing-launch-date and missing-bundle cases, separate concurrent/restarted lifetimes, delayed repeated sampling, termination and bounded eviction. In-memory SQLite verifies unavailable-notification and fresh-reconciliation provenance. A held real-file writer verifies that native snapshots and MainActor remain responsive through the production diagnostic delivery helper. Helper termination observation is registered before launch; repeated cleanup joins one actual exit receipt and requires exit status zero.
- Its `ActivityAXNotificationRegressionTests` call the actual AX notification handler with genuine offscreen, nonactivating native window identities and temporary same-title RTF documents. They cover repeated title/move noise, same-title document and two-window navigation, queue-drained pixel round trips, stale enrichment before enqueue and during consumption, and held-read retries across later app changes or missing activation callbacks. A narrow internal async join snapshots only the current enrichment task so retry races are deterministic without timing sleeps. The generated windows never activate or control user applications.

### 1. CGWindowListCapture Setup (Current Implementation)

**Why CGWindowListCapture instead of ScreenCaptureKit?**
- No purple privacy indicator
- Works via polling instead of streaming
- Legacy API but still functional on macOS 13+
- Filters excluded apps on EVERY capture

```swift
import Foundation
import CoreGraphics
import AppKit

public actor CGWindowListCapture {
    private var timer: Timer?
    private var isActive = false
    private var currentConfig: CaptureConfig?

    var onFrameCaptured: (@Sendable (CapturedFrame) -> Void)?

    func startCapture(
        config: CaptureConfig,
        frameContinuation: AsyncStream<CapturedFrame>.Continuation,
        displayID: CGDirectDisplayID? = nil
    ) async throws {
        guard !isActive else { return }

        self.currentConfig = config
        self.isActive = true

        self.onFrameCaptured = { frame in
            frameContinuation.yield(frame)
        }

        let targetDisplayID = displayID ?? CGMainDisplayID()

        // Start timer-based capture
        let timer = Timer.scheduledTimer(
            withTimeInterval: config.captureIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                try? await self?.captureFrame(displayID: targetDisplayID)
            }
        }

        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func captureFrame(displayID: CGDirectDisplayID) async throws {
        // Get excluded windows
        let excludedWindows = getExcludedWindowIDs(config: currentConfig!)

        // Option 1: Try array-based capture (filters specific windows)
        var cgImage: CGImage?
        if !excludedWindows.isEmpty {
            cgImage = CGWindowListCreateImage(
                .null,
                .optionOnScreenOnly,
                kCGNullWindowID,
                .bestResolution
            )
        }

        // Option 2: Fallback to full capture with manual masking
        if cgImage == nil {
            cgImage = CGWindowListCreateImage(
                .null,
                .optionOnScreenOnly,
                kCGNullWindowID,
                .bestResolution
            )
        }

        guard let image = cgImage else {
            throw CaptureError.captureSessionFailed(underlying: "Failed to capture")
        }

        // Convert to frame data
        let frame = try convertToFrame(image: image, displayID: displayID)
        onFrameCaptured?(frame)
    }

    private func getExcludedWindowIDs(config: CaptureConfig) -> [CGWindowID] {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] else {
            return []
        }

        var excluded: [CGWindowID] = []

        for window in windowList {
            // Check if window belongs to excluded app
            if let ownerName = window[kCGWindowOwnerName] as? String,
               config.excludedAppBundleIDs.contains(where: { ownerName.contains($0) }) {
                if let windowID = window[kCGWindowNumber] as? CGWindowID {
                    excluded.append(windowID)
                }
            }

            // Check for private browsing windows
            if let windowName = window[kCGWindowName] as? String {
                if windowName.contains("Private") || windowName.contains("Incognito") {
                    if let windowID = window[kCGWindowNumber] as? CGWindowID {
                        excluded.append(windowID)
                    }
                }
            }
        }

        return excluded
    }

    func stopCapture() async throws {
        timer?.invalidate()
        timer = nil
        isActive = false
    }
}
```

### 2. Permission Checking

```swift
public struct PermissionChecker {
    public static func hasScreenRecordingPermission() -> Bool {
        // Check by attempting to get window list
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
        return windowList != nil
    }

    public static func requestPermission() {
        // Trigger permission dialog by attempting capture
        _ = CGWindowListCreateImage(
            CGRect.null,
            .optionOnScreenOnly,
            kCGNullWindowID,
            .bestResolution
        )
    }
}
```

### 3. Frame Deduplication

`FrameDeduplicator` implements `DeduplicationProtocol` with sampled RGB pixel comparison, not the separate `PerceptualHash` dHash helper. Its hash method is a sampled RGB checksum; it does not guarantee unique hashes for different images.

- Compare a uniform grid of pixels. A pixel matches only when each RGB channel differs by less than 13; similarity is the matching fraction.
- Always retain the first frame and frames with changed dimensions.
- Retain a same-size frame when `similarity <= threshold`. Higher thresholds preserve smaller changes; threshold 1 records every frame, matching the settings slider.
- `DeduplicationTests` renders deterministic BGRA fixtures through CoreGraphics and checks color tolerance, exact threshold boundaries, small edited regions, dimensions and full-HD performance.
- `SemanticPixelDeduplicationTests` uses reviewed JPEGs and independently rendered one-digit invoices at 1×/2×, with exact RGB contrast, tile/vector boundaries, short/unaligned rows, malformed buffers and concurrent comparisons. Its opt-in `RETRACE_DEDUP_PERFORMANCE=1` benchmark requires an optimized build and measures CPU/wall time at 1280×800, 2560×1600 and 3840×2160, including isolated high-contrast stress. Three cache-disturbed samples are a limited cold receipt, separate from the 20 warmed samples; failures of the 5 ms CPU target remain visible. See the root validation ledger for measured outcomes.
- Local-scan counters occupy three bytes per horizontal tile (360 bytes at 4K), plus bounded vector temporaries and the input frames. No image-sized mask or copied pixel buffer is allocated by the detector.
- Deduplication percentages depend on the workload; they are not guaranteed storage savings.

### 4. App Info Provider

Extract metadata about the frontmost application:

```swift
import AppKit
import ApplicationServices

public struct AppInfoProvider {
    public func getFrontmostAppInfo() -> AppInfo? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        let bundleID = frontApp.bundleIdentifier ?? ""
        let name = frontApp.localizedName ?? ""

        // Get window title via Accessibility API (requires permission)
        let windowTitle = getWindowTitle(for: frontApp.processIdentifier)

        // Get browser URL if applicable
        var browserURL: String?
        if ["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "com.brave.Browser"].contains(bundleID) {
            browserURL = BrowserURLExtractor().getURL(bundleID: bundleID, pid: frontApp.processIdentifier)
        }

        return AppInfo(
            bundleID: bundleID,
            name: name,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
    }

    private func getWindowTitle(for pid: pid_t) -> String? {
        let appRef = AXUIElementCreateApplication(pid)
        var windowValue: CFTypeRef?

        guard AXUIElementCopyAttributeValue(appRef, kAXFocusedWindowAttribute as CFString, &windowValue) == .success,
              let window = windowValue else {
            return nil
        }

        var titleValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &titleValue) == .success,
              let title = titleValue as? String else {
            return nil
        }

        return title
    }
}
```

### 5. Browser URL Extraction

Extract active URL from Safari, Chrome, Firefox, etc. using Accessibility API:

```swift
public struct BrowserURLExtractor {
    public func getURL(bundleID: String, pid: pid_t) -> String? {
        switch bundleID {
        case "com.apple.Safari":
            return getSafariURL(pid: pid)
        case "com.google.Chrome", "com.brave.Browser":
            return getChromeURL(pid: pid)
        case "org.mozilla.firefox":
            return getFirefoxURL(pid: pid)
        default:
            return nil
        }
    }

    private func getSafariURL(pid: pid_t) -> String? {
        // Navigate Accessibility hierarchy to find URL field
        // Safari: Window → Toolbar → URL text field
        // Implementation depends on Safari's AX structure
        return nil
    }

    private func getChromeURL(pid: pid_t) -> String? {
        // Chrome: Window → Address bar
        return nil
    }
}
```

### 6. Excluded Apps Configuration

Default apps to exclude from capture:

```swift
public static let defaultExcludedApps: Set<String> = [
    "com.agilebits.onepassword7",
    "com.bitwarden.desktop",
    "com.lastpass.LastPass",
    "app.getdash.dash",
    "com.apple.SecurityAgent",
    "com.apple.loginwindow"
]
```

### 7. Private Window Detection

Detect and exclude private browsing windows:

```swift
public actor PrivateWindowMonitor {
    public func isPrivateWindow(windowInfo: [CFString: Any]) -> Bool {
        guard let windowName = windowInfo[kCGWindowName] as? String else {
            return false
        }

        // Safari: "Private Browsing"
        // Chrome: "Incognito"
        // Firefox: "Private Browsing"
        return windowName.contains("Private") ||
               windowName.contains("Incognito") ||
               windowName.contains("InPrivate")
    }
}
```

## Audio Conversion Lifecycle

- Microphone and system callbacks each own a separate `AudioFormatConverter` instance and call `convert(sampleBuffer:)` on their existing background sample queues.
- Copy PCM using `CMSampleBufferCopyPCMDataIntoAudioBufferList` with the actual `AVAudioFormat`; preserve planar/interleaved channel layout and real integer/float format.
- Retain `AVAudioConverter` state across callback buffers. Use `.noDataNow` between buffers, native high-quality resampling, and downmix to 16 kHz mono Int16. Do not recreate the converter or end its stream for each packet.
- Publish only actual output frames, calculating duration from emitted PCM bytes. Empty output while the resampler primes is normal.
- A failed conversion clears filter history and the pending timestamp; the next valid packet starts fresh. Failed microphone startup throws and closes its stream. Source teardown also closes preacquired streams when the device never started.
- Source shutdown drains the converter with `finish()` before finishing the source stream. The coordinator acquires source streams before scheduling forwarders and awaits both forwarders before finishing the combined stream. Restart and system-audio muting discard pending samples with `reset()` to prevent crossing privacy boundaries.
- Converter and delegate locks protect background callback/shutdown transitions. Never call this synchronous conversion work from UI rendering or the main thread.
- `AudioFormatConverterTests` exercises real AVFoundation/CoreMedia buffers for anti-alias filtering, irregular chunk continuity, channel layouts, format changes, and finite drain behavior. Wall-clock timestamp semantics remain unchanged; source-clock mapping is a separate integration change.
- Microphone routing follows the exact CoreAudio default-input UID while recording. One owned, coalesced event stream receives default-device and AVFoundation connection changes; a serial route worker rechecks the current default. A route change preserves the public audio stream and native session, joins old sample callbacks, drains their converter, then gives the replacement input a fresh converter and timestamp anchor. Missing or failed selected inputs remain unavailable until a later device event; there is no arbitrary input fallback or global preference mutation.
- Microphone stop revokes the recording generation and sample/event admission before suspension, then joins startup, observation, route changes and native queues before finishing the stream. `MicrophoneInputRoutingTests` exercises this owner with controlled external device/session calls and real CoreMedia/AVAudioConverter samples, including lost/reconnected inputs, failure retry, held native work, stale callbacks and notification bursts. Native observer registration/teardown opens no input device. These checks do not establish installed device switching, sleep/wake or microphone permission acceptance.

## Capture Manager Pipeline

- `CaptureManager` owns each raw/output stream pair and its forwarding task through `CaptureFrameStreamSession`.
- Every worker yields to and finishes its own output continuation. Never read a mutable current-generation continuation after an async metadata lookup or when an older raw stream ends.
- Starting/stopping capture is serialized across actor suspension points. Stop cancels the frame worker, finishes its raw input, and awaits completion before lifecycle teardown returns, including source-stop errors.
- Check worker cancellation after metadata awaits before publishing pixels or changing capture statistics. Natural input completion drains accepted frames; capture cancellation discards unfinished work at the privacy boundary.
- Display switches reuse the existing raw/output session. Their source stop/start operations enter the same lifecycle queue and recheck the captured session after admission; a stopped or replaced session cannot restart capture through a stale display-switch callback.
- `CaptureStreamLifecycleTests` uses real AsyncStreams, CoreGraphics-rendered frames, and suspended metadata work to exercise old-worker completion during replacement, stop/join ordering, natural drain behavior, and serialized display-switch admission after a suspended lifecycle operation.

## Error Handling

Use errors from `Shared/Models/Errors.swift`:

```swift
throw CaptureError.permissionDenied
throw CaptureError.noDisplaysAvailable
throw CaptureError.captureSessionFailed(underlying: error.localizedDescription)
```

## Testing Strategy

1. ✅ Permission checking (has/request)
2. ✅ Frame capture with CGWindowListCreateImage
3. ✅ Deduplication with similar/different images
4. ✅ Hash computation consistency (same frame = same hash)
5. ✅ App info extraction (mock NSWorkspace)
6. ✅ Excluded apps filtering
7. ✅ Private window detection

## Dependencies

- **Output to**:
  - STORAGE module (CapturedFrame for HEVC encoding)
  - PROCESSING module (CapturedFrame for OCR extraction)
- **Uses types**: `CapturedFrame`, `FrameMetadata`, `CaptureConfig`, `CaptureStatistics`

## DO NOT

- ❌ Modify files outside `Capture/` directory
- ❌ Import from other module directories (only `Shared/`)
- ❌ Handle video encoding (that's STORAGE's job)
- ❌ Handle OCR or text extraction (that's PROCESSING's job)
- ❌ Store frames to disk (that's STORAGE's job)
- ❌ Transcribe audio (that's PROCESSING's job)

## Performance Targets

- **Capture latency**: <50ms from trigger to frame available
- **Deduplication**: <5ms per frame comparison
- **Memory**: Don't hold more than 2-3 frames in memory
- **CPU**: <10% during capture (mostly idle between 2-second intervals)
- **Deduplication rate**: ~95% of frames filtered as duplicates

## Current Limitations

- CGWindowListCapture has no streaming API (polling only)
- Limited private window detection (heuristic-based)
- No multi-display support optimizations

## Getting Started

1. Read `CGWindowListCapture.swift` - main capture implementation
2. Read `FrameDeduplicator.swift` for active pixel comparison; `PerceptualHash.swift` is a separate unused dHash helper
3. Read `AppInfoProvider.swift` - metadata extraction
4. Read `CaptureManager.swift` - protocol conformance + pipeline

The implementation is complete. Focus on understanding the existing code rather than rewriting.
