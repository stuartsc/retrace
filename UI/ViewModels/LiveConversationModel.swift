import App
import Combine
import Foundation
import Shared

/// Kept separate from the saved workspace so a partial word neither re-runs a
/// history query nor invalidates the screen and recording lists.
@MainActor
final class LiveConversationModel: ObservableObject {
    @Published private(set) var snapshot: LiveTranscriptionSnapshot?
    @Published private(set) var health: LiveAudioHealthSnapshot?
    @Published private(set) var changingEnabled = false
    @Published private(set) var preparingDraftAssets = false
    @Published private(set) var draftAssetMessage: String?

    private let subscribe: (@Sendable () async -> AsyncStream<LiveTranscriptionSnapshot>)?
    private let readHealth: (@Sendable () async -> LiveAudioHealthSnapshot)?
    private let setEnabled: @Sendable (Bool) async -> Void
    private let prepareAssets: @Sendable () async throws -> Void
    private let didPaint: @Sendable (UUID, UInt64) async -> Void
    let audioPrivacyCoordinator: AppCoordinator?
    let recordCaptionAction: @Sendable (String) async -> Void
    private var draftsTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var active = false
    private var dashboardActive = false
    private var captionsActive = false
    private var generation = UUID()

    init(subscribe: (@Sendable () async -> AsyncStream<LiveTranscriptionSnapshot>)? = nil,
         readHealth: (@Sendable () async -> LiveAudioHealthSnapshot)? = nil,
         setEnabled: @escaping @Sendable (Bool) async -> Void = { _ in },
         prepareAssets: @escaping @Sendable () async throws -> Void = {},
         didPaint: @escaping @Sendable (UUID, UInt64) async -> Void = { _, _ in },
         audioPrivacyCoordinator: AppCoordinator? = nil,
         recordCaptionAction: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.subscribe = subscribe
        self.readHealth = readHealth
        self.setEnabled = setEnabled
        self.prepareAssets = prepareAssets
        self.didPaint = didPaint
        self.audioPrivacyCoordinator = audioPrivacyCoordinator
        self.recordCaptionAction = recordCaptionAction
    }

    deinit {
        draftsTask?.cancel()
        healthTask?.cancel()
    }

    func setActive(_ value: Bool) {
        guard dashboardActive != value else { return }
        dashboardActive = value
        reconcileVisibility()
    }

    func setCaptionsActive(_ value: Bool) {
        guard captionsActive != value else { return }
        captionsActive = value
        reconcileVisibility()
    }

    func resetForAudioPrivacy() {
        stopObservation()
        reconcileVisibility()
    }

    private func stopObservation() {
        active = false
        generation = UUID()
        draftsTask?.cancel()
        healthTask?.cancel()
        healthTask = nil
        snapshot = nil
        health = nil
        draftAssetMessage = nil
    }

    private func reconcileVisibility() {
        guard dashboardActive || captionsActive else { stopObservation(); return }
        if !active {
            active = true
            observeDrafts()
        }
        guard dashboardActive else {
            healthTask?.cancel()
            healthTask = nil
            health = nil
            return
        }
        guard healthTask == nil, let readHealth else { return }
        let token = generation
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                let health = await readHealth()
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.health = health
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    func sourceChanged() {
        guard active else { return }
        stopObservation()
        reconcileVisibility()
    }

    private func observeDrafts() {
        draftsTask?.cancel()
        guard active, let subscribe else { return }
        let token = generation
        draftsTask = Task { [weak self] in
            while !Task.isCancelled {
                let stream = await subscribe()
                for await value in stream {
                    guard !Task.isCancelled, self?.generation == token else { return }
                    if self?.changingEnabled == false, value != self?.snapshot {
                        self?.snapshot = value
                    }
                }
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.snapshot = nil
                // The source may be starting or restarting while Live is open.
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func setDraftsEnabled(_ enabled: Bool) async {
        guard !changingEnabled else { return }
        changingEnabled = true
        if !enabled { snapshot = nil }
        await setEnabled(enabled)
        changingEnabled = false
        observeDrafts()
    }

    func prepareDraftSpeech() async {
        guard !preparingDraftAssets else { return }
        let token = generation
        preparingDraftAssets = true
        draftAssetMessage = nil
        defer { preparingDraftAssets = false }
        do {
            try await prepareAssets()
            if generation == token { draftAssetMessage = "Speech recognition ready" }
        } catch {
            if generation == token {
                draftAssetMessage = "Could not prepare speech recognition. Saved-audio transcription continues."
            }
        }
    }

    func painted(_ id: UUID, at continuousNanos: UInt64) {
        guard active, !changingEnabled else { return }
        Task { [didPaint] in await didPaint(id, continuousNanos) }
    }
}

struct LiveConversationLine: Identifiable, Equatable {
    enum ID: Hashable {
        case traced(UUID?, AudioSource, UUID, UUID, UUID)
        case samples(UUID?, AudioSource, UUID, UUID, Int64)
    }

    let source: AudioSource
    let update: VoiceRecognitionUpdate
    var storeID: UUID? = nil
    var isWindowedPreview = false

    var id: ID {
        let location = update.source
        if let trace = update.previewTraceID {
            return .traced(storeID, source, location.recordingGeneration, location.continuityID, trace)
        }
        return .samples(storeID, source, location.recordingGeneration, location.continuityID, update.startSample)
    }

    var approximateStart: Date {
        let location = update.source
        return location.approximateOrigin.addingTimeInterval(Double(update.startSample) / Double(location.sampleRate))
    }

    /// The reader uses every still-authorised utterance in the bounded snapshot.
    /// Rollover, expiry or withdrawal remove the source's provisional words.
    static func conversation(in snapshot: LiveTranscriptionSnapshot?) -> [Self] {
        guard let snapshot, snapshot.enabled else { return [] }
        let sources: [AudioSource] = [.microphone, .system]
        let lines = sources.flatMap { source -> [Self] in
            guard let track = snapshot.sources[source] else { return [] }
            return track.spans.compactMap { update in
                guard update.source.isValid, TranscriptDisplayText.spokenWords(update.text) != nil else { return nil }
                return Self(source: source, update: update, storeID: snapshot.nativeStoreID,
                            isWindowedPreview: track.state == .windowedPreview || track.state == .resourcePressure)
            }
        }
        // Use one ordering basis across the batch. Mixing a per-pair fallback
        // into the comparison can make the sort non-transitive across a reset.
        let allTimed = lines.allSatisfy { $0.update.timing?.tapContinuousNanos != nil }
        return lines.sorted { lhs, rhs in
            if allTimed, let left = lhs.update.timing?.tapContinuousNanos,
               let right = rhs.update.timing?.tapContinuousNanos, left != right { return left > right }
            if lhs.approximateStart != rhs.approximateStart { return lhs.approximateStart > rhs.approximateStart }
            if lhs.source != rhs.source { return lhs.source == .microphone }
            return lhs.update.startSample > rhs.update.startSample
        }
    }

    /// The floating captions panel has room for three utterances.
    static func recent(in snapshot: LiveTranscriptionSnapshot?) -> [Self] {
        let newest = conversation(in: snapshot)
        guard newest.count > 3 else { return newest }
        // Keep the latest utterance from each source visible, including a
        // long-running utterance across several short turns on the other track.
        var visible = Set([AudioSource.microphone, .system].compactMap { source in newest.first { $0.source == source }?.id })
        for line in newest where visible.count < 3 { visible.insert(line.id) }
        return newest.filter { visible.contains($0.id) }
    }
}

@MainActor
enum LiveSourcePresentation {
    private static let relativeDate = RelativeDateTimeFormatter()

    static func name(_ source: AudioSource) -> String { source == .system ? "Mac audio" : source.displayName }

    static func capture(_ runtime: AudioSourceRuntime?, now: Date) -> String {
        guard let runtime else { return "Awaiting status" }
        switch runtime.state {
        case .running:
            guard let lastSample = runtime.lastSampleAt else { return "Waiting for samples" }
            let age = now.timeIntervalSince(lastSample)
            guard age >= 0, age <= 3 else { return "No recent samples" }
            return "Receiving audio"
        case .disabled: return "Off"
        case .paused: return "Paused"
        case .mutedForMeeting: return "Muted during meeting"
        case .blockedByPolicy: return "Withheld by privacy settings"
        case .permissionDenied: return "Permission required"
        case .unavailable: return "Device unavailable"
        case .failed: return "Capture failed"
        }
    }

    static func queue(_ source: AudioSource, health: LiveAudioHealthSnapshot?) -> String {
        guard let health, let pending = health.pendingBySource[source] else {
            return "Saved queue unchecked"
        }
        if pending == 0 {
            return health.pendingCountsAreLowerBounds ? "Earlier queue unchecked" : "No saved recordings waiting"
        }
        let count = "\(pending)\(health.pendingCountsAreLowerBounds ? "+" : "")"
        return "\(count) saved \(pending == 1 && !health.pendingCountsAreLowerBounds ? "recording" : "recordings") waiting"
    }

    static func saved(_ source: AudioSource, health: LiveAudioHealthSnapshot?, now: Date) -> String {
        guard let health else { return "Awaiting status" }
        let date = source == .system ? health.systemLastSavedAt : health.microphoneLastSavedAt
        let label = date.map {
            relativeDate.localizedString(for: $0, relativeTo: now)
        }
        if health.recordingSaveFailures.contains(source) {
            return label.map { "Save failed · last saved " + $0 } ?? "Save failed"
        }
        if let label, health.uncompressedSources.contains(source) {
            return "\(label) · Uncompressed audio uses more space"
        }
        return label ?? "No confirmed save yet"
    }
}
