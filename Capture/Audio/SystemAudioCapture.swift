import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import Shared

/// System audio capture (Pipeline B)
/// Uses ScreenCaptureKit to capture system audio output
/// PRIVACY: Automatically muted during meetings unless user has consented
public actor SystemAudioCapture: NSObject {

    nonisolated let losses = AudioCaptureLossLog(stage: .sourceQueue)
    private var stream: SCStream?
    private var streamOutput: SystemAudioStreamOutput?
    private var sourceID: UUID?
    private var filterDisplay: CGDirectDisplayID?
    private var filterPIDs = Set<pid_t>()
    private var activeFence: NativeMutationFence?
    private var nativeID: UUID?
    private var inventory: SystemAudioInventoryObservation?
    private var updates: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retrySeconds = 1
    private var subscriptionID: UUID?
    private var status: AudioSourceRuntimeState = .paused
    private var isMuted = false
    private let privacy: SystemAudioPrivacyGate?
    private let muteState = SystemAudioMuteState()
    private let sampleHandlerQueue = DispatchQueue(
        label: SystemAudioCaptureConcurrencyPolicy.sampleHandlerQueueLabel, qos: .userInitiated)
    private var audioContinuation: AsyncStream<CapturedAudio>.Continuation?
    private var _audioStream: AsyncStream<CapturedAudio>?
    private var config: AudioCaptureConfig

    public init(config: AudioCaptureConfig, systemAudioPrivacy: SystemAudioPrivacyGate? = nil) {
        self.config = config
        self.privacy = systemAudioPrivacy
        super.init()
    }

    public func startCapture(config current: AudioCaptureConfig? = nil) async throws {
        guard sourceID == nil else { return }
        guard let privacy else { throw AudioCaptureError.systemAudioNotAvailable }
        if let current { config = current }
        let generation = UUID()
        sourceID = generation
        losses.reset()
        let stream = AudioStreamBufferingPolicy.makeStream(limit: AudioStreamBufferingPolicy.sourceSampleLimit)
        _audioStream = stream.stream
        audioContinuation = stream.continuation
        muteState.set(isMuted)
        let (id, events) = privacy.observe()
        subscriptionID = id
        // One refresh owner. It drains coalesced changes in order, leaving the
        // microphone and the combined recording consumer free to start at once.
        status = .unavailable
        updates = Task { [weak self] in
            await self?.refresh(generation)
            for await _ in events {
                guard !Task.isCancelled else { return }
                await self?.refresh(generation)
            }
        }
    }

    private func refresh(_ generation: UUID) async {
        guard sourceID == generation else { return }
        guard let privacy, let policy = privacy.snapshot() else {
            status = .blockedByPolicy
            await discardNative()
            return
        }
        var inventoryVerified = false
        do {
            if inventory == nil { inventory = try SystemAudioInventoryObservation(gate: privacy) }
            guard let inventory else { throw AudioCaptureError.systemAudioNotAvailable }
            let clientIDs = try SystemAudioClients.processes()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard sourceID == generation else { return }
            try policy.fence.withAdmission {}
            guard let display = content.displays.first else { throw AudioCaptureError.systemAudioNotAvailable }
            let identities = content.applications.map {
                SystemAudioProcessIdentity.resolve(pid: $0.processID, advertised: $0.bundleIdentifier)
            }
            let effective = policy.meetingAudioConsent.map { self.config.withMeetingAudioConsent($0) } ?? self.config
            let selection = policy.policy.resolved(for: effective)?.selection(apps: identities)
            let clients = try SystemAudioClients.clients(clientIDs)
            // Starting/stopping playback in a positively identified, natively
            // isolated app must not interrupt its first or final syllable.
            let uncertain = clients.filter { selection?.covers($0.identity) != true }
            try inventory.watchProcesses(uncertain.map(\.object))
            // A helper may start producing sound between the first read and
            // listener registration. Take its activity observation after arming.
            let uncertainClients = try SystemAudioClients.clients(uncertain.map(\.object))
            guard let permitted = selection?.allowedPIDs, !uncertainClients.contains(where: \.isPlaying) else {
                status = .blockedByPolicy
                await discardNative()
                return
            }
            try policy.fence.withAdmission {}
            inventoryVerified = true
            if let streamOutput, filterPIDs == permitted, filterDisplay == display.displayID {
                if activeFence !== policy.fence {
                    // Discard delayed buffers captured while inventory was unknown.
                    streamOutput.admit(policy.fence, since: AudioCaptureClock.nowNanos(), reason: policy.boundary)
                }
                activeFence = policy.fence
                resetRetry()
                status = .running
                return
            }
            await discardNative()
            guard sourceID == generation, let continuation = audioContinuation else { return }
            try policy.fence.withAdmission {}
            // This stream delivers audio only and already drops our own sound.
            // Keep all current and future Retrace windows (including captions)
            // outside its compositor filter too. With the including-apps
            // initializer, excepting a window of an omitted app would add it.
            let apps = content.applications.filter { permitted.contains($0.processID) && $0.processID != getpid() }
            let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
            let native = UUID()
            let output = SystemAudioStreamOutput(continuation: continuation, formatConverter: AudioFormatConverter(),
                muteState: muteState, recordingGeneration: generation, admission: policy.fence, losses: losses) { [weak self] in
                    Task { await self?.failedNative(native) }
                }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            self.nativeID = native
            self.stream = stream
            self.streamOutput = output
            activeFence = policy.fence
            filterPIDs = permitted
            filterDisplay = display.displayID
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: sampleHandlerQueue)
            try await stream.startCapture()
            // A concurrent stop or native error owns cleanup of the superseded ID.
            guard nativeID == native, sourceID == generation else { return }
            try policy.fence.withAdmission {}
            resetRetry()
            status = .running
        } catch is CancellationError {
            // The new inventory/policy will reconcile; stale output is already fenced.
        } catch {
            guard sourceID == generation else { return }
            if !CGPreflightScreenCaptureAccess() { status = .permissionDenied }
            else { status = inventoryVerified ? .failed : .blockedByPolicy }
            await discardNative()
            scheduleRetry(generation)
        }
    }

    private func failedNative(_ native: UUID) async {
        guard nativeID == native, let generation = sourceID else { return }
        status = .failed
        await discardNative()
        scheduleRetry(generation)
    }

    private func scheduleRetry(_ generation: UUID) {
        guard sourceID == generation, let subscriptionID, retry == nil else { return }
        let delay = retrySeconds
        retrySeconds = min(30, delay * 2)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.retryNative(generation, subscription: subscriptionID)
        }
    }

    private func retryNative(_ generation: UUID, subscription: UUID) {
        guard sourceID == generation, subscriptionID == subscription else { return }
        retry = nil
        // All native starts use the same serial inventory read and fresh filter proof.
        privacy?.requestRefresh(for: subscription)
    }

    private func resetRetry() {
        retry?.cancel()
        retry = nil
        retrySeconds = 1
    }

    private func discardNative() async {
        let old = stream
        streamOutput?.discard()
        stream = nil
        streamOutput = nil
        nativeID = nil
        activeFence = nil
        filterDisplay = nil
        filterPIDs.removeAll()
        if let old { try? await old.stopCapture() }
    }

    public func runtimeState() -> AudioSourceRuntimeState {
        if status == .running {
            guard let activeFence, (try? activeFence.withAdmission { true }) == true else { return .blockedByPolicy }
            return isMuted ? .mutedForMeeting : .running
        }
        return status
    }

    public func stopCapture() async throws {
        sourceID = nil
        let previousRetry = retry
        resetRetry()
        await previousRetry?.value
        if let subscriptionID { privacy?.stopObserving(subscriptionID) }
        subscriptionID = nil
        inventory?.stop()
        inventory = nil
        let previousUpdates = updates
        updates = nil
        previousUpdates?.cancel()
        await previousUpdates?.value
        let native = stream
        defer {
            streamOutput?.finish()
            streamOutput = nil
            stream = nil
            activeFence = nil
            nativeID = nil
            filterDisplay = nil
            filterPIDs.removeAll()
            status = .paused
            audioContinuation?.finish()
            audioContinuation = nil
            _audioStream = nil
        }
        if let native { try await native.stopCapture() }
    }

    /// Get audio stream
    public var audioStream: AsyncStream<CapturedAudio> {
        get async {
            if let stream = _audioStream {
                return stream
            }

            let (stream, continuation) = AudioStreamBufferingPolicy.makeStream(
                limit: AudioStreamBufferingPolicy.sourceSampleLimit
            )
            self._audioStream = stream
            self.audioContinuation = continuation
            return stream
        }
    }

    // MARK: - Muting Control

    /// Set mute state (for privacy during meetings)
    public func setMuted(_ muted: Bool) {
        self.isMuted = muted
        if let streamOutput {
            streamOutput.setMuted(muted)
        } else {
            muteState.set(muted)
        }
    }

    /// Get current mute state
    public func getMuted() -> Bool {
        return isMuted
    }

    // MARK: - Configuration

    /// Update configuration
    public func updateConfig(_ newConfig: AudioCaptureConfig) async throws {
        let wasRunning = sourceID != nil

        if wasRunning {
            try await stopCapture()
        }

        self.config = newConfig

        if wasRunning {
            try await startCapture()
        }
    }
}

// MARK: - Stream Output Handler

/// Handles audio samples from SCStream
final class SystemAudioStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let packets: ClockedAudioPacketConverter
    private let muteState: SystemAudioMuteState
    private let stateLock = NSLock()
    private var isFinished = false
    private var allowedSince: UInt64?
    private let stopped: @Sendable () -> Void

    init(continuation: AsyncStream<CapturedAudio>.Continuation, formatConverter: AudioFormatConverter,
         muteState: SystemAudioMuteState, recordingGeneration: UUID = UUID(), admission: NativeMutationFence? = nil,
         losses: AudioCaptureLossLog? = nil, stopped: @escaping @Sendable () -> Void = {}) {
        packets = ClockedAudioPacketConverter(source: .system, generation: recordingGeneration,
            converter: formatConverter, continuation: continuation, losses: losses)
        self.muteState = muteState
        self.stopped = stopped
        packets.publicationFence = admission
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard outputType == .audio else { return }
        let arrival = AudioCaptureClock.nowNanos()
        let wall = Date()
        let host = AudioHostObservation.sample(sampleBuffer, clock: stream.synchronizationClock, callback: arrival)
        receive(sampleBuffer, receivedAt: wall, host: host)
    }

    func receive(_ sampleBuffer: CMSampleBuffer, receivedAt: Date, host: AudioHostObservation? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isFinished, !muteState.get() else { return }
        if let fence = packets.publicationFence, (try? fence.withAdmission { true }) != true { return }
        if let since = allowedSince {
            guard let host, let sample = host.sampleNanos, sample >= since,
                  sample - since >= host.uncertainty else { return }
            allowedSince = nil
        }
        packets.receive(sampleBuffer, receivedAt: receivedAt, host: host)
    }

    func admit(_ fence: NativeMutationFence, since: UInt64, reason: AudioCaptureBoundary = .policyChanged) {
        stateLock.lock()
        defer { stateLock.unlock() }
        packets.discard(after: reason)
        packets.publicationFence = fence
        allowedSince = since
    }

    func discard() {
        stateLock.lock()
        defer { stateLock.unlock() }
        isFinished = true
        packets.discard()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        discard()
        stopped()
    }

    func setMuted(_ muted: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        muteState.set(muted)
        if muted { packets.discard() }
    }

    func finish() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isFinished else { return }
        isFinished = true
        if muteState.get() { packets.discard() } else { packets.finish() }
    }
}

enum SystemAudioCaptureConcurrencyPolicy {
    static let sampleHandlerQueueLabel = "io.retrace.system-audio-capture"
    static let usesPerSampleTasks = false
}

final class SystemAudioMuteState: @unchecked Sendable {
    private let lock = NSLock()
    private var muted = false

    func set(_ muted: Bool) {
        lock.lock()
        self.muted = muted
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return muted
    }
}
