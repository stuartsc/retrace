import Foundation
import CoreGraphics
import AppKit
import Shared

/// Service that uses legacy CGWindowList API for screen capture
/// Unlike ScreenCaptureKit, this approach:
/// - Does NOT show the purple privacy indicator
/// - Uses polling instead of streaming
/// - Works on older macOS versions
/// - Filters excluded apps and private windows on EVERY capture
public actor CGWindowListCapture {

    // MARK: - Properties

    nonisolated(unsafe) private var timer: Timer?
    private var currentDisplayID: CGWindowID?
    private var timerAdmission = NativeMutationFence()
    private var recordingSession = UUID()
    private var isActive = false
    private var currentConfig: CaptureConfig?

    private var isCaptureInFlight = false
    private var configurationGeneration: UInt64 = 0
    private var contextUnavailable = false
    private var refusalTracker = CaptureRefusalTracker()
    private let contextSource = ActivityContextSource.live
    private let samplingDiagnostics = CaptureSamplingDiagnostics()
    private let processPath: @Sendable (pid_t) -> String?

    /// `processPath` is replaceable only so tests can name a window's owner executable.
    init(processPath: @escaping @Sendable (pid_t) -> String? = CGWindowListCapture.liveProcessPath) {
        self.processPath = processPath
    }

    /// Callback when frame is captured
    nonisolated(unsafe) var onFrameCaptured: (@Sendable (CapturedFrame) -> Void)?

    fileprivate struct RedactionWindowContext: Sendable {
        let reason: String
        let appBundleID: String?
        let appName: String?
    }

    private struct RedactionSummary: Sendable {
        let reason: String
        let appBundleID: String?
        let appName: String?
    }

    struct ExclusionComputationResult: Sendable {
        let permitted: [CGWindowID: pid_t]
        let excludedWindowIDs: Set<CGWindowID>
        let redactedWindowIDs: Set<CGWindowID>
        fileprivate let redactionContextByWindowID: [CGWindowID: RedactionWindowContext]
        let redactionWindowOrder: [CGWindowID]
    }

    private struct FilteredCaptureResult {
        let image: CGImage
        let visibleExcludedWindowIDs: Set<CGWindowID>
    }

    // MARK: - Lifecycle

    /// Start capturing frames with the given configuration
    /// - Parameters:
    ///   - config: Capture configuration
    ///   - frameContinuation: Continuation to yield captured frames
    ///   - displayID: The display to capture (defaults to main display if nil)
    func startCapture(
        config: CaptureConfig,
        frameContinuation: AsyncStream<CapturedFrame>.Continuation,
        displayID: CGDirectDisplayID? = nil
    ) async throws {
        guard !isActive else { return }

        self.currentConfig = config
        refusalTracker.reset()
        timerAdmission.invalidate()
        timerAdmission = NativeMutationFence()
        let admission = timerAdmission
        recordingSession = UUID()
        let session = recordingSession
        configurationGeneration &+= 1
        self.isActive = true

        // Set up frame callback
        self.onFrameCaptured = { frame in
            frameContinuation.yield(frame)
        }

        // Use provided display ID or fall back to main display
        let targetDisplayID = displayID ?? CGMainDisplayID()
        currentDisplayID = targetDisplayID

        // Start timer-based polling on main thread
        await MainActor.run {
            self.startPolling(displayID: targetDisplayID, interval: config.captureIntervalSeconds, admission: admission, session: session)
        }
    }

    /// Stop capturing frames
    func stopCapture() async throws {
        guard isActive else { return }

        isActive = false
        refusalTracker.reset()
        recordingSession = UUID()
        timerAdmission.invalidate()
        currentDisplayID = nil
        configurationGeneration &+= 1

        // Stop timer on main thread
        await MainActor.run {
            timer?.invalidate()
            timer = nil
        }

        onFrameCaptured = nil
    }

    /// Update capture configuration
    func updateConfig(_ config: CaptureConfig) async throws {
        let intervalChanged = currentConfig?.captureIntervalSeconds != config.captureIntervalSeconds
        timerAdmission.invalidate()
        timerAdmission = NativeMutationFence()
        let admission = timerAdmission
        configurationGeneration &+= 1
        self.currentConfig = config
        let session = recordingSession
        if intervalChanged, isActive, let displayID = currentDisplayID {
            await MainActor.run {
                try? admission.withAdmission {
                    timer?.invalidate()
                    timer = CapturePollingTimer.schedule(interval: config.captureIntervalSeconds) { [weak self] in
                        Task { await self?.captureFrame(displayID: displayID, session: session) }
                    }
                }
            }
        }
        // No need to update excluded windows here - they're computed on every capture
    }

    /// Check if currently capturing
    var isCapturing: Bool {
        isActive
    }

    /// Get current configuration
    func getConfig() -> CaptureConfig? {
        currentConfig
    }

    // MARK: - Private Helpers

    /// Start polling for frames
    @MainActor
    private func startPolling(displayID: CGWindowID, interval: TimeInterval, admission: NativeMutationFence, session: UUID) {
        try? admission.withAdmission {
            // Invalidate existing timer
            timer?.invalidate()

            // Create new timer
            timer = CapturePollingTimer.schedule(interval: interval) { [weak self] in
                Task {
                    await self?.captureFrame(displayID: displayID, session: session)
                }
            }

            // Fire immediately
            Task {
                await self.captureFrame(displayID: displayID, session: session)
            }
        }
    }

    /// Trigger an immediate capture and reset the timer
    /// Called when window changes and captureOnWindowChange is enabled
    func captureImmediateAndResetTimer() async {
        guard let displayID = currentDisplayID else { return }
        let generation = configurationGeneration
        let session = recordingSession

        // Capture immediately
        await captureFrame(displayID: displayID, session: session)

        guard isActive, generation == configurationGeneration,
              currentDisplayID == displayID, let config = currentConfig else { return }
        let admission = timerAdmission
        // Reset the timer to restart the interval on main actor
        await MainActor.run {
            try? admission.withAdmission {
                timer?.invalidate()
                timer = CapturePollingTimer.schedule(interval: config.captureIntervalSeconds) { [weak self] in
                    Task {
                        await self?.captureFrame(displayID: displayID, session: session)
                    }
                }
            }
        }
    }

    /// Capture a single frame with real-time filtering of excluded apps and private windows
    private func captureFrame(displayID: CGWindowID, session: UUID) async {
        guard isActive, recordingSession == session, currentDisplayID == displayID,
              let config = currentConfig else { return }
        guard !isCaptureInFlight else {
            Log.debug("[CGWindowListCapture] Skipping capture because another capture is still in flight", category: .capture)
            return
        }
        isCaptureInFlight = true
        defer { isCaptureInFlight = false }

        let generation = configurationGeneration
        let started = ContinuousClock.now
        let diagnostics = samplingDiagnostics
        let lastOutcome = CaptureLastOutcomeBox()
        let frame = await CaptureSnapshotSequencer.capture(displayID: displayID,
            readContext: { await self.contextSource.sampleCapture(config: config, displayID: displayID) },
            capturePixels: { await self.captureFilteredPixels(displayID: displayID, config: config) },
            recordOutcome: { diagnostics.record($0); lastOutcome.set($0) })
        guard isActive, generation == configurationGeneration else { return }
        guard let frame else {
            if !contextUnavailable {
                Log.info("[CGWindowListCapture] Waiting for a stable permitted surface before retaining pixels", category: .capture)
                contextUnavailable = true
            }
            await trackRefusal(outcome: lastOutcome.value, displayID: displayID)
            return
        }
        if contextUnavailable {
            Log.info("[CGWindowListCapture] Stable permitted capture context restored", category: .capture)
            contextUnavailable = false
        }
        if let event = refusalTracker.recordAccepted(now: ProcessInfo.processInfo.systemUptime) {
            Log.info(event.message, category: .capture)
        }
        let elapsed = started.duration(to: .now)
        Log.recordLatency("capture.attributed_pixels", valueMs: Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15, category: .capture)
        onFrameCaptured?(frame)
    }

    /// Makes a sustained fail-closed refusal visible; never changes what is captured.
    private func trackRefusal(outcome: CaptureSamplingOutcome?, displayID: CGWindowID) async {
        guard let outcome, outcome != .cancelled else { return }
        let bundleID = await contextSource.frontmost()?.bundleID
        let active = CaptureDisplayActivity.isDisplayAwakeAndUnlocked(displayID: displayID)
        if let event = refusalTracker.recordRefusal(reason: outcome, bundleID: bundleID, displayActive: active,
                                                    now: ProcessInfo.processInfo.systemUptime,
                                                    maxTickGap: max(10, 5 * (currentConfig?.captureIntervalSeconds ?? 2))) {
            Log.warning(event.message, category: .capture)
        }
    }

    /// Current sustained-refusal state for later UI use; nil when capture is accepted or quiet.
    func captureRefusalStatus() -> CaptureRefusalStatus? { refusalTracker.status }

    private func captureFilteredPixels(displayID: CGWindowID, config: CaptureConfig) async -> CapturedFrame? {
        let captions = CaptionWindowCapture.shared
        let protection = captions.snapshot()
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        guard let policy = await computeWindowPolicy(config: config, displayBounds: CGDisplayBounds(displayID),
                                                      windowList: windows), let windows else { return nil }
        let excludedIDs = policy.excludedWindowIDs
        let captureResult: FilteredCaptureResult?
        let restrictWindows = protection.isProtecting || config.excludePrivateWindows ||
            !config.excludedAppBundleIDs.isEmpty || !config.redactWindowTitlePatterns.isEmpty ||
            !config.redactBrowserURLPatterns.isEmpty
        if restrictWindows {
            // A later WindowServer/SCK inventory can narrow this list, never expand it.
            // Even brief background windows opened after classification cannot enter.
            guard !policy.permitted.isEmpty else { return nil }
            guard let background = await captions.imageOfPermittedWindows(protection, displayID: displayID,
                                                                          permitted: policy.permitted) else {
                if protection.isProtecting, !Task.isCancelled { captions.captureFailed(protection) }
                return nil
            }
            if policy.redactedWindowIDs.isEmpty {
                captureResult = FilteredCaptureResult(image: background, visibleExcludedWindowIDs: [])
            } else {
                captureResult = captureWithMasking(displayID: displayID, excludedWindowIDs: excludedIDs,
                                                   windowList: windows, filteredBackground: background)
            }
        } else {
            captureResult = CGDisplayCreateImage(displayID).map { FilteredCaptureResult(image: $0, visibleExcludedWindowIDs: []) }
        }
        guard captions.isCurrent(protection), let captureResult else {
            Log.warning("[CGWindowListCapture] Failed to capture CGImage for displayID=\(displayID), excludedCount=\(excludedIDs.count)", category: .capture)
            return nil
        }
        let cgImage = captureResult.image

        // Convert CGImage to BGRA data format (matching ScreenCaptureKit output)
        guard let frameData = convertCGImageToBGRAData(cgImage) else {
            Log.warning("[CGWindowListCapture] Failed to convert CGImage to BGRA data for displayID=\(displayID)", category: .capture)
            return nil
        }

        // Get display info and captured image dimensions
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4

        Log.verbose("[CGWindowListCapture] Frame captured: \(width)x\(height), excluded \(excludedIDs.count) windows", category: .capture)

        let visibleRedactedWindowIDs = captureResult
            .visibleExcludedWindowIDs
            .intersection(policy.redactedWindowIDs)
        let redactionSummary = summarizeRedaction(
            for: visibleRedactedWindowIDs,
            contextByWindowID: policy.redactionContextByWindowID,
            redactionOrder: policy.redactionWindowOrder
        )

        // Create captured frame
        let frame = CapturedFrame(
            timestamp: Date(),
            imageData: frameData,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            metadata: FrameMetadata(
                redactionReason: redactionSummary?.reason,
                displayID: UInt32(displayID)
            )
        )

        return frame
    }

    /// Classify the inventory that existed before pixels. Missing or oversized
    /// inventories carry no permission, and an unknown window owner is never a match.
    func computeWindowPolicy(config: CaptureConfig, displayBounds: CGRect,
                             windowList: [[String: Any]]?) async -> ExclusionComputationResult? {
        guard let windowList, windowList.count <= 4096 else { return nil }
        var permitted: [CGWindowID: pid_t] = [:]
        var seenWindowIDs = Set<CGWindowID>()
        var excludedIDs = Set<CGWindowID>()
        var redactedWindowIDs = Set<CGWindowID>()
        var redactionContextByWindowID: [CGWindowID: RedactionWindowContext] = [:]
        var redactionWindowOrder: [CGWindowID] = []

        enum BrowserURLLookupResult {
            case found(String)
            case unavailable
        }
        let windowTitlePatterns = normalizedPatterns(config.redactWindowTitlePatterns)
        let browserURLPatterns = normalizedPatterns(config.redactBrowserURLPatterns)

        let hasWindowTitlePatterns = !windowTitlePatterns.isEmpty
        let hasBrowserURLPatterns = !browserURLPatterns.isEmpty

        var bundleIDCache: [pid_t: String] = [:]
        var pidsWithoutBundleID = Set<pid_t>()
        var browserURLCache: [String: BrowserURLLookupResult] = [:]
        let privatePatterns = ["incognito", "private browsing", "inprivate", "(private)"] + config.customPrivateWindowPatterns

        for windowInfo in windowList {
            guard let windowID = windowInfo[kCGWindowNumber as String] as? CGWindowID, windowID > 0,
                  let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t, ownerPID > 0,
                  shouldConsiderWindowForCapture(windowInfo, displayBounds: displayBounds) else { continue }
            guard seenWindowIDs.insert(windowID).inserted else { return nil }

            let ownerName = windowInfo[kCGWindowOwnerName as String] as? String ?? "unknown"
            let windowName = windowInfo[kCGWindowName as String] as? String ?? ""

            var bundleID = bundleIDCache[ownerPID]
            if bundleID == nil, !pidsWithoutBundleID.contains(ownerPID) {
                if let resolved = bundleIDForPID(ownerPID) {
                    bundleIDCache[ownerPID] = resolved
                    bundleID = resolved
                } else {
                    pidsWithoutBundleID.insert(ownerPID)
                }
            }
            // WindowServer draws the menu bar, cursor and shields above every app and has no
            // bundle. Its windows stay out of the pixels, as before, but they are not a privacy
            // redaction: counting them as one stripped app and window context from every frame.
            if bundleID == nil, (windowInfo[kCGWindowLayer as String] as? Int ?? 0) != 0,
               isWindowServer(ownerPID) {
                continue
            }
            let browser = bundleID.map(BrowserURLExtractor.isBrowser) ?? PrivateWindowDetector.protectsBrowserOwner(ownerName)
            let unknownBundle = bundleID == nil && (!config.excludedAppBundleIDs.isEmpty ||
                hasBrowserURLPatterns || (config.excludePrivateWindows && ownerName == "unknown"))
            let unknownTitle = hasWindowTitlePatterns && windowInfo[kCGWindowName as String] == nil
            let privateBrowser = browser && config.excludePrivateWindows && (windowName.isEmpty ||
                firstMatchingPattern(in: windowName, patterns: privatePatterns) != nil)
            if unknownBundle || unknownTitle || privateBrowser {
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                redactionWindowOrder.append(windowID)
                redactionContextByWindowID[windowID] = .init(reason: "Window withheld by privacy settings",
                                                            appBundleID: nil, appName: nil)
                continue
            }
            permitted[windowID] = ownerPID

            // Check 1: Excluded app bundle IDs (check by bundle ID from PID)
            if let bundleID, config.excludedAppBundleIDs.contains(bundleID) {
                Log.debug("[Exclusion] Window suppressed by capture policy", category: .capture)
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                if redactionContextByWindowID[windowID] == nil {
                    redactionWindowOrder.append(windowID)
                    let displayName = appDisplayName(ownerName: ownerName, bundleID: bundleID)
                    redactionContextByWindowID[windowID] = RedactionWindowContext(
                        reason: "Excluded app: \(displayName)",
                        appBundleID: bundleID,
                        appName: displayName
                    )
                }
                continue
            }

            // Check 2: Explicit window title redaction rules (case-insensitive substring)
            if hasWindowTitlePatterns,
               let matchedPattern = firstMatchingPattern(in: windowName, patterns: windowTitlePatterns) {
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                if redactionContextByWindowID[windowID] == nil {
                    redactionWindowOrder.append(windowID)
                    redactionContextByWindowID[windowID] = RedactionWindowContext(
                        reason: "Window title matches '\(matchedPattern)'",
                        appBundleID: bundleID,
                        appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                    )
                }
                Log.info("[Redaction] Redacting window \(windowID) by title rule '\(matchedPattern)'", category: .capture)
                continue
            }

            guard hasBrowserURLPatterns else {
                continue
            }

            // Fast path: if URL rule text appears in the visible window title, redact immediately.
            if let matchedPattern = firstMatchingPattern(in: windowName, patterns: browserURLPatterns) {
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                if redactionContextByWindowID[windowID] == nil {
                    redactionWindowOrder.append(windowID)
                    redactionContextByWindowID[windowID] = RedactionWindowContext(
                        reason: "Browser URL matches '\(matchedPattern)'",
                        appBundleID: bundleID,
                        appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                    )
                }
                Log.info("[Redaction] Redacting window \(windowID) by URL rule text in title '\(matchedPattern)'", category: .capture)
                continue
            }

            // Slow path: query browser URL for this visible browser window.
            guard let bundleID, browser else {
                continue
            }

            let windowCacheKey = normalizedWindowCacheKey(windowName: windowName, ownerName: ownerName)
            let browserURLCacheKey = "\(ownerPID)|\(windowCacheKey.lowercased())"

            let browserURL: String?
            if let cachedResult = browserURLCache[browserURLCacheKey] {
                switch cachedResult {
                case let .found(cachedURL):
                    browserURL = cachedURL
                case .unavailable:
                    browserURL = nil
                }
            } else {
                let fetchedURL = await BrowserURLExtractor.getURL(
                    bundleID: bundleID,
                    pid: ownerPID,
                    windowCacheKey: windowCacheKey
                )
                if let fetchedURL, !fetchedURL.isEmpty {
                    browserURLCache[browserURLCacheKey] = .found(fetchedURL)
                    browserURL = fetchedURL
                } else {
                    browserURLCache[browserURLCacheKey] = .unavailable
                    browserURL = nil
                }
            }

            let matchedPattern = browserURL.flatMap { firstMatchingPattern(in: $0, patterns: browserURLPatterns) }
            guard browserURL == nil || matchedPattern != nil else { continue }

            excludedIDs.insert(windowID)
            redactedWindowIDs.insert(windowID)
            if redactionContextByWindowID[windowID] == nil {
                redactionWindowOrder.append(windowID)
                redactionContextByWindowID[windowID] = RedactionWindowContext(
                    reason: matchedPattern.map { "Browser URL matches '\($0)'" } ?? "Browser URL unavailable for privacy checks",
                    appBundleID: bundleID,
                    appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                )
            }
            Log.info("[Redaction] Browser window withheld by URL policy", category: .capture)

        }

        for denied in excludedIDs { permitted.removeValue(forKey: denied) }
        return ExclusionComputationResult(
            permitted: permitted,
            excludedWindowIDs: excludedIDs,
            redactedWindowIDs: redactedWindowIDs,
            redactionContextByWindowID: redactionContextByWindowID,
            redactionWindowOrder: redactionWindowOrder
        )
    }

    /// Get bundle ID for a process ID
    private func bundleIDForPID(_ pid: pid_t) -> String? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return app.bundleIdentifier
    }

    private static let windowServerPath = URL(
        fileURLWithPath: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"
    ).resolvingSymlinksInPath().path

    /// Identified by executable path, never by the spoofable owner name.
    private func isWindowServer(_ pid: pid_t) -> Bool {
        guard let path = processPath(pid) else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == Self.windowServerPath
    }

    static let liveProcessPath: @Sendable (pid_t) -> String? = { pid in
        var bytes = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0 else { return nil }
        return String(cString: bytes)
    }

    private func shouldConsiderWindowForCapture(
        _ windowInfo: [String: Any],
        displayBounds: CGRect
    ) -> Bool {
        let alpha = windowInfo[kCGWindowAlpha as String] as? Double ?? 0
        guard alpha > 0 else { return false }

        let isOnScreen = windowInfo[kCGWindowIsOnscreen as String] as? Bool ?? false
        guard isOnScreen else { return false }

        guard let windowBounds = windowBounds(from: windowInfo), windowBounds.intersects(displayBounds) else {
            return false
        }

        return true
    }

    private func windowBounds(from windowInfo: [String: Any]) -> CGRect? {
        guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: Any],
              let x = boundsDict["X"] as? CGFloat,
              let y = boundsDict["Y"] as? CGFloat,
              let width = boundsDict["Width"] as? CGFloat,
              let height = boundsDict["Height"] as? CGFloat,
              width > 1,
              height > 1 else {
            return nil
        }

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func normalizedPatterns(_ patterns: [String]) -> [String] {
        patterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { patternHasContent($0) }
    }

    private func firstMatchingPattern(in value: String, patterns: [String]) -> String? {
        guard !value.isEmpty else { return nil }
        for rawPattern in patterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard patternHasContent(pattern) else { continue }

            if value.range(of: pattern, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return pattern
            }
        }
        return nil
    }

    private func patternHasContent(_ pattern: String) -> Bool {
        pattern.contains(where: { !$0.isWhitespace })
    }

    private func normalizedWindowCacheKey(windowName: String, ownerName: String) -> String {
        let trimmedWindowName = windowName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWindowName.isEmpty {
            return trimmedWindowName
        }
        return ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func appDisplayName(ownerName: String, bundleID: String?) -> String {
        let normalizedOwnerName = ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedOwnerName.isEmpty, normalizedOwnerName.lowercased() != "unknown" {
            return normalizedOwnerName
        }

        if let bundleID {
            let fallbackName = bundleID
                .split(separator: ".")
                .last
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if let fallbackName, !fallbackName.isEmpty {
                return fallbackName
            }
        }

        return "this app"
    }

    private func summarizeRedaction(
        for visibleRedactedWindowIDs: Set<CGWindowID>,
        contextByWindowID: [CGWindowID: RedactionWindowContext],
        redactionOrder: [CGWindowID]
    ) -> RedactionSummary? {
        let orderedVisibleWindowIDs = redactionOrder.filter { visibleRedactedWindowIDs.contains($0) }
        guard let firstWindowID = orderedVisibleWindowIDs.first else { return nil }

        let firstContext = contextByWindowID[firstWindowID] ?? RedactionWindowContext(
            reason: "Redaction rule matched",
            appBundleID: nil,
            appName: nil
        )

        let firstReason = firstContext.reason
        let additionalCount = max(0, orderedVisibleWindowIDs.count - 1)
        guard additionalCount > 0 else {
            return RedactionSummary(
                reason: firstReason,
                appBundleID: firstContext.appBundleID,
                appName: firstContext.appName
            )
        }

        let windowLabel = additionalCount == 1 ? "window" : "windows"
        return RedactionSummary(
            reason: "\(firstReason) (+\(additionalCount) more \(windowLabel))",
            appBundleID: firstContext.appBundleID,
            appName: firstContext.appName
        )
    }

    /// Preserve masked history presentation on pixels composed exclusively
    /// from permitted windows. A failed mask never returns its unmasked input.
    private func captureWithMasking(
        displayID: CGWindowID,
        excludedWindowIDs: Set<CGWindowID>,
        windowList: [[String: Any]],
        filteredBackground fullScreenImage: CGImage
    ) -> FilteredCaptureResult? {

        // If nothing to exclude, return the full screen capture
        if excludedWindowIDs.isEmpty {
            return FilteredCaptureResult(image: fullScreenImage, visibleExcludedWindowIDs: [])
        }

        let displayBounds = CGDisplayBounds(displayID)
        let scale = CGFloat(fullScreenImage.width) / displayBounds.width

        // Build ordered list of window bounds (front to back, as returned by CGWindowListCopyWindowInfo)
        // Windows earlier in the list are in front of windows later in the list
        var windowBoundsInOrder: [(windowID: CGWindowID, rect: CGRect, isExcluded: Bool)] = []

        for windowInfo in windowList {
            guard let windowID = windowInfo[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: Any],
                  let x = boundsDict["X"] as? CGFloat,
                  let y = boundsDict["Y"] as? CGFloat,
                  let width = boundsDict["Width"] as? CGFloat,
                  let height = boundsDict["Height"] as? CGFloat else {
                continue
            }

            // Convert to image coordinates and scale
            let rect = CGRect(
                x: (x - displayBounds.origin.x) * scale,
                y: (y - displayBounds.origin.y) * scale,
                width: width * scale,
                height: height * scale
            )

            windowBoundsInOrder.append((windowID, rect, excludedWindowIDs.contains(windowID)))
        }

        // Calculate visible regions for each excluded window
        // For each excluded window, subtract all windows that are in front of it
        var visibleExcludedRegions: [(windowID: CGWindowID, rect: CGRect)] = []

        for (index, window) in windowBoundsInOrder.enumerated() {
            guard window.isExcluded else { continue }

            // Start with the full window rect
            var visibleRegions = [window.rect]

            // Subtract all windows in front of this one (earlier in the list)
            for frontIndex in 0..<index {
                let frontWindow = windowBoundsInOrder[frontIndex]
                visibleRegions = subtractRect(frontWindow.rect, from: visibleRegions)
            }

            // Add remaining visible regions to mask list
            for region in visibleRegions where region.width > 1 && region.height > 1 {
                visibleExcludedRegions.append((window.windowID, region))
                Log.debug("[Masking] Visible region for window \(window.windowID): \(region)", category: .capture)
            }
        }

        // If no visible regions to mask, return the full capture
        if visibleExcludedRegions.isEmpty {
            Log.info("[Masking] Excluded windows are fully occluded, no masking needed", category: .capture)
            return FilteredCaptureResult(image: fullScreenImage, visibleExcludedWindowIDs: [])
        }

        // Create a new image with visible excluded regions blacked out
        let width = fullScreenImage.width
        let height = fullScreenImage.height

        guard let colorSpace = fullScreenImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            Log.error("[Masking] Failed to create graphics context", category: .capture)
            return nil
        }

        // Draw the full screen image
        context.draw(fullScreenImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Black out visible excluded regions
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for (_, rect) in visibleExcludedRegions {
            // Flip Y coordinate for CGContext (origin is bottom-left)
            let flippedRect = CGRect(
                x: rect.origin.x,
                y: CGFloat(height) - rect.origin.y - rect.height,
                width: rect.width,
                height: rect.height
            )
            context.fill(flippedRect)
        }

        guard let maskedImage = context.makeImage() else {
            Log.error("[Masking] Failed to create masked image", category: .capture)
            return nil
        }

        let visibleExcludedWindowIDs = Set(visibleExcludedRegions.map { $0.windowID })
        Log.info("[Masking] Successfully masked \(visibleExcludedRegions.count) visible regions", category: .capture)
        return FilteredCaptureResult(image: maskedImage, visibleExcludedWindowIDs: visibleExcludedWindowIDs)
    }

    /// Subtract a rectangle from a list of rectangles, returning the remaining visible regions
    /// This handles the case where one rect partially or fully overlaps another
    private func subtractRect(_ subtractor: CGRect, from rects: [CGRect]) -> [CGRect] {
        var result: [CGRect] = []

        for rect in rects {
            let intersection = rect.intersection(subtractor)

            // No overlap - keep the original rect
            if intersection.isNull || intersection.isEmpty {
                result.append(rect)
                continue
            }

            // Full overlap - rect is completely hidden
            if subtractor.contains(rect) {
                continue
            }

            // Partial overlap - split into up to 4 remaining rectangles
            // Top portion (above the intersection)
            if intersection.minY > rect.minY {
                result.append(CGRect(
                    x: rect.minX,
                    y: rect.minY,
                    width: rect.width,
                    height: intersection.minY - rect.minY
                ))
            }

            // Bottom portion (below the intersection)
            if intersection.maxY < rect.maxY {
                result.append(CGRect(
                    x: rect.minX,
                    y: intersection.maxY,
                    width: rect.width,
                    height: rect.maxY - intersection.maxY
                ))
            }

            // Left portion (to the left of intersection, between top and bottom)
            if intersection.minX > rect.minX {
                result.append(CGRect(
                    x: rect.minX,
                    y: intersection.minY,
                    width: intersection.minX - rect.minX,
                    height: intersection.height
                ))
            }

            // Right portion (to the right of intersection, between top and bottom)
            if intersection.maxX < rect.maxX {
                result.append(CGRect(
                    x: intersection.maxX,
                    y: intersection.minY,
                    width: rect.maxX - intersection.maxX,
                    height: intersection.height
                ))
            }
        }

        return result
    }

    /// Convert CGImage to BGRA Data format (matching ScreenCaptureKit's kCVPixelFormatType_32BGRA)
    private func convertCGImageToBGRAData(_ cgImage: CGImage) -> Data? {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4 // BGRA = 4 bytes per pixel
        let dataSize = bytesPerRow * height

        guard width > 0, height > 0, dataSize > 0 else { return nil }

        let pixelBuffer = UnsafeMutableRawPointer.allocate(byteCount: dataSize, alignment: 64)
        pixelBuffer.initializeMemory(as: UInt8.self, repeating: 0, count: dataSize)

        guard let context = CGContext(
            data: pixelBuffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            pixelBuffer.deallocate()
            return nil
        }

        // Draw into manually-owned memory rather than Swift Data's mutable storage.
        // Crash reports showed CoreGraphics aborting inside this draw during rapid
        // window-change captures; a stable raw buffer avoids Data storage movement.
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        return Data(bytesNoCopy: pixelBuffer, count: dataSize, deallocator: .free)
    }
}
