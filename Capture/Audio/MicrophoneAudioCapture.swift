import Foundation
import AVFoundation
import CoreMedia
import CoreAudio
import Shared

/// Microphone audio capture (Pipeline A)
/// Uses AVCaptureSession for shared mic access — does NOT block other apps from using the mic
public actor MicrophoneAudioCapture {

    nonisolated let losses = AudioCaptureLossLog(stage: .sourceQueue)
    private let hardware: any MicrophoneCaptureHardware
    private let preferredInputUID: @Sendable () -> String?
    private var delegate: MicAudioDelegate?
    private var selectedInput: MicrophoneInputDevice?
    private var selectedRouteInSession = false
    private var isRunning = false
    private var generation: UUID?
    private var starting: Task<Void, Error>?
    private var routing: Task<Void, Never>?
    private var stopping: (id: UUID, task: Task<Void, Never>)?
    private var observation: (any MicrophoneInputObservation)?
    private var stopRevision: UInt64 = 0
    private var audioContinuation: AsyncStream<CapturedAudio>.Continuation?
    private var _audioStream: AsyncStream<CapturedAudio>?
    private var config: AudioCaptureConfig

    public init(config: AudioCaptureConfig) {
        self.config = config
        self.hardware = NativeMicrophoneCaptureHardware()
        self.preferredInputUID = { MicrophoneInputPreference.selectedUID }
    }

    init(config: AudioCaptureConfig, hardware: any MicrophoneCaptureHardware,
         preferredInputUID: @escaping @Sendable () -> String? = { nil }) {
        self.config = config
        self.hardware = hardware
        self.preferredInputUID = preferredInputUID
    }

    // MARK: - Permission

    /// Check microphone permission
    public func hasPermission() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        default:
            return false
        }
    }

    /// Request microphone permission
    public func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    // MARK: - Lifecycle

    /// Passive native connection state. A running session can have no selected
    /// input while waiting for a device event; that is unavailable, not running.
    public func runtimeState() -> AudioSourceRuntimeState {
        guard generation != nil else { return .paused }
        return isRunning && selectedInput != nil ? .running : .unavailable
    }

    /// Start one source stream. Concurrent starts share native startup; device
    /// changes replace only the input/delegate while this stream stays open.
    public func startCapture() async throws {
        let requestedAtStopRevision = stopRevision
        while let stop = stopping {
            await stop.task.value
            if stopping?.id == stop.id { stopping = nil }
        }
        try Task.checkCancellation()
        guard stopRevision == requestedAtStopRevision else { throw CancellationError() }
        if let starting { try await starting.value; return }
        guard generation == nil else { return }
        _ = await audioStream
        let id = UUID()
        generation = id
        let task = Task { try await self.beginCapture(generation: id) }
        starting = task
        do {
            try await withTaskCancellationHandler {
                try await task.value
                try Task.checkCancellation()
            } onCancel: { task.cancel() }
            if generation == id { starting = nil }
        } catch {
            // A superseded start cannot tear down a replacement recording.
            if generation == id { await stopCapture() }
            throw error
        }
    }

    private func beginCapture(generation id: UUID) async throws {
        selectedRouteInSession = false
        losses.reset()
        let observation = try await hardware.observeInputChanges()
        do { try checkGeneration(id) }
        catch { await observation.stop(); throw error }
        self.observation = observation
        do {
            try await selectInput(generation: id, reconnect: false, requireDefault: true)
            try await startNativeInputIfNeeded(generation: id)
        } catch {
            try checkGeneration(id)
            guard preferredInputUID() != nil else { throw error }
            Log.warning("[MicrophoneAudioCapture] Preferred input could not start; waiting for a device change", category: .capture)
        }
        try checkGeneration(id)
        let events = observation.events
        routing = Task { [weak self] in
            for await _ in events.stream {
                guard !Task.isCancelled else { break }
                await self?.refreshInput(generation: id, reconnect: events.takeReconnectRequest())
            }
        }
    }

    private func startNativeInputIfNeeded(generation id: UUID) async throws {
        try checkGeneration(id)
        // A saved microphone can be absent on launch. Keep its stream and
        // observer alive without opening some other input or an empty session.
        guard selectedInput != nil else { return }
        let runningBefore = await hardware.isRunning()
        try checkGeneration(id)
        if runningBefore { isRunning = true; return }
        isRunning = false
        await hardware.startRunning()
        try checkGeneration(id)
        let running = await hardware.isRunning()
        try checkGeneration(id)
        guard running else {
            await detachCurrentInput()
            try checkGeneration(id)
            throw AudioCaptureError.captureSessionFailed("Microphone capture session did not start")
        }
        isRunning = true
        Log.info("[MicrophoneAudioCapture] Microphone session running", category: .capture)
    }

    private func checkGeneration(_ id: UUID) throws {
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
    }

    private func refreshInput(generation id: UUID, reconnect: Bool) async {
        do {
            try await selectInput(generation: id, reconnect: reconnect, requireDefault: false)
            try await startNativeInputIfNeeded(generation: id)
        }
        catch is CancellationError { /* Stop owns final session teardown. */ }
        catch {
            Log.warning("[MicrophoneAudioCapture] Input unavailable; waiting for a device change", category: .capture)
        }
    }

    private func selectInput(generation id: UUID, reconnect: Bool, requireDefault: Bool) async throws {
        try checkGeneration(id)
        let preferredUID = preferredInputUID()
        let input: MicrophoneInputDevice?
        do {
            if let preferredUID { input = await hardware.input(uid: preferredUID) }
            else { input = try await hardware.defaultInput() }
        }
        catch {
            try checkGeneration(id)
            await detachCurrentInput()
            try checkGeneration(id)
            throw error
        }
        try checkGeneration(id)
        guard preferredUID == preferredInputUID() else { return }
        if let input, selectedInput?.uid == input.uid, !reconnect { return }

        await detachCurrentInput()
        try checkGeneration(id)
        guard preferredUID == preferredInputUID() else { return }
        guard let input else {
            Log.warning("[MicrophoneAudioCapture] Input unavailable; waiting for a device change", category: .capture)
            if preferredUID == nil, requireDefault { throw AudioCaptureError.invalidConfiguration("No audio input device available") }
            return
        }
        guard let continuation = audioContinuation else { throw CancellationError() }
        let next = MicAudioDelegate(continuation: continuation, formatConverter: AudioFormatConverter(),
            recordingGeneration: id, losses: losses, initialBoundary: selectedRouteInSession ? .routeChanged : .started)
        observation?.events.setInputUID(input.uid)
        delegate = next
        do {
            try await hardware.attach(input, delegate: next)
            try checkGeneration(id)
            guard preferredUID == preferredInputUID() else { await detachCurrentInput(); return }
            selectedInput = input
            selectedRouteInSession = true
            Log.info("[MicrophoneAudioCapture] Microphone input connected", category: .capture)
        } catch {
            next.stopAcceptingSamples()
            await detachCurrentInput()
            try checkGeneration(id)
            throw error
        }
    }

    private func detachCurrentInput() async {
        let previous = delegate
        previous?.closeRouteAdmission()
        selectedInput = nil
        observation?.events.setInputUID(nil)
        // Keep the delegate reachable so stop can revoke it while the queue drains.
        await hardware.detach()
        previous?.finish()
        await previous?.joinRoutePublications()
        delegate = nil
    }

    /// Revoke callback admission before any await, then join startup, observation,
    /// routing and native callbacks before the final stream termination.
    public func stopCapture() async {
        stopRevision &+= 1
        generation = nil
        isRunning = false
        delegate?.stopAcceptingSamples()
        observation?.events.finish()
        if let stopping { await stopping.task.value; return }
        let start = starting
        let route = routing
        let observed = observation
        starting = nil
        routing = nil
        observation = nil
        start?.cancel()
        route?.cancel()
        let id = UUID()
        let task = Task {
            await observed?.stop()
            _ = try? await start?.value
            await route?.value
            await self.finishStoppingCapture(stopID: id)
        }
        stopping = (id, task)
        await task.value
        if stopping?.id == id { stopping = nil }
    }

    private func finishStoppingCapture(stopID: UUID) async {
        await hardware.stopRunning()
        delegate?.finish()
        await delegate?.joinRoutePublications()
        audioContinuation?.finish()
        audioContinuation = nil
        _audioStream = nil
        delegate = nil
        selectedInput = nil
        // Retire ownership before this task completes: a waiting restart must
        // never inherit a completed stop tuple that could absorb its next pause.
        if stopping?.id == stopID { stopping = nil }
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

    /// Update configuration
    public func updateConfig(_ newConfig: AudioCaptureConfig) async throws {
        let wasRunning = generation != nil
        let expectedStopRevision = stopRevision &+ 1

        if wasRunning {
            await stopCapture()
        }

        self.config = newConfig

        if wasRunning {
            guard stopRevision == expectedStopRevision else { return }
            try await startCapture()
        }
    }

}

// MARK: - AVCaptureAudioDataOutput Delegate

final class MicAudioDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let routeAdmission: NativeMutationFence
    private let packets: ClockedAudioPacketConverter
    private let stateLock = NSLock()
    private var isFinished = false
    private var acceptsSamples = true
    // Bound before installing the native delegate; the hardware owns the session.
    weak var clockSession: AVCaptureSession?

    init(continuation: AsyncStream<CapturedAudio>.Continuation, formatConverter: AudioFormatConverter,
         recordingGeneration: UUID = UUID(), losses: AudioCaptureLossLog? = nil,
         initialBoundary: AudioCaptureBoundary = .started) {
        let routeAdmission = NativeMutationFence()
        self.routeAdmission = routeAdmission
        packets = ClockedAudioPacketConverter(source: .microphone, generation: recordingGeneration,
            converter: formatConverter, continuation: continuation, losses: losses,
            microphoneRouteAdmission: routeAdmission)
        packets.discard(after: initialBoundary)
        super.init()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let arrival = AudioCaptureClock.nowNanos()
        let wall = Date()
        let host = AudioHostObservation.sample(sampleBuffer, clock: clockSession?.synchronizationClock, callback: arrival)
        receive(sampleBuffer, receivedAt: wall, host: host)
    }

    func receive(_ sampleBuffer: CMSampleBuffer, receivedAt: Date, host: AudioHostObservation? = nil) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isFinished, acceptsSamples else { return }
        packets.receive(sampleBuffer, receivedAt: receivedAt, host: host)
    }

    func closeRouteAdmission() { routeAdmission.closeAdmission() }

    /// The owner closes admission before native teardown and joins outside the sample lock.
    func joinRoutePublications() async {
        let fence = routeAdmission
        guard fence.hasJoinedOperations else { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                fence.invalidate()
                continuation.resume()
            }
        }
    }

    func stopAcceptingSamples() {
        closeRouteAdmission()
        stateLock.lock()
        acceptsSamples = false
        stateLock.unlock()
    }

    func finish() {
        closeRouteAdmission()
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isFinished else { return }
        isFinished = true
        packets.finish()
    }
}

// MARK: - Voice Processing Validation (legacy compatibility)

extension MicrophoneAudioCapture {

    /// Voice Processing is no longer used — always returns false
    public func isVoiceProcessingEnabled() -> Bool {
        return false
    }

    /// Get current audio format information
    public func getInputFormat() -> (sampleRate: Double, channels: Int) {
        guard let input = selectedInput else { return (0, 0) }
        return (input.sampleRate, input.channels)
    }
}
