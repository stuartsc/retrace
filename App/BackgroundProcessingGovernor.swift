import Foundation
import CoreGraphics
import Darwin
import Shared

public struct BackgroundProcessingEnvironment: Sendable {
    public let idleSeconds: TimeInterval
    public let lowPowerMode: Bool
    public let pressureAllowsProcessing: Bool
    public let systemAllowsProcessing: Bool
    public let resourceUsage: ResourceUsageSnapshot?
    /// macOS is limiting the processor because of heat, short of the serious state that stops all work.
    public let heldBackByHeat: Bool
    let seriousThermalPressure: Bool
    let memoryUnderPressure: Bool

    public init(idleSeconds: TimeInterval, lowPowerMode: Bool = false,
                pressureAllowsProcessing: Bool = true, systemAllowsProcessing: Bool = true,
                resourceUsage: ResourceUsageSnapshot? = nil, heldBackByHeat: Bool = false,
                seriousThermalPressure: Bool = false, memoryUnderPressure: Bool = false) {
        self.idleSeconds = idleSeconds
        self.lowPowerMode = lowPowerMode
        self.pressureAllowsProcessing = pressureAllowsProcessing
        self.systemAllowsProcessing = systemAllowsProcessing
        self.resourceUsage = resourceUsage
        self.heldBackByHeat = heldBackByHeat
        self.seriousThermalPressure = seriousThermalPressure
        self.memoryUnderPressure = memoryUnderPressure
    }
}

public struct BackgroundProcessingSnapshot: Sendable {
    public let waitingCount: Int
    public let isRunning: Bool
    public let processNow: Bool
    public let isWaitingForQuietMoment: Bool
    public let isClosed: Bool
    public let originalSpoolUnderPressure: Bool
    public let activeKind: BackgroundProcessingKind?
    public let waitReason: BackgroundProcessingWaitReason?
    public let resourceUsage: ResourceUsageSnapshot
}

public enum BackgroundProcessingAdmissionError: Error { case queueFull, closeIncomplete }

/// Owned native scheduling boundary; tests can supply a consumable grant without
/// waiting for macOS to decide when to run an activity.
protocol BackgroundActivityScheduling: Sendable {
    var allowsProcessing: Bool { get }
    func start()
    func finish(deferred: Bool)
    func invalidate()
}

/// One owner for automatic expensive work. Initialization starts no observers or tasks.
/// Durable queues remain in their source owners; this queue holds at most 64 suspended callers.
public actor BackgroundProcessingGovernor: LivePreviewSpeechScheduling, FreshTranscriptionProgressReporting {
    private struct Waiter {
        let id: UUID
        let kind: BackgroundProcessingKind
        let explicitRequest: Bool
        let standalone: NativeMutationFence?
        let continuation: CheckedContinuation<BackgroundProcessingPermit, Error>
        let cancellation: BackgroundProcessingCancellation
    }
    enum AutomaticReviewEndReason: String, Sendable {
        case liveSpeech, input, thermalOrMemory, measurement, systemBusy
        case timeout, spool, explicit, deferral, shutdown, caller
    }

    enum AutomaticReviewEvent: Equatable, Sendable {
        case started
        case revoked(reason: AutomaticReviewEndReason, elapsedMs: Int)
        case released(elapsedMs: Int)
    }

    enum AutomaticReviewStatus: Equatable, Sendable {
        case idle, admitted, waiting(AutomaticReviewWaitReason)
    }

    enum AutomaticReviewWaitReason: Equatable, Sendable {
        case cpuLoad, measurements, temperature, memory, resourcePressure, captureStorage
        case activityMeasurement, activeInput, liveSpeech, cooldown, longerPause, lowPowerMode, macOS, admission
    }

    private struct AutomaticReviewTurn {
        enum Admission { case shortPause, shortPauseRecovery, quietWindow, processNow }
        let startedAt: TimeInterval
        let admission: Admission
        let usedShortRest: Bool
        let recoveringQuietTurn: Bool
        let shortPauseRecoveryDeadline: TimeInterval?
        let recoveryStartedAt: TimeInterval?
        let standalone: NativeMutationFence?
        var committed = false
        var needsMainsForContext = false
        var checkedRecentRecording = false
        var submitted = false
        var timedOutAt: TimeInterval?
        var reservesHistory = false
        var onlyEmptyLookups: Bool?
        var revoked = false
    }

    /// A quick, committed check can leave time for one further recording on
    /// the same macOS grant. Keep the ordinary deadline intact for every
    /// other caller, especially if input returns during this rest.
    private struct QuietReviewFollowUp {
        let releasedAt: TimeInterval
        let releasedAtContinuous: TimeInterval
    }
    private var followUp: QuietReviewFollowUp?
    private var reviewSampleTime: @Sendable () -> TimeInterval = { NativeResourceUsageProbe.uptime }
    private static let shortReviewRest: TimeInterval = 3
    static let ordinaryReviewRest: TimeInterval = 15
    private var reviewOnMains: @Sendable () -> Bool = { PowerStateMonitor.shared.isOnACPower }

    private let observeSystem: Bool
    private let resourceUsage: (any ResourceUsageProviding)?
    private var resourcePolicy = ResourceProcessingPolicy()
    private var fallbackResources = ResourceUsageSeries()
    private var issuedRefresh: UInt64 = 0
    private var appliedRefresh: UInt64 = 0
    private var environment = BackgroundProcessingEnvironment(idleSeconds: 0)
    private var waiters: [Waiter] = []
    private var active: BackgroundProcessingPermit?
    private var activeKind: BackgroundProcessingKind?
    private var activeExplicitRequest = false
    // Two ordinary 1.2-second speech windows. The existing governor monitor wakes parked
    // saved work after a pause, including when the audio source has stopped sending packets.
    static let liveSpeechQuietSeconds: TimeInterval = 2.4
    private var savedAudioMayResumeAt: TimeInterval = 0
    private struct NativeFreshDeferral {
        let startedAt: TimeInterval
        let routeStartedAt: TimeInterval
        let lastSignalAt: TimeInterval
        weak var admission: NativeMutationFence?
    }
    private struct NativeSpeechSignal {
        weak var route: NativeMutationFence?
        let at: TimeInterval
    }
    private struct LocalSpeechSignal {
        weak var route: NativeMutationFence?
        let startedAt: TimeInterval?
        let lastSignalAt: TimeInterval

        func isRecent(at now: TimeInterval) -> Bool {
            (0..<BackgroundProcessingGovernor.liveSpeechQuietSeconds).contains(now - lastSignalAt)
        }

        var qualifies: Bool {
            guard let startedAt, lastSignalAt - startedAt >= BackgroundProcessingGovernor.nativeFreshDeferralThreshold,
                  let route else { return false }
            return (try? route.withJoinedAdmission { true }) == true
        }
    }
    private struct LocalSpeechSignals {
        var microphone: LocalSpeechSignal?
        var system: LocalSpeechSignal?

        subscript(source: AudioSource) -> LocalSpeechSignal? {
            get { source == .microphone ? microphone : system }
            set {
                if source == .microphone { microphone = newValue }
                else { system = newValue }
            }
        }

        var isEmpty: Bool { microphone == nil && system == nil }

        func qualifies(at now: TimeInterval) -> Bool {
            let recent = [microphone, system].compactMap { $0 }.filter { $0.isRecent(at: now) }
            return !recent.isEmpty && recent.allSatisfy(\.qualifies)
        }
    }
    private enum NativeFreshTurn: Equatable { case shared, local }
    private struct ForegroundPreviewTurn {
        let permit: BackgroundProcessingPermit
        let source: AudioSource
        weak var route: NativeMutationFence?
    }
    private static let foregroundPreviewBudget: TimeInterval = 1.5
    private static let foregroundPreviewStartHostPercent = 50.0
    private static let foregroundPreviewContinueHostPercent = 60.0
    private var protectedSpeechSignal: NativeSpeechSignal?
    private var localSpeechSignals = LocalSpeechSignals()
    private var activeNativeFreshUsesLocalSpeech = false
    private var foregroundPreview: ForegroundPreviewTurn?
    private var isRunning: Bool { active != nil || foregroundPreview != nil }
    private static let nativeFreshDeferralThreshold: TimeInterval = 30
    private static let nativeFreshTurnBudget: TimeInterval = 20
    private static let nativeFreshRest: TimeInterval = 90
    // Process CPU is measured across cores. Leave room for the preview and
    // capture before adding a saved-audio decoder to a busy Mac.
    private static let nativeFreshStartCPUPercent = 100.0
    private var nativeFreshDeferral: NativeFreshDeferral?
    private weak var nativeHold: NativeMutationFence?
    private var activeNativeFreshTurn = false
    private var nextNativeFreshTurn: TimeInterval = 0
    // Keep the short gap between voice detection and preview admission clear
    // even if Process now allows other saved work during that interval.
    private var dashboardMayResumeAt: TimeInterval = 0
    private var nextConversationOverlapAdmission: TimeInterval = 0
    private var nextLocalRefinementAdmission: TimeInterval = 0
    // New saved speech normally gets the model back within 15 s. When that
    // repeatedly interrupts a slow decoder, the queue would never make a
    // durable review. After serving fresh work, let ONE quiet turn finish.
    // This is a deadline only. It cannot admit a job or override macOS.
    private static let reviewTurnBudget: TimeInterval = 15
    private static let quietCatchUpBudget: TimeInterval = 60
    private struct InterruptedReview {
        let at: TimeInterval
        var committed: UUID?
        var servedFresh = false
    }
    private var interruptedReview: InterruptedReview?
    // Only confirmed native timeouts constrain short pauses. No row,
    // source or transcript is retained by this machine-wide cost signal.
    private static let shortReviewRetryInterval: TimeInterval = 300
    private static let shortReviewRecoveryIdle: TimeInterval = 60
    private static let shortReviewRecoveryBudget: TimeInterval = 60
    private struct ShortReviewDeferral {
        let startedAt: TimeInterval
        var usedRecovery = false
        // One completed read may leave half the original minute available.
        // This identity cannot keep a retired recording route alive.
        weak var remainderOwner: NativeMutationFence?
    }
    private var lastShortTimeout: TimeInterval?
    private var shortReviewDeferral: ShortReviewDeferral?
    /// Whisper's helper threads ignore the caller's utility priority and run level with the
    /// apps in front, spinning while they wait. One thread is the caller's own, so it has none.
    private static let nativeThreads = 1
    private var automaticReview: AutomaticReviewTurn?
    private let reviewLog: @Sendable (AutomaticReviewEvent) -> Void
    private var processNow = false
    private var originalSpoolUnderPressure = false
    private var closed = false
    private var joinedClose = false
    private var closeCallers = 0
    private var consecutiveSpeech = 0
    private var consecutiveFreshOCR = 0
    private var consecutivePreferred = 0
    private var monitor: Task<Void, Never>?
    // Input and pressure changes can revoke running work. Deliver the observation
    // promptly even while macOS is deferring background inference.
    private let monitorQueue = DispatchQueue(label: "com.retrace.processing-monitor", qos: .utility)
    private let monitorDelayInterval: DispatchTimeInterval
    private let monitorDelayCheckpoint: (@Sendable (BackgroundProcessingMonitorDelay.Checkpoint) -> Void)?
    private var scheduler: (any BackgroundActivityScheduling)?
    private var scheduledWindowStarted: TimeInterval?
    private var activeUsesScheduledWindow = false
    private static let pacedTranscriptionRest: TimeInterval = 30
    private static let maximumOverdueCPURest: TimeInterval = 90
    private var nextPacedTranscriptionAdmission: TimeInterval = 0
    private var nextOverdueAdmissionUnderLoad: TimeInterval = 0
    private var activeMeasuresOverdueCost = false
    private var activeMeasuresFreshTranscriptionCost = false
    private var lastFreshTranscriptionCompletion: (endedAt: TimeInterval, duration: TimeInterval)?
    private var latestAppCPUIsHigh = false
    /// Saved audio keeps moving while macOS limits the processor, resting twice as long as each job took.
    private var nextFirstPassAdmissionInHeat: TimeInterval = 0
    private static let longestFirstPassRestInHeat: TimeInterval = 60
    private var activeSince: TimeInterval = 0
    private var dictationYieldUntil: TimeInterval = 0
    /// Earliest next fresh-OCR admission; only enforced while the CPU budget is exceeded.
    private var nextFreshOCRAdmission: TimeInterval = 0
    private var lastDenialLog: TimeInterval?
    private var lastDenialReason: BackgroundProcessingWaitReason?
    // Camera and microphone writes keep running. Defer only text extraction
    // from retained frames while sustained CPU is high during interaction.
    private var freshOCRPaceSeconds: TimeInterval {
        if environment.heldBackByHeat && !originalSpoolUnderPressure { return 8 }
        guard !originalSpoolUnderPressure, resourcePolicy.reason == .cpuBudget,
              let cpu = environment.resourceUsage?.oneMinute.cpuPercent else { return 2 }
        if cpu >= 80 { return 8 }
        if cpu >= 50 { return 5 }
        return 2
    }
    private static let conversationOverlapPaceSeconds: TimeInterval = 12
    private static let denialLogIntervalSeconds: TimeInterval = 600
    private var monotonicNow: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private static let scheduledWindowBudget: TimeInterval = 20
    /// An old frame takes under a second, and each turn given back waits behind seconds of saved speech.
    private static let oldScreenTextTurn: TimeInterval = 10
    private var memoryPressure: BackgroundMemoryPressureBridge?
    private var closing: [CheckedContinuation<Void, Never>] = []

    public init(observeSystem: Bool = true, resourceUsage: (any ResourceUsageProviding)? = nil) {
        self.observeSystem = observeSystem
        self.resourceUsage = resourceUsage
        monitorDelayInterval = .seconds(1)
        monitorDelayCheckpoint = nil
        reviewLog = { Self.logAutomaticReviewEvent($0) }
    }

    init(scheduler: any BackgroundActivityScheduling,
         monotonicNow: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         reviewSampleTime: (@Sendable () -> TimeInterval)? = nil,
         reviewOnMains: @escaping @Sendable () -> Bool = { true },
         reviewLog: @escaping @Sendable (AutomaticReviewEvent) -> Void = { BackgroundProcessingGovernor.logAutomaticReviewEvent($0) }) {
        observeSystem = false; resourceUsage = nil
        monitorDelayInterval = .seconds(1)
        monitorDelayCheckpoint = nil
        self.scheduler = scheduler
        self.reviewSampleTime = reviewSampleTime ?? monotonicNow
        self.reviewOnMains = reviewOnMains
        self.monotonicNow = monotonicNow
        self.reviewLog = reviewLog
    }

    /// Internal fixture boundary: tests still run the actual native timer and
    /// observer lifecycle, with immutable checkpoints shared by all build modes.
    init(resourceUsage: any ResourceUsageProviding, monitorDelayInterval: DispatchTimeInterval,
         monitorDelayCheckpoint: (@Sendable (BackgroundProcessingMonitorDelay.Checkpoint) -> Void)? = nil) {
        observeSystem = true
        self.resourceUsage = resourceUsage
        self.monitorDelayInterval = monitorDelayInterval
        self.monitorDelayCheckpoint = monitorDelayCheckpoint
        reviewLog = { Self.logAutomaticReviewEvent($0) }
    }

    public func tryAcquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit? {
        try await tryAcquire(kind, interruptReview: true)
    }

    public func tryAcquireQuietPreview() async throws -> BackgroundProcessingPermit? {
        try await tryAcquire(.livePreview, interruptReview: false)
    }

    /// Only the local, warm Tiny CPU preview may use this capacity while its
    /// speech session is sharing the Mac with a protected saved recording.
    func tryAcquireForegroundPreview(requiring route: NativeMutationFence, source: AudioSource = .microphone)
        throws -> BackgroundProcessingPermit? {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard source.isNativeCaptureTrack, foregroundPreview == nil, activeNativeFreshTurn,
              active?.cancellation.isCancelled == false,
              canShareProtectedSpeech(on: source, requiring: route),
              let host = foregroundPreviewHostLoad(starting: true),
              host < Self.foregroundPreviewStartHostPercent else { return nil }
        do {
            return try route.withJoinedAdmission {
                let permit = BackgroundProcessingPermit(threadCount: Self.nativeThreads)
                permit.cancellation.expire(at: reviewSampleTime() + Self.foregroundPreviewBudget, now: reviewSampleTime)
                foregroundPreview = .init(permit: permit, source: source, route: route)
                return permit
            }
        } catch is CancellationError {
            try Task.checkCancellation()
            return nil
        }
    }

    private func canShareProtectedSpeech(on source: AudioSource, requiring route: NativeMutationFence) -> Bool {
        let now = reviewSampleTime()
        if activeNativeFreshUsesLocalSpeech {
            guard let signal = localSpeechSignals[source], signal.route === route, signal.isRecent(at: now) else {
                return false
            }
            return localSpeechSignals.qualifies(at: now)
        }
        guard source == .microphone, let signal = protectedSpeechSignal, signal.route === route else { return false }
        return (0..<Self.liveSpeechQuietSeconds).contains(now - signal.at)
    }

    private func tryAcquire(_ kind: BackgroundProcessingKind, interruptReview: Bool) async throws -> BackgroundProcessingPermit? {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        await startObservationIfNeeded()
        if observeSystem { await refreshEnvironment() }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let explicitRequest = BackgroundProcessingContext.explicitRequest
        finishExpiredScheduledWindowIfIdle()
        if interruptReview, kind == .livePreview,
           foregroundPreview != nil || activeKind == .conversationOverlap ||
               activeKind == .localAudioRefinement || hasDashboardCheck,
           mayProcess(kind: kind, explicitRequest: explicitRequest) {
            livePreviewSpeechWindowArrived()
        }
        guard !isRunning, !waiters.contains(where: { mayProcess($0) }),
              mayProcess(kind: kind, explicitRequest: explicitRequest) else { return nil }
        let permit = BackgroundProcessingPermit(threadCount: Self.nativeThreads)
        activate(permit, kind: kind, explicitRequest: explicitRequest)
        consecutiveSpeech = kind == .ambientSpeech || kind.isFreshAudio ? min(consecutiveSpeech + 1, 3) : 0
        consecutiveFreshOCR = kind == .freshOCR ? min(consecutiveFreshOCR + 1, 3) : 0
        consecutivePreferred = kind.isFresh || kind == .ambientSpeech ? min(consecutivePreferred + 1, 3) : 0
        if kind == .freshOCR { nextFreshOCRAdmission = monotonicNow() + freshOCRPaceSeconds }
        return permit
    }

    // A dashboard check may bypass the idle timer. It must never displace
    // a live utterance or wait behind an unsafe host and start much later.
    private var hasDashboardCheck: Bool {
        activeKind == .dashboardRefresh || waiters.contains(where: { $0.kind == .dashboardRefresh })
    }

    private var canRefreshDashboard: Bool {
        guard environment.pressureAllowsProcessing, !environment.heldBackByHeat,
              resourcePolicy.reason == nil || resourcePolicy.reason == .cpuBudget,
              foregroundPreview == nil, activeKind != .livePreview,
              !waiters.contains(where: { $0.kind == .livePreview && !$0.cancellation.isCancelled })
        else { return false }
        return monotonicNow() >= max(dashboardMayResumeAt, dictationYieldUntil)
    }

    private func deferDashboardRefresh() {
        if activeKind == .dashboardRefresh { active?.cancellation.cancel() }
        for index in waiters.indices.reversed() where waiters[index].kind == .dashboardRefresh {
            let pending = waiters.remove(at: index)
            pending.cancellation.cancel()
            pending.continuation.resume(throwing: ManualAudioWorkError.busy)
        }
    }

    public func livePreviewSpeechWindowArrived(requiring admission: NativeMutationFence) {
        guard !closed else { return }
        // Recheck cancellation, the exact preview interval and its hardware
        // route after the actor hop. Never retain a recording or its words.
        try? admission.withJoinedAdmission { deferForLiveSpeech(nativeAdmission: admission) }
    }

    func localPreviewSpeechWindowArrived(requiring route: NativeMutationFence, source: AudioSource = .microphone) {
        guard !closed, source.isNativeCaptureTrack else { return }
        let starting = foregroundPreview == nil
        let host = foregroundPreviewHostLoad(starting: starting)
        let hostLimit = starting ? Self.foregroundPreviewStartHostPercent : Self.foregroundPreviewContinueHostPercent
        try? route.withJoinedAdmission {
            if let host, host < hostLimit {
                deferForLiveSpeech(nativeAdmission: route, localSource: source)
            } else {
                // Keep ordinary serial capture priority when this Mac cannot
                // offer an overlapping turn. Do not bank a native deferral.
                let keepLiveDraft = foregroundPreview?.route === route &&
                    host.map { $0 < ResourceProcessingPolicy.hostOverloadCPUPercent } == true
                deferForLiveSpeech(nativeAdmission: nil, keepingForegroundPreview: keepLiveDraft)
            }
        }
    }

    public func livePreviewSpeechWindowArrived() {
        deferForLiveSpeech(nativeAdmission: nil)
    }

    private func deferForLiveSpeech(nativeAdmission: NativeMutationFence?, localSource: AudioSource? = nil,
                                    keepingForegroundPreview: Bool = false) {
        guard !closed else { return }
        let resumeAt = monotonicNow() + Self.liveSpeechQuietSeconds
        dashboardMayResumeAt = resumeAt
        deferDashboardRefresh()
        followUp = nil
        interruptedReview = nil
        nativeHold = nil
        let signalAt = reviewSampleTime()
        if localSource == nil {
            localSpeechSignals = .init()
            if activeNativeFreshUsesLocalSpeech { active?.cancellation.cancel() }
        } else {
            nativeFreshDeferral = nil
            if activeNativeFreshTurn && !activeNativeFreshUsesLocalSpeech { active?.cancellation.cancel() }
        }
        if let signal = protectedSpeechSignal {
            if localSource == nil, let nativeAdmission, signal.route === nativeAdmission,
               (0..<Self.liveSpeechQuietSeconds).contains(signalAt - signal.at) {
                protectedSpeechSignal = .init(route: nativeAdmission, at: signalAt)
            } else {
                protectedSpeechSignal = nil
                if nativeAdmission != nil { foregroundPreview?.permit.cancellation.cancel() }
            }
        }
        if nativeAdmission == nil {
            nativeFreshDeferral = nil
            if activeNativeFreshTurn { active?.cancellation.cancel() }
        }
        if !keepingForegroundPreview, let preview = foregroundPreview,
           nativeAdmission == nil || (localSource == nil || localSource == preview.source) && preview.route !== nativeAdmission {
            preview.permit.cancellation.cancel()
        }
        guard !processNow, mayProcess(kind: .livePreview, explicitRequest: false) else { return }
        savedAudioMayResumeAt = resumeAt
        nativeHold = nativeAdmission
        let interruptedFresh = activeKind == .freshTranscription && !activeExplicitRequest &&
            active?.cancellation.isCancelled == false
        if !activeExplicitRequest, !activeNativeFreshTurn,
           activeKind?.isFirstPass == true || activeKind == .conversationOverlap || activeKind == .localAudioRefinement {
            revokeActive(reason: .liveSpeech)
        }
        if let nativeAdmission {
            if let localSource {
                noteLocalSpeechDeferral(source: localSource, admission: nativeAdmission, interruptedFresh: interruptedFresh)
            } else {
                noteNativeFreshDeferral(admission: nativeAdmission, interruptedFresh: interruptedFresh)
            }
        }
    }

    private var hasWaitingFreshTranscription: Bool {
        waiters.contains { $0.kind == .freshTranscription && !$0.explicitRequest && !$0.cancellation.isCancelled }
    }

    private func canRunDuringNativeSpeech(starting: Bool) -> Bool {
        guard !originalSpoolUnderPressure, environment.pressureAllowsProcessing, !environment.heldBackByHeat,
              !environment.seriousThermalPressure, !environment.memoryUnderPressure,
              let sample = currentResourceSample,
              resourcePolicy.reason == nil || resourcePolicy.reason == .cpuBudget else { return false }
        // Admission needs headroom. Once the turn starts, its own CPU burst
        // must not undo it while the host and other safety checks still hold.
        if starting {
            guard let app = sample.oneMinute.cpuPercent, (0..<Self.nativeFreshStartCPUPercent).contains(app),
                  let host = sample.systemFiveSecondCPUPercent,
                  (0..<ResourceProcessingPolicy.hostRecoveryCPUPercent).contains(host) else { return false }
        }
        return mayProcess(kind: .freshTranscription, explicitRequest: false,
                          enforceTranscriptionRest: starting, ignoringLiveSpeech: true)
    }

    private func foregroundPreviewHostLoad(starting: Bool) -> Double? {
        guard !processNow, !environment.lowPowerMode,
              environment.idleSeconds.isFinite, environment.idleSeconds >= 5,
              !BackgroundProcessingContext.explicitRequest,
              !waiters.contains(where: {
                  ($0.explicitRequest || $0.kind == .livePreview) && !$0.cancellation.isCancelled
              }),
              canRunDuringNativeSpeech(starting: false),
              let sample = currentResourceSample,
              let app = sample.oneMinute.cpuPercent, app.isFinite, app >= 0,
              !starting || app < Self.nativeFreshStartCPUPercent,
              let host = sample.systemFiveSecondCPUPercent, (0...100).contains(host),
              reviewOnMains() else { return nil }
        return host
    }

    private func noteNativeFreshDeferral(admission: NativeMutationFence, interruptedFresh: Bool) {
        guard !activeNativeFreshTurn, interruptedFresh || hasWaitingFreshTranscription,
              canRunDuringNativeSpeech(starting: true) else {
            nativeFreshDeferral = nil
            return
        }
        let now = reviewSampleTime()
        var startedAt = now
        var routeStartedAt = now
        // Require actual advancing words on both sides of every gap. A pause,
        // sleep, or closed route cannot qualify a later event for a turn.
        if let prior = nativeFreshDeferral, let previousAdmission = prior.admission,
           (0..<Self.liveSpeechQuietSeconds).contains(now - prior.lastSignalAt),
           previousAdmission === admission || (try? previousAdmission.withJoinedAdmission { true }) == true {
            startedAt = prior.startedAt
            if previousAdmission === admission { routeStartedAt = prior.routeStartedAt }
        }
        nativeFreshDeferral = .init(startedAt: startedAt, routeStartedAt: routeStartedAt,
                                    lastSignalAt: now, admission: admission)
        if now - startedAt >= Self.nativeFreshDeferralThreshold, now >= nextNativeFreshTurn {
            // Eligibility is available only in this joined callback. A monitor
            // tick or retry cannot use a route's previous notification to admit work.
            admit(offeringNativeFreshTurn: .shared)
        }
    }

    private func noteLocalSpeechDeferral(source: AudioSource, admission: NativeMutationFence, interruptedFresh: Bool) {
        let now = reviewSampleTime()
        let prior = localSpeechSignals[source]
        let continuous = prior?.route === admission && prior?.isRecent(at: now) == true
        let demand = interruptedFresh || hasWaitingFreshTranscription
        let startedAt: TimeInterval?
        if activeNativeFreshTurn {
            startedAt = continuous ? prior?.startedAt : nil
        } else if demand && canRunDuringNativeSpeech(starting: true) {
            startedAt = (continuous ? prior?.startedAt : nil) ?? now
        } else {
            startedAt = nil
        }
        localSpeechSignals[source] = .init(route: admission, startedAt: startedAt, lastSignalAt: now)
        let qualified = localSpeechSignals.qualifies(at: now)
        if activeNativeFreshUsesLocalSpeech {
            if !qualified { active?.cancellation.cancel() }
        } else if !activeNativeFreshTurn, qualified, now >= nextNativeFreshTurn {
            // Every recently speaking local source must qualify on its own route.
            admit(offeringNativeFreshTurn: .local)
        }
    }

    /// Dictation shares the first-pass model and somebody is waiting for its words.
    /// Stop saved-audio inference now and keep it off the model until dictation has reached it.
    public func yieldToDictation() {
        deferDashboardRefresh()
        followUp = nil
        interruptedReview = nil
        nativeFreshDeferral = nil
        localSpeechSignals = .init()
        dictationYieldUntil = monotonicNow() + Self.liveSpeechQuietSeconds
        foregroundPreview?.permit.cancellation.cancel()
        if !activeExplicitRequest, let activeKind,
           Self.sharesDictationModel(activeKind) || activeKind == .localAudioRefinement {
            revokeActive(reason: .input)
        }
    }

    private static func sharesDictationModel(_ kind: BackgroundProcessingKind) -> Bool {
        kind.isFirstPass || kind == .ambientSpeech || kind == .ambientSilence
    }

    public func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        try await acquire(kind, standalone: nil)
    }

    func acquire(_ kind: BackgroundProcessingKind, standalone: NativeMutationFence?) async throws -> BackgroundProcessingPermit {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard waiters.count < 64 else { throw BackgroundProcessingAdmissionError.queueFull }
        await startObservationIfNeeded()
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let id = UUID()
        let cancellation = BackgroundProcessingCancellation()
        let explicitRequest = BackgroundProcessingContext.explicitRequest
        if kind == .dashboardRefresh {
            guard explicitRequest, canRefreshDashboard else { throw ManualAudioWorkError.busy }
        } else if kind == .livePreview, hasDashboardCheck || foregroundPreview != nil {
            livePreviewSpeechWindowArrived()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !cancellation.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(id: id, kind: kind, explicitRequest: explicitRequest, standalone: standalone,
                                    continuation: continuation, cancellation: cancellation)
                waiters.append(waiter)
                if explicitRequest && !activeExplicitRequest {
                    revokeActive(reason: .explicit)
                } else if automaticReview?.admission == .shortPauseRecovery,
                          kind != .livePreview, interruptsActiveShortReviewRecovery(waiter) {
                    revokeActive(reason: .deferral)
                }
                if kind.isFirstPass && automaticReview?.usedShortRest == true {
                    revokeActive(reason: .liveSpeech)
                } else if kind == .freshTranscription && reviewDeadlineReached {
                    revokeActive(reason: .timeout)
                }
                // A visible transcript check may finish its bounded turn ahead of periodic
                // OCR or saved-audio preparation. An actual live utterance can still revoke it.
                if kind.isFresh, !activeExplicitRequest, !(kind == .livePreview && processNow),
                   activeKind != .conversationOverlap || kind == .livePreview,
                   activeKind != .localAudioRefinement || kind == .livePreview,
                   mayProcess(kind: kind, explicitRequest: false) {
                    if kind == .livePreview, activeKind?.isFirstPass == true || activeKind == .conversationOverlap || activeKind == .localAudioRefinement {
                        livePreviewSpeechWindowArrived()
                    } else if activeKind?.isFresh != true && !(kind == .livePreview && activeKind == .historicalOCR) {
                        active?.cancellation.cancel()
                    }
                }
                admit()
            }
        } onCancel: {
            // Set the native flag immediately, even if actor delivery is delayed.
            cancellation.cancel()
            Task { await self.cancelWaiter(id) }
        }
    }

    enum ShortReviewOpportunity { case ordinary, timedOut, recovery }

    /// A cancellation after submission is not necessarily a short deadline.
    /// Input, privacy, battery and pressure cancellations cannot earn a retry.
    func shortReviewOpportunity(_ permit: BackgroundProcessingPermit) -> ShortReviewOpportunity {
        guard !closed, !processNow, !activeExplicitRequest,
              active?.id == permit.id, active?.cancellation === permit.cancellation,
              let review = automaticReview else { return .ordinary }
        if review.admission == .shortPause, review.submitted, review.timedOutAt != nil {
            return .timedOut
        }
        if review.admission == .shortPauseRecovery, !review.revoked, !permit.cancellation.isCancelled {
            return .recovery
        }
        return .ordinary
    }

    /// Report after joining the native call, even if this exact permit
    /// was revoked mid-read. A model load or an empty scan does not count.
    func noteAutomaticReviewSubmitted(_ permit: BackgroundProcessingPermit) {
        guard active?.id == permit.id, active?.cancellation === permit.cancellation else { return }
        automaticReview?.submitted = true
    }

    /// Includes a durable decision to retain the original wording. A native
    /// answer by itself says nothing about the current media or its commit.
    func noteDurableReviewCommitted(_ permit: BackgroundProcessingPermit) {
        guard active?.id == permit.id, active?.cancellation === permit.cancellation,
              automaticReview?.submitted == true else { return }
        automaticReview?.committed = true
    }

    func noteAutomaticReviewLookup(_ permit: BackgroundProcessingPermit, empty: Bool) {
        guard active?.id == permit.id, active?.cancellation === permit.cancellation,
              automaticReview?.recoveringQuietTurn == true, automaticReview?.onlyEmptyLookups != false else { return }
        automaticReview?.onlyEmptyLookups = empty
    }

    func noteRecentReviewCommitted(_ permit: BackgroundProcessingPermit) {
        guard active?.id == permit.id else { return }
        automaticReview?.checkedRecentRecording = true
    }

    func reviewIsRecentOnly(_ permit: BackgroundProcessingPermit) -> Bool {
        active?.id != permit.id || automaticReview?.usedShortRest == true
    }

    /// A long quiet turn and Process now can finish jobs that would time out
    /// in an ordinary pause. Count the whole turn, including model warm-up.
    func canVouchForShortReview(_ permit: BackgroundProcessingPermit) -> Bool {
        guard !closed, !processNow, !activeExplicitRequest,
              active?.id == permit.id, active?.cancellation === permit.cancellation,
              !permit.cancellation.isCancelled, activeKind == .localAudioRefinement,
              let review = automaticReview, !review.revoked, review.admission != .processNow else { return false }
        let elapsed = monotonicNow() - review.startedAt
        return elapsed >= 0 && elapsed < Self.reviewTurnBudget
    }

    /// Revisit a previously rejected reading only in a scheduled quiet window.
    /// A short pause or a request to process now does not widen the queue.
    func olderCaptionPowerCheck(_ permit: BackgroundProcessingPermit) -> (@Sendable () -> Bool)? {
        guard active?.id == permit.id, active?.cancellation === permit.cancellation,
              activeKind == .localAudioRefinement, !activeExplicitRequest, activeUsesScheduledWindow,
              let review = automaticReview, review.admission == .quietWindow, !review.usedShortRest, !review.revoked,
              !processNow, !environment.lowPowerMode, reviewOnMains(),
              automaticReviewRevocationReason == nil else { return nil }
        // Only an actual caption check has the additional power restriction.
        // Ordinary quality work on this same permit retains its own policy.
        return { [reviewOnMains, observeSystem] in
            reviewOnMains() && (!observeSystem || !ProcessInfo.processInfo.isLowPowerModeEnabled)
        }
    }

    /// A normal review can start during a short pause. In Low Power Mode
    /// contextual inference needs an actual quiet grant and the full rest.
    func idleLowPowerContextPermitID(_ permit: BackgroundProcessingPermit) -> UUID? {
        guard environment.lowPowerMode, active?.id == permit.id, activeKind == .localAudioRefinement,
              let review = automaticReview, review.admission == .quietWindow, !review.usedShortRest,
              activeUsesScheduledWindow, !processNow, automaticReviewRevocationReason == nil,
              reviewOnMains() else { return nil }
        automaticReview?.needsMainsForContext = true
        return permit.id
    }

    /// The caller and the governor must both use the selected rest. The
    /// actual admission and fresh resource checks still happen at acquisition.
    func finishAutomaticReview(_ permit: BackgroundProcessingPermit, reservingHistory: Bool = false) async -> Duration {
        if reservingHistory, active?.id == permit.id { automaticReview?.reservesHistory = true }
        await release(permit)
        return .seconds(followUp == nil ? Self.ordinaryReviewRest : Self.shortReviewRest)
    }

    public func noteFreshTranscriptionCommitted(_ permit: BackgroundProcessingPermit) {
        guard interruptedReview != nil, activeMeasuresFreshTranscriptionCost, !closed, !processNow,
              active?.id == permit.id, active?.cancellation === permit.cancellation,
              !permit.cancellation.isCancelled, !Task.isCancelled else { return }
        interruptedReview?.committed = permit.id
    }

    private func finishReviewTiming(_ turn: AutomaticReviewTurn, cancelled: Bool) {
        let elapsed = monotonicNow() - turn.startedAt
        if turn.recoveringQuietTurn,
           turn.onlyEmptyLookups != true || turn.submitted || cancelled || turn.revoked ||
            !(0..<Self.reviewTurnBudget).contains(elapsed) {
            // A quick empty selection leaves the original expiry in place.
            // A revoked turn or time spent beyond the normal budget uses it up.
            interruptedReview = nil
        }

        guard turn.submitted, turn.admission != .processNow else { return }
        // Only the original long turn has a recovery start. A quick result
        // from its remainder must not reset the window or admit a third read.
        if turn.admission == .shortPauseRecovery, turn.recoveryStartedAt == nil { return }
        if !cancelled, !turn.revoked, turn.checkedRecentRecording, (0..<Self.reviewTurnBudget).contains(elapsed) {
            lastShortTimeout = nil
            shortReviewDeferral = nil
        } else if let start = turn.recoveryStartedAt, let owner = turn.standalone,
                  turn.committed, !turn.revoked, !cancelled, !closed, !processNow,
                  !environment.lowPowerMode, reviewOnMains(), automaticReviewRevocationReason == nil {
            let continuous = reviewSampleTime() - start
            let half = Self.shortReviewRecoveryBudget / 2
            // Charge the entire turn through the joined release. Neither
            // clock may show a sleep, a backwards jump, or excess work.
            if (Self.reviewTurnBudget...half).contains(elapsed),
               (Self.reviewTurnBudget...half).contains(continuous),
               abs(continuous - elapsed) < 0.25, (try? owner.withAdmission { true }) == true {
                shortReviewDeferral?.remainderOwner = owner
            }
        } else if turn.admission == .shortPause, let now = turn.timedOutAt {
            if let last = lastShortTimeout, (0..<Self.shortReviewRetryInterval).contains(now - last) {
                shortReviewDeferral = .init(startedAt: now)
                lastShortTimeout = nil
            } else {
                lastShortTimeout = now
            }
        }
    }

    public func release(_ permit: BackgroundProcessingPermit) async {
        if foregroundPreview?.permit.id == permit.id {
            foregroundPreview = nil
            if !isRunning { await finishRelease() }
            return
        }
        guard active?.id == permit.id else { return }
        if let review = automaticReview, review.admission == .shortPauseRecovery || review.recoveringQuietTurn,
           reviewDeadlineReached {
            revokeActive(reason: .timeout)
        }
        // Explicit/manual probes and fresh OCR never consume the native quiet-
        // time grant. Otherwise an empty manual lane could end every scheduler
        // window before the historical lane gets a chance to claim its work.
        let usedScheduledWindow = activeUsesScheduledWindow
        if activeKind?.isPacedTranscription == true { recordPacedTranscriptionRest(permit) }
        if activeMeasuresFreshTranscriptionCost && !Task.isCancelled && !permit.cancellation.isCancelled {
            if interruptedReview?.committed == permit.id, active?.cancellation === permit.cancellation {
                interruptedReview?.servedFresh = true
            }
            let now = monotonicNow()
            let duration = now - activeSince
            // A stale-row recheck can return in microseconds. Making the next
            // caller wait for a full observation tick would throttle empty reads.
            if duration.isFinite && duration >= 0.25 {
                lastFreshTranscriptionCompletion = (endedAt: now, duration: duration)
            }
        }
        if activeKind?.isFirstPass == true && !permit.cancellation.isCancelled {
            let now = monotonicNow()
            nextFirstPassAdmissionInHeat = now + min(2 * (now - activeSince), Self.longestFirstPassRestInHeat)
        }
        if activeKind == .localAudioRefinement {
            if permit.cancellation.isCancelled { recordRevocation(.caller) }
            if let review = automaticReview {
                finishReviewTiming(review, cancelled: Task.isCancelled || permit.cancellation.isCancelled)
                reviewLog(.released(elapsedMs: elapsedMilliseconds(since: review.startedAt)))
                if !Task.isCancelled, !permit.cancellation.isCancelled, !review.revoked,
                   review.checkedRecentRecording, !review.reservesHistory, !review.usedShortRest,
                   review.admission == .quietWindow,
                   (0...5).contains(monotonicNow() - review.startedAt),
                   quietReviewSample != nil {
                    followUp = .init(releasedAt: monotonicNow(), releasedAtContinuous: reviewSampleTime())
                }
            }
            automaticReview = nil
            // A slow CPU decode must be followed by breathing room even if
            // the caller polls more often or the preceding turn was cancelled.
            nextLocalRefinementAdmission = monotonicNow() + (resourcePolicy.reason == .cpuBudget ? 60 : Self.ordinaryReviewRest)
        }
        if activeKind == .conversationOverlap && resourcePolicy.reason == .cpuBudget {
            nextConversationOverlapAdmission = monotonicNow() + Self.conversationOverlapPaceSeconds
        }
        if activeNativeFreshTurn {
            nextNativeFreshTurn = reviewSampleTime() + Self.nativeFreshRest
            activeNativeFreshTurn = false
            activeNativeFreshUsesLocalSpeech = false
            protectedSpeechSignal = nil
            localSpeechSignals = .init()
        }
        active = nil
        activeKind = nil
        activeExplicitRequest = false
        activeUsesScheduledWindow = false
        activeMeasuresOverdueCost = false
        activeMeasuresFreshTranscriptionCost = false
        if usedScheduledWindow && permit.cancellation.isCancelled {
            finishScheduledWindow(deferred: true)
        } else {
            finishExpiredScheduledWindowIfIdle()
        }
        if !isRunning { await finishRelease() }
    }

    private func finishRelease() async {
        if closed {
            let continuations = closing
            closing.removeAll()
            continuations.forEach { $0.resume() }
        } else {
            if observeSystem { await refreshEnvironment() }
            admit()
        }
    }

    /// Only old screen text in a macOS quiet window, and only until something live or requested waits.
    public func mayContinue(_ permit: BackgroundProcessingPermit) async -> Bool {
        let now = monotonicNow()
        return active?.id == permit.id && !permit.cancellation.isCancelled
            && activeKind == .historicalOCR && activeUsesScheduledWindow && quietWindowAvailable
            && now - activeSince < Self.oldScreenTextTurn && now >= savedAudioMayResumeAt
            && !waiters.contains { ($0.explicitRequest || $0.kind.isFresh) && mayProcess($0) }
    }

    public func updateEnvironment(_ value: BackgroundProcessingEnvironment) {
        environment = value
        if !value.idleSeconds.isFinite || value.idleSeconds < 300 ||
            !value.pressureAllowsProcessing || value.heldBackByHeat {
            interruptedReview = nil
        }
        if let sample = value.resourceUsage {
            resourcePolicy.update(sample, idleSeconds: value.idleSeconds)
            latestAppCPUIsHigh = (sample.oneMinute.cpuPercent ?? 0) >= 50
        }
        if hasDashboardCheck && !canRefreshDashboard { deferDashboardRefresh() }
        if nativeFreshDeferral != nil && !canRunDuringNativeSpeech(starting: true) {
            nativeFreshDeferral = nil
        }
        if !activeNativeFreshUsesLocalSpeech, !localSpeechSignals.isEmpty,
           foregroundPreviewHostLoad(starting: true).map({ $0 < Self.foregroundPreviewStartHostPercent }) != true {
            localSpeechSignals = .init()
        }
        // An admitted, bounded fresh utterance may finish its own CPU burst. Killing
        // it for raising the app average would repeatedly redo the same audio.
        let finishingFreshBurst = activeKind?.isFresh == true && value.pressureAllowsProcessing &&
            (resourcePolicy.reason == .cpuBudget || (resourcePolicy.reason == nil && value.heldBackByHeat))
        let lostScheduledGrant = activeUsesScheduledWindow &&
            (!value.idleSeconds.isFinite || value.idleSeconds < 300 ||
             !value.systemAllowsProcessing || !(scheduler?.allowsProcessing ?? true))
        // A rest can become relevant again as the CPU budget changes. It only gates new turns.
        if automaticReview != nil {
            if let reason = automaticReviewRevocationReason {
                if reason == .liveSpeech { livePreviewSpeechWindowArrived() }
                else { revokeActive(reason: reason) }
            }
        } else if activeNativeFreshTurn {
            if !canRunDuringNativeSpeech(starting: false) { active?.cancellation.cancel() }
        } else if lostScheduledGrant || (!finishingFreshBurst && !mayProcess(kind: activeKind,
                   explicitRequest: activeExplicitRequest, enforceTranscriptionRest: false)) {
            active?.cancellation.cancel()
        }
        if let preview = foregroundPreview {
            let host = foregroundPreviewHostLoad(starting: false)
            if host.map({ $0 >= Self.foregroundPreviewContinueHostPercent }) ?? true, activeNativeFreshTurn {
                // Reclaim the extra thread as soon as overlap loses headroom.
                active?.cancellation.cancel()
            }
            if host.map({ $0 < ResourceProcessingPolicy.hostOverloadCPUPercent }) != true ||
                (try? preview.route?.withJoinedAdmission { true }) != true {
                preview.permit.cancellation.cancel()
            }
        }
        if !isRunning && !mayProcess { finishScheduledWindow(deferred: true) }
        finishExpiredScheduledWindowIfIdle()
        admit()
    }

    public func setProcessNow(_ enabled: Bool) {
        guard !closed else { return }
        interruptedReview = nil
        followUp = nil
        nativeFreshDeferral = nil
        localSpeechSignals = .init()
        if activeNativeFreshUsesLocalSpeech { active?.cancellation.cancel() }
        processNow = enabled
        if enabled {
            foregroundPreview?.permit.cancellation.cancel()
            activeMeasuresFreshTranscriptionCost = false
            if automaticReview?.recoveringQuietTurn == true || automaticReview?.admission == .shortPauseRecovery {
                revokeActive(reason: .explicit)
            }
            if activeKind == .conversationOverlap { active?.cancellation.cancel() }
        }
        if !enabled && !activeExplicitRequest && activeKind?.isFresh != true && activeKind != .conversationOverlap {
            revokeActive(reason: .deferral)
        }
        admit()
    }

    public func setProcessNowFromCommand(_ enabled: Bool) throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        setProcessNow(enabled)
    }

    public func snapshot() -> BackgroundProcessingSnapshot {
        .init(waitingCount: waiters.count, isRunning: isRunning, processNow: processNow,
              isWaitingForQuietMoment: !closed && !waiters.isEmpty &&
                !waiters.contains(where: { mayProcess($0) }), isClosed: closed,
              originalSpoolUnderPressure: originalSpoolUnderPressure,
              activeKind: activeKind ?? (foregroundPreview == nil ? nil : .livePreview),
              waitReason: waitReason, resourceUsage: environment.resourceUsage ?? .unavailable)
    }

    func automaticReviewStatus() -> AutomaticReviewStatus {
        guard !closed else { return .idle }
        if automaticReview != nil, active?.cancellation.isCancelled == false { return .admitted }
        // A request waits for a turn before the caller looks for eligible recordings.
        guard let waiter = waiters.first(where: {
            $0.kind == .localAudioRefinement && !$0.explicitRequest && !$0.cancellation.isCancelled
        }) else { return .idle }
        return .waiting(automaticReviewWaitReason(standalone: waiter.standalone) ?? .admission)
    }

    public func setOriginalSpoolPressure(_ underPressure: Bool) {
        originalSpoolUnderPressure = underPressure
        if underPressure {
            interruptedReview = nil
            nativeFreshDeferral = nil
            localSpeechSignals = .init()
            if activeNativeFreshTurn || foregroundPreview != nil { revokeActive(reason: .spool) }
        }
        if underPressure && activeKind == .localAudioRefinement && !activeExplicitRequest {
            revokeActive(reason: .spool)
        }
        admit()
    }

    /// Terminal close joins the owned observer and all acquired native work. Source owners must
    /// cancel their worker tasks and release permits; a cancellation request is not completion.
    public func close() async {
        if joinedClose { return }
        closeCallers += 1
        cancelAutomaticWork()
        let task = monitor
        await task?.value
        monitor = nil
        await memoryPressure?.close()
        if isRunning {
            await withCheckedContinuation { closing.append($0) }
        }
        closeCallers -= 1
        if closeCallers == 0 { joinedClose = true }
    }

    /// Only the owning service lifecycle may use this after a fully joined startup rollback.
    /// Reopening discards system observations and starts no native observer or worker.
    public func reopenAfterJoinedClose() throws {
        guard closed else { return }
        guard joinedClose, closeCallers == 0, monitor == nil, !isRunning, closing.isEmpty else {
            throw BackgroundProcessingAdmissionError.closeIncomplete
        }
        scheduler = nil
        scheduledWindowStarted = nil
        followUp = nil
        activeUsesScheduledWindow = false
        nextPacedTranscriptionAdmission = 0
        nextOverdueAdmissionUnderLoad = 0
        lastFreshTranscriptionCompletion = nil
        latestAppCPUIsHigh = false
        nextFirstPassAdmissionInHeat = 0
        dictationYieldUntil = 0
        nextFreshOCRAdmission = 0
        savedAudioMayResumeAt = 0
        nativeHold = nil
        nativeFreshDeferral = nil
        localSpeechSignals = .init()
        nextNativeFreshTurn = 0
        dashboardMayResumeAt = 0
        nextConversationOverlapAdmission = 0
        nextLocalRefinementAdmission = 0
        lastShortTimeout = nil
        shortReviewDeferral = nil
        automaticReview = nil
        lastDenialLog = nil
        lastDenialReason = nil
        memoryPressure = nil
        environment = .init(idleSeconds: 0)
        resourcePolicy = ResourceProcessingPolicy()
        fallbackResources = ResourceUsageSeries()
        appliedRefresh = issuedRefresh
        consecutiveSpeech = 0
        consecutiveFreshOCR = 0
        consecutivePreferred = 0
        originalSpoolUnderPressure = false
        joinedClose = false
        closed = false
    }

    /// Terminal admission fence, called before source workers join. `close` subsequently joins
    /// the observer and native permits. This method alone does not establish shutdown completion.
    public func cancelAutomaticWork() {
        closed = true
        interruptedReview = nil
        nativeFreshDeferral = nil
        localSpeechSignals = .init()
        processNow = false
        revokeActive(reason: .shutdown)
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.continuation.resume(throwing: CancellationError()) }
        monitor?.cancel()
        scheduler?.invalidate()
    }

    private var mayProcess: Bool {
        mayProcess(kind: nil, explicitRequest: false)
    }

    private func mayProcess(_ waiter: Waiter) -> Bool {
        mayProcess(kind: waiter.kind, explicitRequest: waiter.explicitRequest, standalone: waiter.standalone)
    }

    private func mayProcess(kind: BackgroundProcessingKind?, explicitRequest: Bool,
                            enforceTranscriptionRest: Bool = true, standalone: NativeMutationFence? = nil,
                            ignoringLiveSpeech: Bool = false) -> Bool {
        guard !closed else { return false }
        if kind == .dashboardRefresh { return explicitRequest && canRefreshDashboard }
        if kind == .localAudioRefinement && !explicitRequest {
            return automaticReviewWaitReason(standalone: standalone) == nil
        }
        guard environment.pressureAllowsProcessing else { return false }
        if !explicitRequest, let kind, Self.sharesDictationModel(kind), monotonicNow() < dictationYieldUntil { return false }
        if environment.heldBackByHeat && !processNow && !explicitRequest && mustWaitForCooling(kind) { return false }
        if kind == .conversationOverlap {
            // Recording alone can exceed the app's soft budget throughout active use.
            // One paced slot still honours host load, measurement, thermal and memory limits.
            return !processNow && monotonicNow() >= max(savedAudioMayResumeAt, nextConversationOverlapAdmission)
                && (resourcePolicy.reason == nil || resourcePolicy.reason == .cpuBudget)
        }
        if processNow || explicitRequest { return true }
        if !ignoringLiveSpeech && kind?.isFirstPass == true && monotonicNow() < savedAudioMayResumeAt { return false }
        // Recording itself can exceed the app-only soft target. First-pass text
        // must still progress; host load, unknown measurements and native pressure
        // continue to block it. Pace OCR by the measured one-minute load.
        let cpuOnly = resourcePolicy.reason == .cpuBudget
        // Let a short live window resume at a safe measured host load without
        // waiting for the background queue's continuous recovery interval.
        if kind == .livePreview, resourcePolicy.reason == .systemBusy,
           let snapshot = environment.resourceUsage, snapshot.isCurrent,
           let cpu = snapshot.systemFiveSecondCPUPercent, cpu < ResourceProcessingPolicy.hostRecoveryCPUPercent {
            return true
        }
        guard resourcePolicy.reason == nil ||
                (cpuOnly && (kind?.isFirstPass == true || kind?.isFresh == true)) else { return false }
        if enforceTranscriptionRest && kind?.isFirstPass == true && isRestingAfterFreshTranscription { return false }
        if kind == .freshOCR && (cpuOnly || environment.heldBackByHeat) && monotonicNow() < nextFreshOCRAdmission { return false }
        if kind?.isFresh == true { return true }
        if let kind, kind.isPacedTranscription {
            return !enforceTranscriptionRest || !pacedRestActive(for: kind)
        }
        return environment.idleSeconds.isFinite && environment.idleSeconds >= 300 &&
            environment.systemAllowsProcessing && (scheduler?.allowsProcessing ?? true)
    }

    private var isInteracting: Bool { environment.idleSeconds.isFinite && environment.idleSeconds < 300 }

    public func isRestingPacedTranscription(_ kind: BackgroundProcessingKind) async -> Bool {
        guard kind.isPacedTranscription, !processNow, !BackgroundProcessingContext.explicitRequest else { return false }
        if pacedRestActive(for: kind) { return true }
        // The single queue owner can otherwise park on a reserved older
        // recording forever. Let it request a fresh turn during an active
        // native hold. An overtaken reservation is still owed after the hold.
        guard monotonicNow() < savedAudioMayResumeAt, let nativeHold else { return false }
        return (try? nativeHold.withJoinedAdmission { true }) == true
    }

    private func pacedRestActive(for kind: BackgroundProcessingKind) -> Bool {
        !quietWindowAvailable && monotonicNow() < nextTranscriptionAdmission(for: kind)
    }

    private var isRestingAfterFreshTranscription: Bool {
        guard isInteracting, resourcePolicy.reason == .cpuBudget,
              let completed = lastFreshTranscriptionCompletion else { return false }
        // Use the latest sample so a completed turn counts even if its CPU load was reported later.
        let rest = latestAppCPUIsHigh ? min(4 * completed.duration, 30) : min(2 * completed.duration, 20)
        return monotonicNow() < completed.endedAt + rest
    }

    private func nextTranscriptionAdmission(for kind: BackgroundProcessingKind) -> TimeInterval {
        if kind == .overdueTranscription && isInteracting && resourcePolicy.reason == .cpuBudget {
            return max(nextPacedTranscriptionAdmission, nextOverdueAdmissionUnderLoad)
        }
        return nextPacedTranscriptionAdmission
    }

    private func recordPacedTranscriptionRest(_ permit: BackgroundProcessingPermit) {
        let now = monotonicNow()
        guard now.isFinite else { return }
        nextPacedTranscriptionAdmission = now + Self.pacedTranscriptionRest
        let elapsed = now - activeSince
        guard activeMeasuresOverdueCost, !processNow, isInteracting, !permit.cancellation.isCancelled,
              elapsed.isFinite, elapsed > 0 else { return }
        // A single busy thread followed by nine times its run time uses about
        // 10% of one core between turns. Keep the existing floor and bound the wait.
        let rest = min(elapsed * 9, Self.maximumOverdueCPURest)
        nextOverdueAdmissionUnderLoad = max(nextOverdueAdmissionUnderLoad, now + rest)
    }

    private var currentResourceSample: ResourceUsageSnapshot? {
        guard let sample = environment.resourceUsage, sample.isCurrent,
              let stamp = sample.sampleUptime, stamp.isFinite,
              (0...ResourceProcessingPolicy.maximumSampleGap).contains(reviewSampleTime() - stamp) else { return nil }
        return sample
    }

    private var reviewHeadroomSample: TimeInterval? {
        guard resourcePolicy.reason == nil, let sample = currentResourceSample,
              sample.oneMinute.sampledSeconds >= 45, sample.oneMinute.coverage >= 0.9,
              let app = sample.oneMinute.cpuPercent, (0..<20).contains(app),
              let host = sample.systemFiveSecondCPUPercent, (0..<50).contains(host) else { return nil }
        return sample.sampleUptime
    }

    private var quietReviewSample: TimeInterval? {
        guard !closed, !processNow, quietWindowAvailable, let started = scheduledWindowStarted,
              (0...15).contains(monotonicNow() - started), !originalSpoolUnderPressure,
              !environment.lowPowerMode, environment.pressureAllowsProcessing, !environment.heldBackByHeat,
              !waiters.contains(where: { $0.kind.isFirstPass || $0.kind.isFresh || $0.explicitRequest }),
              reviewOnMains() else { return nil }
        return reviewHeadroomSample
    }

    private var shortReviewDeferralAge: TimeInterval? {
        guard let deferral = shortReviewDeferral else { return nil }
        let age = reviewSampleTime() - deferral.startedAt
        return (0..<Self.shortReviewRetryInterval).contains(age) ? age : nil
    }

    private func takesPriorityOverShortReviewRecovery(_ waiter: Waiter) -> Bool {
        guard !waiter.cancellation.isCancelled else { return false }
        if waiter.explicitRequest { return true }
        if waiter.kind == .livePreview { return mayProcess(kind: .livePreview, explicitRequest: false) }
        // During a catch-up the first-pass worker keeps an old batch queued
        // throughout its pacing rest. It has no live deadline and gets the
        // slot back after this one turn. New and recent speech still preempt.
        return waiter.kind == .freshTranscription || waiter.kind == .recentTranscription ||
            waiter.kind == .freshOCR || waiter.kind == .conversationOverlap
    }

    private func interruptsActiveShortReviewRecovery(_ waiter: Waiter) -> Bool {
        guard takesPriorityOverShortReviewRecovery(waiter) else { return false }
        guard waiter.kind == .freshOCR, !waiter.explicitRequest else { return true }
        // A recovery often needs longer than the 15 s that just failed.
        // Protect up to 30 s from its start. At the next resource update,
        // return the slot before new frames normally age out of current OCR
        // at 60 s. The shorter continuation already expires within 30 s.
        guard let start = automaticReview?.recoveryStartedAt else { return false }
        return !(0..<(Self.shortReviewRecoveryBudget / 2)).contains(reviewSampleTime() - start)
    }

    private func canRecoverShortReview(deferralAge: TimeInterval, standalone: NativeMutationFence?) -> Bool {
        guard let deferral = shortReviewDeferral else { return false }
        if deferral.usedRecovery {
            guard let standalone, deferral.remainderOwner === standalone,
                  (try? standalone.withAdmission { true }) == true else { return false }
        }
        let budget = deferral.usedRecovery ? Self.shortReviewRecoveryBudget / 2 : Self.shortReviewRecoveryBudget
        return deferralAge <= Self.shortReviewRetryInterval - budget &&
            environment.idleSeconds >= Self.shortReviewRecoveryIdle &&
            reviewOnMains() && reviewHeadroomSample != nil &&
            !waiters.contains(where: takesPriorityOverShortReviewRecovery)
    }

    private var canUseShortReviewRest: Bool {
        guard let followUp, monotonicNow() >= followUp.releasedAt + Self.shortReviewRest,
              let sample = quietReviewSample, sample > followUp.releasedAtContinuous else { return false }
        // Sampler uptime includes sleep. The scheduler's budget clock does not.
        let wall = reviewSampleTime() - followUp.releasedAtContinuous
        return abs(wall - (monotonicNow() - followUp.releasedAt)) < 0.25
    }

    private func automaticReviewWaitReason(standalone: NativeMutationFence?) -> AutomaticReviewWaitReason? {
        if !environment.pressureAllowsProcessing {
            if environment.seriousThermalPressure { return .temperature }
            if environment.memoryUnderPressure { return .memory }
            return .resourcePressure
        }
        guard !processNow else { return nil }
        if environment.heldBackByHeat { return .temperature }
        if originalSpoolUnderPressure { return .captureStorage }
        // The app-only soft CPU budget changes the cooldown, not eligibility.
        switch resourcePolicy.reason {
        case .systemBusy: return .cpuLoad
        case .measurementsUnavailable: return .measurements
        case nil, .cpuBudget: break
        default: return .admission
        }
        guard environment.idleSeconds.isFinite else { return .activityMeasurement }
        let now = monotonicNow()
        if now < savedAudioMayResumeAt || now < dictationYieldUntil { return .liveSpeech }
        if now < nextLocalRefinementAdmission && !canUseShortReviewRest { return .cooldown }
        if environment.idleSeconds < 300 {
            if environment.lowPowerMode { return .lowPowerMode }
            if environment.idleSeconds < 5 { return .activeInput }
            if let age = shortReviewDeferralAge, !canRecoverShortReview(deferralAge: age, standalone: standalone) { return .longerPause }
            return nil
        }
        return quietWindowAvailable ? nil : .macOS
    }

    /// Everything waiting here is durable. Live words and current capture keep their own pace,
    /// and old frames still get their turn if unprocessed originals are filling the disk.
    private func mustWaitForCooling(_ kind: BackgroundProcessingKind?) -> Bool {
        guard let kind else { return !originalSpoolUnderPressure }
        if kind.isFirstPass {
            let working = !environment.idleSeconds.isFinite || environment.idleSeconds < 300
            return working && monotonicNow() < nextFirstPassAdmissionInHeat
        }
        return !kind.isFresh && !(kind == .historicalOCR && originalSpoolUnderPressure)
    }

    private var waitReason: BackgroundProcessingWaitReason? {
        if closed { return .closed }
        if !environment.pressureAllowsProcessing { return .resourcePressure }
        if processNow || activeExplicitRequest { return nil }
        if environment.heldBackByHeat && !waiters.isEmpty && waiters.allSatisfy({ mustWaitForCooling($0.kind) }) {
            return .resourcePressure
        }
        if let reason = resourcePolicy.reason, reason != .cpuBudget { return reason }
        if !waiters.isEmpty && waiters.allSatisfy({ $0.kind.isFirstPass }) &&
            monotonicNow() < savedAudioMayResumeAt { return .audioPacing }
        if !isRunning && isRestingAfterFreshTranscription {
            let pending = waiters.lazy.filter { !$0.cancellation.isCancelled }
            if pending.contains(where: { $0.kind.isFirstPass }) &&
                !pending.contains(where: { mayProcess($0) }) {
                return .audioPacing
            }
        }
        let pacedTranscription = waiters.lazy.filter { $0.kind.isPacedTranscription && !$0.cancellation.isCancelled }
        if !quietWindowAvailable && !waiters.contains(where: { $0.kind.isFresh }) &&
            !pacedTranscription.isEmpty && pacedTranscription.allSatisfy({
                monotonicNow() < nextTranscriptionAdmission(for: $0.kind)
            }) { return .audioPacing }
        if let reason = resourcePolicy.reason {
            func exempt(_ kind: BackgroundProcessingKind) -> Bool {
                kind.isFirstPass || kind.isFresh || kind == .localAudioRefinement
            }
            if reason != .cpuBudget || waiters.contains(where: { !exempt($0.kind) }) { return reason }
            let activeExempt = activeKind.map { exempt($0) } ?? false
            if !activeExempt && waiters.isEmpty { return reason }
        }
        if activeKind == .localAudioRefinement || activeKind?.isFirstPass == true || activeKind?.isFresh == true || waiters.contains(where: { $0.kind.isFresh || $0.kind.isFirstPass }) { return nil }
        if !environment.idleSeconds.isFinite || environment.idleSeconds < 300 { return .activeUse }
        return environment.systemAllowsProcessing ? nil : .systemDeferral
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            if waiter.kind == .freshTranscription && !waiter.explicitRequest && !hasWaitingFreshTranscription {
                nativeFreshDeferral = nil
                if !activeNativeFreshUsesLocalSpeech { localSpeechSignals = .init() }
            }
            waiter.continuation.resume(throwing: CancellationError())
        } else if active?.id == id {
            if activeNativeFreshTurn { active?.cancellation.cancel() }
            else { revokeActive(reason: .caller) }
        }
    }

    private func activate(_ permit: BackgroundProcessingPermit, kind: BackgroundProcessingKind, explicitRequest: Bool,
                          standalone: NativeMutationFence? = nil, nativeFreshTurn: NativeFreshTurn? = nil) {
        active = permit
        activeKind = kind
        activeSince = monotonicNow()
        activeExplicitRequest = explicitRequest
        activeNativeFreshTurn = nativeFreshTurn != nil
        activeNativeFreshUsesLocalSpeech = nativeFreshTurn == .local
        if nativeFreshTurn != nil {
            if nativeFreshTurn == .shared, let deferral = nativeFreshDeferral,
               deferral.lastSignalAt - deferral.routeStartedAt >= Self.nativeFreshDeferralThreshold {
                protectedSpeechSignal = .init(route: deferral.admission, at: deferral.lastSignalAt)
            }
            permit.cancellation.expire(at: reviewSampleTime() + Self.nativeFreshTurnBudget, now: reviewSampleTime)
        }
        if kind == .freshTranscription {
            nativeFreshDeferral = nil
            if !activeNativeFreshUsesLocalSpeech { localSpeechSignals = .init() }
        }
        if kind == .dashboardRefresh {
            permit.cancellation.expire(at: reviewSampleTime() + 60, now: reviewSampleTime)
        }
        activeMeasuresOverdueCost = kind == .overdueTranscription && !explicitRequest && !processNow && isInteracting
        activeMeasuresFreshTranscriptionCost = kind == .freshTranscription && !explicitRequest && !processNow
        beginScheduledWindowIfNeeded(kind: kind, explicitRequest: explicitRequest)
        if kind == .localAudioRefinement || kind.isFirstPass || kind == .livePreview || explicitRequest {
            followUp = nil
        }
        if kind == .localAudioRefinement && !explicitRequest {
            let admission: AutomaticReviewTurn.Admission
            let recoveryDeadline: TimeInterval?
            var recoveryStart: TimeInterval?
            if processNow {
                admission = .processNow
                recoveryDeadline = nil
            } else if environment.idleSeconds >= 300 {
                admission = .quietWindow
                recoveryDeadline = nil
            } else if let deferral = shortReviewDeferral, shortReviewDeferralAge != nil {
                admission = .shortPauseRecovery
                let now = reviewSampleTime()
                let budget = deferral.usedRecovery ? Self.shortReviewRecoveryBudget / 2 : Self.shortReviewRecoveryBudget
                // Consume the remainder before returning any permit. Even an
                // empty selection cannot spend it twice or earn another.
                if !deferral.usedRecovery { recoveryStart = now }
                recoveryDeadline = min(now + budget, deferral.startedAt + Self.shortReviewRetryInterval)
                shortReviewDeferral?.usedRecovery = true
                shortReviewDeferral?.remainderOwner = nil
            } else {
                admission = .shortPause
                recoveryDeadline = nil
            }
            let shortRest = !processNow && activeSince < nextLocalRefinementAdmission
            let recovering = admission == .quietWindow && activeUsesScheduledWindow && !shortRest &&
                interruptedReview.map { $0.servedFresh && (0..<300).contains(reviewSampleTime() - $0.at) } == true &&
                reviewOnMains()
            if !recovering { interruptedReview = nil }
            automaticReview = .init(startedAt: activeSince, admission: admission,
                                    usedShortRest: shortRest, recoveringQuietTurn: recovering,
                                    shortPauseRecoveryDeadline: recoveryDeadline,
                                    recoveryStartedAt: recoveryStart, standalone: standalone)
            if let recoveryDeadline {
                permit.cancellation.expire(at: recoveryDeadline, now: reviewSampleTime)
            } else if recovering {
                let awakeStart = activeSince
                let awakeNow = monotonicNow
                let continuousNow = reviewSampleTime
                let continuousStart = continuousNow()
                // Keep the awake budget and also fence native and SQLite work after sleep,
                // before the resource monitor can take another sample.
                permit.cancellation.expire(at: Self.quietCatchUpBudget) {
                    max(awakeNow() - awakeStart, continuousNow() - continuousStart)
                }
            }
            reviewLog(.started)
        }
    }

    private var reviewDeadlineReached: Bool {
        guard let review = automaticReview else { return false }
        if let deadline = review.shortPauseRecoveryDeadline { return reviewSampleTime() >= deadline }
        if review.recoveringQuietTurn, let cancellation = active?.cancellation {
            return cancellation.isCancelled && cancellation.didExpire
        }
        guard monotonicNow() - review.startedAt >= Self.reviewTurnBudget else { return false }
        return review.admission == .shortPause ||
            waiters.contains { $0.kind == .freshTranscription && !$0.cancellation.isCancelled }
    }

    private var automaticReviewRevocationReason: AutomaticReviewEndReason? {
        if active?.cancellation.isCancelled == true { return .caller }
        if !environment.pressureAllowsProcessing || (environment.heldBackByHeat && !processNow) { return .thermalOrMemory }
        if originalSpoolUnderPressure { return .spool }
        guard let review = automaticReview else { return nil }
        if review.admission == .shortPauseRecovery {
            if reviewDeadlineReached { return .timeout }
            if environment.lowPowerMode || !reviewOnMains() { return .deferral }
            if !environment.idleSeconds.isFinite || environment.idleSeconds < Self.shortReviewRecoveryIdle { return .input }
            if resourcePolicy.reason == .measurementsUnavailable || currentResourceSample == nil { return .measurement }
            if resourcePolicy.reason == .systemBusy { return .systemBusy }
            if waiters.contains(where: { $0.kind == .livePreview && takesPriorityOverShortReviewRecovery($0) }) {
                return .liveSpeech
            }
            if waiters.contains(where: interruptsActiveShortReviewRecovery) { return .deferral }
            return nil
        }
        if review.usedShortRest && (environment.lowPowerMode || !reviewOnMains()) { return .deferral }
        if (review.needsMainsForContext || review.recoveringQuietTurn) && !reviewOnMains() { return .deferral }
        if !processNow || review.admission == .quietWindow {
            if resourcePolicy.reason == .measurementsUnavailable { return .measurement }
            if resourcePolicy.reason == .systemBusy { return .systemBusy }
            let shortPause = review.admission == .shortPause
            let minimumIdle: TimeInterval = shortPause ? 5 : 300
            if !environment.idleSeconds.isFinite || environment.idleSeconds < minimumIdle { return .input }
            // A short pause grants only this turn. Re-evaluating it as a long-idle
            // admission would require a new macOS grant halfway through inference.
            if shortPause ? environment.lowPowerMode : !quietWindowAvailable { return .deferral }
        }
        return reviewDeadlineReached ? .timeout : nil
    }

    private func revokeActive(reason: AutomaticReviewEndReason) {
        foregroundPreview?.permit.cancellation.cancel()
        guard let active else { return }
        let firstReason = active.cancellation.isCancelled
            ? (active.cancellation.didExpire ? .timeout : .caller) : reason
        active.cancellation.cancel()
        recordRevocation(firstReason)
    }

    private func elapsedMilliseconds(since start: TimeInterval) -> Int {
        Int((max(0, monotonicNow() - start) * 1_000).rounded())
    }

    private func recordRevocation(_ reason: AutomaticReviewEndReason) {
        guard let review = automaticReview, !review.revoked else { return }
        if reason == .timeout, review.admission == .quietWindow, activeUsesScheduledWindow,
           !review.usedShortRest, !review.recoveringQuietTurn, !processNow, reviewOnMains(), quietWindowAvailable {
            interruptedReview = .init(at: reviewSampleTime())
        }
        if reason == .timeout { automaticReview?.timedOutAt = reviewSampleTime() }
        automaticReview?.revoked = true
        reviewLog(.revoked(reason: reason, elapsedMs: elapsedMilliseconds(since: review.startedAt)))
    }

    private static func logAutomaticReviewEvent(_ event: AutomaticReviewEvent) {
        switch event {
        case .started:
            Log.info("[Governor] Automatic audio review started", category: .processing)
        case let .released(elapsedMs):
            Log.info("[Governor] Automatic audio review released elapsedMs=\(elapsedMs)", category: .processing)
        case let .revoked(reason, elapsedMs):
            Log.info("[Governor] Automatic audio review revoked reason=\(reason.rawValue) elapsedMs=\(elapsedMs)",
                     category: .processing)
        }
    }

    private var quietWindowAvailable: Bool {
        environment.idleSeconds.isFinite && environment.idleSeconds >= 300 &&
            environment.systemAllowsProcessing && (scheduler?.allowsProcessing ?? true)
    }

    private var scheduledWindowExpired: Bool {
        guard let started = scheduledWindowStarted else { return false }
        return monotonicNow() - started >= Self.scheduledWindowBudget
    }

    private func beginScheduledWindowIfNeeded(kind: BackgroundProcessingKind, explicitRequest: Bool) {
        activeUsesScheduledWindow = scheduler != nil && !kind.isFresh && kind != .conversationOverlap &&
            !explicitRequest && !processNow && quietWindowAvailable
        if activeUsesScheduledWindow && scheduledWindowStarted == nil { scheduledWindowStarted = monotonicNow() }
    }

    private func finishScheduledWindow(deferred: Bool) {
        scheduledWindowStarted = nil
        followUp = nil
        scheduler?.finish(deferred: deferred)
    }

    private func finishExpiredScheduledWindowIfIdle() {
        // Do not repeatedly abort a bounded inference at the budget boundary.
        // Finish the current job, then refuse more admissions on this grant.
        if !isRunning && scheduledWindowExpired { finishScheduledWindow(deferred: false) }
    }

    private func admit(offeringNativeFreshTurn: NativeFreshTurn? = nil) {
        finishExpiredScheduledWindowIfIdle()
        guard !isRunning, !closed, environment.pressureAllowsProcessing else {
            if !isRunning, !closed { logDenialIfDue() }
            return
        }
        let offersNativeFreshTurn = offeringNativeFreshTurn != nil && !waiters.contains {
            $0.kind == .livePreview && !$0.cancellation.isCancelled && mayProcess($0)
        }
        func canAdmit(_ waiter: Waiter) -> Bool {
            mayProcess(waiter) || (offersNativeFreshTurn && waiter.kind == .freshTranscription &&
                !waiter.explicitRequest && !waiter.cancellation.isCancelled)
        }
        // Prioritize speech but force the oldest other work after at most three speech jobs.
        while !waiters.isEmpty {
            let index: Int
            if let explicit = waiters.firstIndex(where: { $0.explicitRequest }) {
                index = explicit
            } else if originalSpoolUnderPressure, mayProcess,
                      let extraction = waiters.firstIndex(where: { $0.kind == .historicalOCR }) {
                index = extraction
            } else if let visible = readyConversationOverlap() {
                index = waiters.firstIndex(where: {
                    $0.kind == .livePreview && mayProcess($0)
                }) ?? visible
            } else if let review = readyLocalReview() {
                index = review
            } else if consecutivePreferred >= 3, let other = waiters.firstIndex(where: {
                !$0.kind.isFresh && $0.kind != .ambientSpeech && $0.kind != .localAudioRefinement &&
                    mayProcess($0)
            }) {
                // Alternating preferred kinds must not reset one another's
                // budget and starve historical OCR or other queued work.
                index = other
            } else if let fresh = waiters.firstIndex(where: {
                $0.kind.isFreshAudio && canAdmit($0)
            }), consecutiveSpeech < 3 || !waiters.contains(where: {
                $0.kind == .freshOCR && mayProcess($0)
            }) {
                index = fresh
            } else if let fresh = waiters.firstIndex(where: { $0.kind == .freshOCR && mayProcess(kind: .freshOCR, explicitRequest: false) }),
                      consecutiveFreshOCR < 3 || !waiters.contains(where: {
                          $0.kind != .freshOCR && canAdmit($0)
                      }) {
                index = fresh
            } else if let paced = waiters.firstIndex(where: {
                $0.kind.isPacedTranscription && mayProcess($0)
            }) {
                index = paced
            } else if !mayProcess {
                logDenialIfDue()
                return
            } else if consecutiveSpeech >= 3, let other = waiters.firstIndex(where: {
                $0.kind != .ambientSpeech && canAdmit($0)
            }) {
                index = other
            } else if consecutiveSpeech < 3, let speech = waiters.firstIndex(where: {
                $0.kind == .ambientSpeech && mayProcess($0)
            }) {
                index = speech
            } else if let eligible = waiters.firstIndex(where: { canAdmit($0) }) {
                index = eligible
            } else {
                logDenialIfDue()
                return
            }
            let waiter = waiters.remove(at: index)
            guard !waiter.cancellation.isCancelled else {
                waiter.continuation.resume(throwing: CancellationError())
                continue
            }
            consecutiveSpeech = waiter.kind == .ambientSpeech || waiter.kind.isFreshAudio ? min(consecutiveSpeech + 1, 3) : 0
            consecutiveFreshOCR = waiter.kind == .freshOCR ? min(consecutiveFreshOCR + 1, 3) : 0
            consecutivePreferred = waiter.kind.isFresh || waiter.kind == .ambientSpeech
                ? min(consecutivePreferred + 1, 3) : 0
            if waiter.kind == .freshOCR { nextFreshOCRAdmission = monotonicNow() + freshOCRPaceSeconds }
            let permit = BackgroundProcessingPermit(id: waiter.id, threadCount: Self.nativeThreads,
                                                    cancellation: waiter.cancellation)
            let nativeFreshTurn = offersNativeFreshTurn && waiter.kind == .freshTranscription &&
                !waiter.explicitRequest && !mayProcess(waiter)
            activate(permit, kind: waiter.kind, explicitRequest: waiter.explicitRequest,
                     standalone: waiter.standalone, nativeFreshTurn: nativeFreshTurn ? offeringNativeFreshTurn : nil)
            waiter.continuation.resume(returning: permit)
            return
        }
    }

    private func readyLocalReview() -> Int? {
        guard let review = waiters.firstIndex(where: {
            $0.kind == .localAudioRefinement && !$0.explicitRequest && mayProcess($0)
        }) else { return nil }
        // Allow up to three ordinary fresh jobs first, but never defer an
        // actual live request to satisfy this fairness rule.
        if waiters.contains(where: {
            ($0.kind == .livePreview || (consecutivePreferred < 3 && $0.kind.isFresh)) &&
                mayProcess($0)
        }) { return nil }
        return review
    }

    private func readyConversationOverlap() -> Int? {
        guard let visible = waiters.firstIndex(where: {
            $0.kind == .conversationOverlap && mayProcess($0)
        }) else { return nil }
        // Yield to up to three ordinary capture jobs, then give the paragraph
        // the next safe turn. Live speech and explicit work stay ahead of it.
        let captureWaiting = waiters.contains(where: {
            ($0.kind.isFirstPass || $0.kind == .freshOCR) && mayProcess($0)
        })
        return !captureWaiting || consecutivePreferred >= 3 ? visible : nil
    }

    /// Log only a real reason, when it changed or the repeat interval has passed.
    static func shouldLogDenial(reason: BackgroundProcessingWaitReason?, lastReason: BackgroundProcessingWaitReason?,
                                lastLogged: TimeInterval?, now: TimeInterval) -> Bool {
        guard reason != nil else { return false }
        guard let lastLogged else { return true }
        return reason != lastReason || now - lastLogged >= denialLogIntervalSeconds
    }

    /// Numbers and enum names only, so a later investigation can see why queued work was refused.
    private func logDenialIfDue() {
        guard !waiters.isEmpty else { return }
        let now = monotonicNow()
        let current = waitReason
        guard Self.shouldLogDenial(reason: current, lastReason: lastDenialReason, lastLogged: lastDenialLog, now: now),
              let current else { return }
        lastDenialLog = now
        lastDenialReason = current
        let reason = String(describing: current)
        let kinds = waiters.map { String(describing: $0.kind) }.joined(separator: ",")
        Log.info("[Governor] Work denied: reason=\(reason) waiting=\(waiters.count) kinds=\(kinds)", category: .processing)
    }

    private func startObservationIfNeeded() async {
        guard observeSystem, monitor == nil else { return }
        scheduler = BackgroundSchedulerBridge()
        scheduler?.start()
        memoryPressure = BackgroundMemoryPressureBridge()
        // Install the task before awaiting the shared sampler, so reentrant
        // callers cannot create duplicate native observers.
        let queue = monitorQueue
        let interval = monitorDelayInterval
        let checkpoint = monitorDelayCheckpoint
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                let delay = BackgroundProcessingMonitorDelay(interval: interval, queue: queue,
                                                            checkpoint: checkpoint)
                do { try await delay.wait() } catch { return }
                guard !Task.isCancelled else { return }
                await self?.refreshEnvironment()
            }
        }
        await refreshEnvironment()
    }

    private func refreshEnvironment() async {
        guard !closed else { return }
        issuedRefresh += 1
        let refresh = issuedRefresh
        let process = ProcessInfo.processInfo
        let sample: ResourceUsageSnapshot
        if let resourceUsage { sample = await resourceUsage.snapshot() }
        else { sample = fallbackResources.poll(at: NativeResourceUsageProbe.uptime, read: NativeResourceUsageProbe.read) }
        // An admission or release may already have applied a later observation
        // during the await. Never revoke active work on a superseded result.
        // A fresh read that actually fails must still reach the pressure check.
        guard !closed, refresh > appliedRefresh else { return }
        appliedRefresh = refresh
        let thermalState = process.thermalState
        let seriousThermalPressure = thermalState == .serious || thermalState == .critical
        let memoryAllowsProcessing = seriousThermalPressure ? nil : memoryPressure?.allowsProcessing
        let pressure = !seriousThermalPressure && memoryAllowsProcessing == true
        updateEnvironment(.init(
            idleSeconds: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!),
            lowPowerMode: process.isLowPowerModeEnabled,
            pressureAllowsProcessing: pressure,
            systemAllowsProcessing: scheduler?.allowsProcessing ?? false,
            resourceUsage: sample,
            heldBackByHeat: ThermalPressure.shared.isHoldingBack,
            seriousThermalPressure: seriousThermalPressure,
            memoryUnderPressure: memoryAllowsProcessing == false))
    }
}

/// One native delay, joined through the source's serial delivery queue. This
/// narrowly avoids the governor monitor's Swift task-sleep wake path; it does
/// not establish the cause of the observed runtime assertion. DispatchTime
/// excludes system sleep, so wake may retain up to the remaining one-second delay.
final class BackgroundProcessingMonitorDelay: @unchecked Sendable {
    enum Checkpoint: Sendable { case armed, eventSelected, cancelHandlerEntered }
    private enum Outcome { case fired, cancelled }

    private let lock = NSLock()
    private let interval: DispatchTimeInterval
    private let queue: DispatchQueue
    private let checkpoint: (@Sendable (Checkpoint) -> Void)?
    private var source: DispatchSourceTimer?
    private var continuation: CheckedContinuation<Void, Never>?
    private var outcome: Outcome?
    private var cancellationRequested = false
    private var started = false
    private var finished = false

    /// The owner supplies one serial queue for all of its monitor delays.
    init(interval: DispatchTimeInterval = .seconds(1), queue: DispatchQueue,
         checkpoint: (@Sendable (Checkpoint) -> Void)? = nil) {
        self.interval = interval
        self.queue = queue
        self.checkpoint = checkpoint
    }

    /// Single use. Even pre-cancellation activates and drains the native source,
    /// so continuation completion always means its callbacks have returned.
    func wait() async throws {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                start(continuation)
            }
        } onCancel: {
            self.cancel()
        }
        // Cancellation may win after the timer selects its fired outcome.
        try Task.checkCancellation()
    }

    private func start(_ continuation: CheckedContinuation<Void, Never>) {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.setEventHandler { self.timerFired() }
        source.setCancelHandler {
            self.checkpoint?(.cancelHandlerEntered)
            // A serial successor cannot run until this native cancel handler
            // has returned. Keep the owner alive until that successor joins it.
            self.queue.async { self.finalize() }
        }
        source.schedule(deadline: .now() + interval, repeating: .never)
        let shouldCancel = lock.withLock {
            precondition(!started, "A monitor delay may only be awaited once")
            started = true
            self.continuation = continuation
            self.source = source
            // Activation and publication are one locked transition. A racing
            // cancellation cannot leave an unactivated source behind.
            source.activate()
            return cancellationRequested
        }
        if shouldCancel { source.cancel() }
        checkpoint?(.armed)
    }

    private func timerFired() {
        let source = lock.withLock { () -> DispatchSourceTimer? in
            guard outcome == nil else { return nil }
            outcome = .fired
            return self.source
        }
        guard let source else { return }
        checkpoint?(.eventSelected)
        source.cancel()
    }

    private func cancel() {
        let source = lock.withLock { () -> DispatchSourceTimer? in
            cancellationRequested = true
            if outcome == nil { outcome = .cancelled }
            return self.source
        }
        source?.cancel()
    }

    private func finalize() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !finished else { return nil }
            finished = true
            let value = self.continuation
            self.continuation = nil
            source = nil
            return value
        }
        continuation?.resume()
    }
}

/// Serial DispatchSource delivery and an awaited cancellation handler join native callbacks.
private final class BackgroundMemoryPressureBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let source: DispatchSourceMemoryPressure
    private var normal = true
    private var stopping = false
    private var stopped = false
    private var closers: [CheckedContinuation<Void, Never>] = []

    init() {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                         queue: DispatchQueue(label: "com.retrace.processing-memory", qos: .utility))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let isNormal = self.source.data.contains(.normal)
            self.lock.withLock { self.normal = isNormal }
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            let pending = self.lock.withLock {
                self.stopped = true
                let value = self.closers
                self.closers.removeAll()
                return value
            }
            pending.forEach { $0.resume() }
        }
        source.resume()
    }

    var allowsProcessing: Bool { lock.withLock { normal && !stopping } }

    func close() async {
        await withCheckedContinuation { continuation in
            var shouldCancel = false
            let alreadyStopped = lock.withLock {
                if stopped { return true }
                closers.append(continuation)
                if !stopping { stopping = true; shouldCancel = true }
                return false
            }
            if alreadyStopped { continuation.resume() }
            if shouldCancel { source.cancel() }
        }
    }
}

/// The scheduler callback is synchronous and stores only its completion. No callback launches
/// detached work. Invalidation synchronizes with callbacks and discharges pending completion.
private final class BackgroundSchedulerBridge: BackgroundActivityScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private let scheduler = NSBackgroundActivityScheduler(identifier: "com.retrace.automatic-processing")
    private var completion: NSBackgroundActivityScheduler.CompletionHandler?
    private var stopped = false

    func start() {
        scheduler.interval = 30
        scheduler.tolerance = 10
        scheduler.repeats = true
        scheduler.qualityOfService = .background
        scheduler.schedule { [weak self] completion in
            guard let self else { completion(.deferred); return }
            let rejected = self.lock.withLock {
                if self.stopped { return true }
                self.completion = completion
                return false
            }
            if rejected { completion(.deferred) }
        }
    }

    var allowsProcessing: Bool {
        lock.withLock { !stopped && completion != nil && !scheduler.shouldDefer }
    }

    func finish(deferred: Bool) {
        let callback = lock.withLock {
            let value = completion
            completion = nil
            return value
        }
        callback?(deferred ? .deferred : .finished)
    }

    func invalidate() {
        lock.withLock { stopped = true }
        scheduler.invalidate()
        finish(deferred: true)
    }
}
