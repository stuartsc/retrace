import AVFoundation
import App
import Combine
import Database
import Foundation
import Shared
import Storage

/// Identity includes the recording and range, since refinement can replace a row's audio.
struct TranscriptAudioRequest: Equatable, Sendable {
    let id: Int64
    let start: Date
    let end: Date
    let source: AudioSource
    let audioPath: String?
    let batchAudioPath: String?
    let requiresVerifiedExcerpt: Bool
    let excerpt: WindowedExcerptAudioSelection?

    init(transcription: AudioTranscription) {
        id = transcription.id
        start = transcription.startTime
        end = transcription.endTime
        source = transcription.source
        audioPath = transcription.audioPath
        batchAudioPath = transcription.batchAudioPath
        requiresVerifiedExcerpt = AudioPreparationMetadata.isWindowedExcerpt(transcription.qualityFlags) ||
            AudioPreparationMetadata.isLocalConfirmedWording(transcription.qualityFlags)
        excerpt = requiresVerifiedExcerpt ? WindowedExcerptAudioSelection(transcription) : nil
    }

    var needsVerifiedRecording: Bool {
        [audioPath, batchAudioPath].compactMap { $0 }.contains { path in
            if AudioRecoveryPath.isRecording(path) { return true }
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return UUID(uuidString: name) != nil
        }
    }

    var hasAudioPath: Bool { [audioPath, batchAudioPath].contains { !($0 ?? "").isEmpty } }
}

struct TranscriptAudioClip: Sendable {
    let url: URL
    let asset: AVURLAsset
    let startTime: TimeInterval
    let endTime: TimeInterval
}

enum TranscriptAudioError: Error {
    case unavailable, timingUnavailable, unreadable, unverifiedExcerpt, excerptReveal

    var message: String {
        switch self {
        case .unavailable: return "Audio file unavailable"
        case .timingUnavailable: return "Audio timing unavailable"
        case .unreadable: return "Unable to play this recording"
        case .unverifiedExcerpt: return "The original recording for this excerpt could not be verified."
        case .excerptReveal: return "The original recording must be verified before revealing it in Finder."
        }
    }
}

enum TranscriptAudioFileResolver {
    /// Finder can reveal an existing recording even when its codec or timing is unusable.
    static func resolveURL(request: TranscriptAudioRequest, storageRoot: URL) async throws -> URL {
        guard !request.requiresVerifiedExcerpt else { throw TranscriptAudioError.excerptReveal }
        for path in [request.audioPath, request.batchAudioPath].compactMap({ $0 }) {
            try Task.checkCancellation()
            if let url = try? validatedURL(path: path, storageRoot: storageRoot) { return url }
        }
        throw TranscriptAudioError.unavailable
    }

    /// Nonisolated async work: file checks, symlink resolution and asset loading stay off main.
    static func resolve(request: TranscriptAudioRequest, storageRoot: URL) async throws -> TranscriptAudioClip {
        guard !request.requiresVerifiedExcerpt else { throw TranscriptAudioError.unverifiedExcerpt }
        var lastError = TranscriptAudioError.unavailable
        var visited = Set<String>()
        for path in [request.audioPath, request.batchAudioPath].compactMap({ $0 }) where visited.insert(path).inserted {
            try Task.checkCancellation()
            do {
                let url = try validatedURL(path: path, storageRoot: storageRoot)
                // AudioSegmentWriter encodes the absolute recording start in milliseconds in
                // both batch_* and legacy sentence_* filenames. Row times are absolute too.
                let parts = URL(fileURLWithPath: path).lastPathComponent.split(separator: "_")
                guard parts.count >= 3, ["batch", "sentence"].contains(String(parts[0])),
                      let milliseconds = Int64(parts[1]), milliseconds > 0 else {
                    throw TranscriptAudioError.timingUnavailable
                }
                let origin = Double(milliseconds) / 1_000
                let start = request.start.timeIntervalSince1970 - origin
                let end = request.end.timeIntervalSince1970 - origin
                guard start.isFinite, end.isFinite, start >= -0.002, end > max(0, start) else {
                    throw TranscriptAudioError.timingUnavailable
                }
                if AudioRecoveryPath.isRecording(path) {
                    _ = try AudioFileDecoder.decodeToPCM(fileURL: url)
                }
                let asset = AVURLAsset(url: url)
                let (duration, playable) = try await asset.load(.duration, .isPlayable)
                try Task.checkCancellation()
                guard playable, duration.seconds.isFinite, duration.seconds > 0 else {
                    throw TranscriptAudioError.unreadable
                }
                let clampedEnd = min(end, duration.seconds)
                guard clampedEnd > max(0, start) else { throw TranscriptAudioError.timingUnavailable }
                return TranscriptAudioClip(url: url, asset: asset, startTime: max(0, start), endTime: clampedEnd)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TranscriptAudioError {
                lastError = error
            } catch {
                lastError = .unreadable
            }
        }
        throw lastError
    }

    static func validatedURL(path: String, storageRoot: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, components.first == "audio",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw TranscriptAudioError.unavailable
        }
        let root = storageRoot.resolvingSymlinksInPath().standardizedFileURL
        let audioRoot = root.appendingPathComponent("audio", isDirectory: true)
        let named = root.appendingPathComponent(path).standardizedFileURL
        let url = named.resolvingSymlinksInPath().standardizedFileURL
        let namesWaveFile = named.pathExtension.lowercased() == "wav" || url.pathExtension.lowercased() == "wav"
        guard !namesWaveFile || (AudioRecoveryPath.isRecording(path) && url == named),
              url.path.hasPrefix(audioRoot.path + "/"),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw TranscriptAudioError.unavailable
        }
        return url
    }
}

struct VerifiedTranscriptAudio: Sendable {
    let bytes: Data
    let publication: TranscriptPublicationGuard
}

/// A privacy notification can arrive on the database writer. Stop native sound
/// synchronously there, even when the main actor is busy updating the interface.
private final class ExcerptAudioOutput: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let player: AVAudioPlayer
    private let lock = NSLock()
    private var revoked = false
    private let completed: @Sendable (Bool) -> Void

    init(bytes: Data, fileType: AVFileType, muted: Bool, completed: @escaping @Sendable (Bool) -> Void) throws {
        self.completed = completed
        player = try AVAudioPlayer(data: bytes, fileTypeHint: fileType.rawValue)
        super.init()
        if muted { player.volume = 0 }
        player.delegate = self
        guard player.prepareToPlay() else { throw TranscriptAudioError.unreadable }
    }

    func play() -> Bool { lock.withLock { !revoked && player.play() } }
    func pause() { lock.withLock { player.pause() } }
    func revoke() {
        lock.withLock {
            revoked = true
            player.stop()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { completed(flag) }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { completed(false) }
}

/// One player per transcript panel. Every async completion belongs to an exact selection generation.
@MainActor
final class TranscriptPlaybackSuppression {
    private let gate: RetracePlaybackGate
    private var lease: UUID?

    init(gate: RetracePlaybackGate = .shared) { self.gate = gate }
    func begin(isMuted: Bool) {
        guard !isMuted, lease == nil else { return }
        lease = gate.acquire()
    }
    func end() {
        if let lease { gate.release(lease) }
        lease = nil
    }
    deinit { if let lease { gate.release(lease) } }
}

@MainActor
final class TranscriptAudioPlayback: ObservableObject {
    enum Surface { case live, timeline }
    enum Phase { case idle, loading, playing, paused, failed }
    struct State {
        var phase: Phase = .idle
        var request: TranscriptAudioRequest?
        var message: String?
    }
    enum Outcome: String, Encodable {
        case requested, started, paused, resumed, completed, failed, cancelled, closed, selectionChanged
    }
    struct Event: Encodable {
        let outcome: Outcome
        let source: String
        // Categorical metadata only: never transcript text, file paths, IDs or recording times.
        var metadata: String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) }
    }

    @Published private(set) var state = State()
    private(set) var player: AVPlayer?
    private var excerptOutput: ExcerptAudioOutput?
    var excerptPlayer: AVAudioPlayer? { excerptOutput?.player }
    private var excerptPublication: TranscriptPublicationGuard?
    private let resolve: @Sendable (TranscriptAudioRequest) async throws -> TranscriptAudioClip
    private let resolveExcerpt: (@Sendable (WindowedExcerptAudioSelection) async throws -> VerifiedTranscriptAudio)?
    private let resolveRecording: (@Sendable (TranscriptAudioRequest) async throws -> VerifiedTranscriptAudio)?
    private let onEvent: (Event) -> Void
    private let isMuted: Bool
    private let suppression: TranscriptPlaybackSuppression
    private(set) var preparationTask: Task<Void, Never>?
    private var generation = UUID()
    private var privacyObservation: NSObjectProtocol?
    private var privacyPermit: (@Sendable () throws -> NativeMutationFence)?
    private var legacyPlaybackPermit: NativeMutationFence?
    private var notifications: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?

    init(resolve: @escaping @Sendable (TranscriptAudioRequest) async throws -> TranscriptAudioClip,
         resolveExcerpt: (@Sendable (WindowedExcerptAudioSelection) async throws -> VerifiedTranscriptAudio)? = nil,
         resolveRecording: (@Sendable (TranscriptAudioRequest) async throws -> VerifiedTranscriptAudio)? = nil,
         isMuted: Bool = false, playbackGate: RetracePlaybackGate = .shared,
         onEvent: @escaping (Event) -> Void = { _ in }) {
        self.resolve = resolve
        self.resolveExcerpt = resolveExcerpt
        self.resolveRecording = resolveRecording
        self.isMuted = isMuted
        self.suppression = TranscriptPlaybackSuppression(gate: playbackGate)
        self.onEvent = onEvent
    }

    convenience init(coordinator: AppCoordinator, surface: Surface, isMuted: Bool = false) {
        self.init(resolve: { request in
            do {
                guard let queries = await coordinator.getAudioTranscriptionQueries(),
                      let current = try await queries.getContextEntry(id: request.id),
                      TranscriptAudioRequest(transcription: current) == request else { throw TranscriptAudioError.unavailable }
            }
            guard !request.needsVerifiedRecording else { throw TranscriptAudioError.unreadable }
            return try await TranscriptAudioFileResolver.resolve(request: request, storageRoot: coordinator.getAudioStorageDirectory())
        }, resolveExcerpt: { selection in
            // Start observing before reading the row and keep the same admission through output.
            let privacyFence = try coordinator.audioPresentationFence()
            try await coordinator.prepareNativeAudioObservation()
            let publication = TranscriptPublicationGuard(register: { invalidate in
                coordinator.observeAudioChange { invalidate(.source($0)) }
            }, remove: { coordinator.removeAudioObservation($0) }, privacyFence: privacyFence)
            guard let queries = await coordinator.getAudioTranscriptionQueries(),
                  let row = try await queries.getContextEntry(id: selection.rowID),
                  WindowedExcerptAudioSelection(row) == selection else { throw TranscriptAudioError.unverifiedExcerpt }
            publication.narrow(recordings: [row], speakers: [])
            let bytes = try await coordinator.verifiedWindowedExcerptAudio(selection)
            return try publication.withAdmission { VerifiedTranscriptAudio(bytes: bytes, publication: publication) }
        }, resolveRecording: { request in
            let privacy = try coordinator.audioPresentationFence()
            let publication = try await TranscriptPublicationGuard(owner: coordinator.companion(), privacyFence: privacy)
            guard let queries = await coordinator.getAudioTranscriptionQueries(),
                  let row = try await queries.getContextEntry(id: request.id),
                  TranscriptAudioRequest(transcription: row) == request else { throw TranscriptAudioError.unavailable }
            publication.narrow(recordings: [row], speakers: [])
            let bytes = try await coordinator.verifiedRecoveryPlayback(row, privacy: privacy)
            return try publication.withAdmission { VerifiedTranscriptAudio(bytes: bytes, publication: publication) }
        }, isMuted: isMuted, onEvent: { event in
            Task { try? await coordinator.recordMetricEvent(metricType: .audioTranscriptPlayback, metadata: event.metadata) }
        })
        privacyPermit = { try coordinator.audioPresentationFence() }
        privacyObservation = NotificationCenter.default.addObserver(forName: .retraceAudioPrivacyChanged,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop(reason: .selectionChanged) }
            }
    }

    deinit {
        if let privacyObservation { NotificationCenter.default.removeObserver(privacyObservation) }
        preparationTask?.cancel()
        player?.pause()
        excerptOutput?.revoke()
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func toggle(_ request: TranscriptAudioRequest) {
        if state.request == request {
            switch state.phase {
            case .playing:
                player?.pause()
                excerptOutput?.pause()
                suppression.end()
                state.phase = .paused
                record(.paused, request)
                return
            case .paused:
                if let excerptOutput, let excerptPublication {
                    do {
                        try excerptPublication.withAdmission {
                            suppression.begin(isMuted: isMuted)
                            guard excerptOutput.play() else { throw TranscriptAudioError.unreadable }
                        }
                    } catch { fail(request, error: .unverifiedExcerpt); return }
                } else {
                    do { try resumeLegacyPlayback() }
                    catch { stop(reason: .selectionChanged); return }
                }
                state.phase = .playing
                record(.resumed, request)
                return
            case .loading:
                stop(reason: .cancelled)
                return
            case .idle, .failed: break
            }
        }
        stop(reason: .selectionChanged)
        let token = generation
        let started = ContinuousClock.now
        state = State(phase: .loading, request: request)
        record(.requested, request)
        preparationTask = Task { [weak self, resolve, resolveExcerpt, resolveRecording] in
            do {
                if request.requiresVerifiedExcerpt || request.needsVerifiedRecording {
                    // An unrelated capture may invalidate an unpublished read. Repeat
                    // every check once. A lost row or an unverified file stays unavailable.
                    for attempt in 0...1 {
                        try Task.checkCancellation()
                        do {
                            let result: VerifiedTranscriptAudio
                            if request.requiresVerifiedExcerpt {
                                guard let selection = request.excerpt, let resolveExcerpt else { throw TranscriptAudioError.unverifiedExcerpt }
                                result = try await resolveExcerpt(selection)
                            } else {
                                guard let resolveRecording else { throw TranscriptAudioError.unreadable }
                                result = try await resolveRecording(request)
                            }
                            try Task.checkCancellation()
                            guard let self, self.generation == token else { return }
                            try self.startExcerpt(result, request: request, token: token)
                            break
                        } catch CompanionError.staleEvidence where attempt == 0 { continue }
                    }
                    return
                }
                let permit = try self?.privacyPermit?()
                let clip = try await resolve(request)
                try Task.checkCancellation()
                guard let self, self.generation == token else { return }
                let item = AVPlayerItem(asset: clip.asset)
                item.forwardPlaybackEndTime = CMTime(seconds: clip.endTime, preferredTimescale: 48_000)
                let player = AVPlayer(playerItem: item)
                player.isMuted = self.isMuted
                self.player = player
                self.observe(item, token: token, request: request)
                let sought = await player.seek(to: CMTime(seconds: clip.startTime, preferredTimescale: 48_000),
                    toleranceBefore: .zero, toleranceAfter: .zero)
                try Task.checkCancellation()
                guard self.generation == token else { return }
                guard sought, item.status != .failed else { throw TranscriptAudioError.unreadable }
                self.legacyPlaybackPermit = permit
                try self.resumeLegacyPlayback()
                self.state = State(phase: .playing, request: request)
                self.preparationTask = nil
                self.record(.started, request)
                let elapsed = started.duration(to: .now).components
                let elapsedMs = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
                Task.detached(priority: .utility) {
                    Log.recordLatency("transcript.audio.start_ms", valueMs: elapsedMs,
                        category: .ui, summaryEvery: 10, warningThresholdMs: 500, criticalThresholdMs: 2_000)
                }
            } catch {
                guard let self, self.generation == token else { return }
                self.fail(request, error: error as? TranscriptAudioError ?? (request.requiresVerifiedExcerpt ? .unverifiedExcerpt : .unreadable))
            }
        }
    }

    private func resumeLegacyPlayback() throws {
        let start = {
            self.suppression.begin(isMuted: self.isMuted)
            self.player?.play()
        }
        if let legacyPlaybackPermit { try legacyPlaybackPermit.withJoinedAdmission(start) }
        else { start() }
    }

    private func startExcerpt(_ recording: VerifiedTranscriptAudio, request: TranscriptAudioRequest, token: UUID) throws {
        let isRecoveryPCM = request.excerpt.map { AudioRecoveryPath.isRecording($0.path) } ?? request.needsVerifiedRecording
        let output = try ExcerptAudioOutput(bytes: recording.bytes, fileType: isRecoveryPCM ? .wav : .m4a,
                                            muted: isMuted) { [weak self] success in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                if success { self.stop(reason: .completed) } else { self.fail(request, error: .unreadable) }
            }
        }
        try recording.publication.withAdmission {
            recording.publication.observeVisibleInvalidation { [weak self, weak output] _ in
                output?.revoke()
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.stop(reason: .selectionChanged)
                }
            }
            excerptPublication = recording.publication
            excerptOutput = output
            suppression.begin(isMuted: isMuted)
            guard output.play() else { throw TranscriptAudioError.unreadable }
            state = State(phase: .playing, request: request)
            preparationTask = nil
            record(.started, request)
        }
    }

    func stop(reason: Outcome) {
        if let request = state.request, [.loading, .playing, .paused].contains(state.phase) {
            record(reason, request)
        }
        clearPlayer()
        state = State()
    }

    func retainSelection(in requests: [TranscriptAudioRequest]) {
        if let request = state.request, !requests.contains(request) { stop(reason: .selectionChanged) }
    }

    private func observe(_ item: AVPlayerItem, token: UUID, request: TranscriptAudioRequest) {
        notifications = [
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.record(.completed, request)
                    self.clearPlayer()
                    self.state = State()
                }
            },
            NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.fail(request, error: .unreadable)
                }
            }
        ]
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.fail(request, error: .unreadable)
            }
        }
    }

    private func fail(_ request: TranscriptAudioRequest, error: TranscriptAudioError) {
        clearPlayer()
        state = State(phase: .failed, request: request, message: error.message)
        record(.failed, request)
    }

    private func clearPlayer() {
        legacyPlaybackPermit = nil
        generation = UUID()
        preparationTask?.cancel()
        preparationTask = nil
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
        statusObservation = nil
        player?.pause()
        excerptOutput?.revoke()
        excerptOutput = nil
        excerptPublication = nil
        suppression.end()
        player?.currentItem?.cancelPendingSeeks()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func record(_ outcome: Outcome, _ request: TranscriptAudioRequest) {
        onEvent(Event(outcome: outcome, source: request.source.rawValue))
    }
}
