import App
import Combine
import Database
import Foundation
import Shared

enum LiveContextRange: String, CaseIterable, Identifiable {
    case history = "All history"
    case recent = "Last 30 minutes"
    case today = "Today"
    case custom = "Custom"
    var id: String { rawValue }

    func interval(now: Date, from: Date, to: Date) -> DateInterval? {
        let start: Date
        let end: Date
        switch self {
        case .history: start = Date(timeIntervalSince1970: -62_135_596_800); end = now
        case .recent: start = now.addingTimeInterval(-1_800); end = now
        case .today: start = Calendar.current.startOfDay(for: now); end = now
        case .custom: start = from; end = min(to, now)
        }
        guard start < end else { return nil }
        return DateInterval(start: start, end: end)
    }
}

struct LiveContextScreenPage: Sendable {
    let rows: [DashboardScreenshotRow]
    let hasMore: Bool
}

private enum LiveContextCoreRead: Sendable {
    case audio(AudioContextPage, UUID?, [Int64: ConversationAudioAnchor])
    case screens(LiveContextScreenPage)
    case audioUnavailable(LiveContextAudioReadFailure)
    case screensUnavailable
}

private enum LiveContextAudioReadFailure: String, Sendable {
    case connectionBusy = "connection_busy"
    case budgetExceeded = "budget_exceeded"
    case invalidContinuation = "invalid_continuation"
    case closed
    case unavailable

    init(_ error: Error) {
        switch error {
        case AudioContextReadError.connectionBusy: self = .connectionBusy
        case AudioContextReadError.budgetExceeded: self = .budgetExceeded
        case AudioContextReadError.invalidContinuation: self = .invalidContinuation
        case AudioContextReadError.closed: self = .closed
        default: self = .unavailable
        }
    }

    var message: String {
        switch self {
        case .connectionBusy: "Saved audio is temporarily busy. Retry in a moment."
        case .budgetExceeded: "This audio read exceeded its time limit. Retry or choose a narrower interval."
        case .invalidContinuation: "This audio page is no longer available. Return to live or choose another interval."
        case .closed: "The audio reader is unavailable. Retry when the library is ready."
        case .unavailable: "Saved audio could not be read. Retry or choose another interval."
        }
    }
}

enum LiveContextPresentation {
    /// A pinned row can accept new words only for the original recording in
    /// the current native store. A different source at the same row ID is revoked.
    static func sameRecordedInterval(_ lhs: AudioTranscription, _ rhs: AudioTranscription) -> Bool {
        lhs.id == rhs.id && lhs.source == rhs.source && lhs.sessionID == rhs.sessionID &&
        lhs.createdAt == rhs.createdAt && lhs.startTime == rhs.startTime && lhs.endTime == rhs.endTime &&
        lhs.audioPath == rhs.audioPath && lhs.batchAudioPath == rhs.batchAudioPath
    }

    static func sameRecording(_ lhs: AudioTranscription, _ rhs: AudioTranscription) -> Bool {
        lhs == rhs
    }

    static func latestTranscriptDate(_ rows: [AudioTranscription]) -> Date? {
        rows.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map(\.endTime).max()
    }

    static func status(_ row: AudioTranscription) -> String {
        TranscriptPreparation.label(row)
    }

    static func copyPreview(rows: [AudioTranscription], interval: DateInterval, hasMore: Bool,
                            selectedScreen: ScreenEvidenceSnapshot?) -> String {
        var lines = ["Retrace — recorded context",
            "Interval: \(interval.start.formatted(date: .abbreviated, time: .standard)) – \(interval.end.formatted(date: .abbreviated, time: .standard))",
            "\(rows.count) loaded audio entries. Speaker: unassigned.",
            hasMore ? "More recordings are available; this is a partial selection." : "Only loaded recordings in the selected interval are included."]
        for row in rows.reversed() {
            lines.append("\n[\(row.startTime.formatted(date: .abbreviated, time: .standard)) – \(row.endTime.formatted(date: .omitted, time: .standard))] \(row.source.displayName) · row \(row.id) · \(status(row))")
            lines.append(row.text.isEmpty ? "[No saved transcript text]" : row.text)
        }
        if let screen = selectedScreen {
            lines.append("\nSelected screen: \(screen.frame.timestamp.formatted(date: .abbreviated, time: .standard)) · \(screen.ref.source.displayName) · frame \(screen.frame.id.value) · extraction \(screen.ref.extractionRevision)")
            if let app = screen.frame.metadata.appName { lines.append("App: \(app)") }
            if let title = screen.frame.metadata.windowName { lines.append("Window: \(title)") }
            if let url = screen.frame.metadata.browserURL { lines.append("Recorded URL: \(url)") }
            if let link = EvidenceRef.screen(screen.ref).deepLink { lines.append("Exact evidence: \(link.absoluteString)") }
            if let text = screen.text?.fullText, !text.isEmpty {
                lines.append("Recorded screen OCR:\n\(String(text.prefix(16_000)))")
                if text.count > 16_000 { lines.append("[Screen OCR excerpt truncated at 16,000 characters]") }
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// One visible workspace owns bounded reads. Closing or changing scope fences
/// publication immediately; cancelled reads remain owned until they finish.
@MainActor
final class LiveContextWorkspaceModel: ObservableObject {
    nonisolated static let audioPageSize = 100
    nonisolated static let maximumActionRecordings = 500
    nonisolated static let maximumScreens = 96

    let conversation: LiveConversationModel
    private var eventRefreshTask: Task<Void, Never>?
    private var eventRefreshID = UUID()
    private var eventRefreshPending = false

    @Published private(set) var transcripts: [AudioTranscription] = [] {
        didSet {
            transcriptIndices = Dictionary(transcripts.indices.map { (transcripts[$0].id, $0) },
                                           uniquingKeysWith: { first, _ in first })
        }
    }
    private var transcriptIndices: [Int64: Int] = [:]
    private struct RecordingClock: Hashable {
        let store: UUID
        let source: AudioSource
        let generation: UUID
        let continuity: UUID
        let sampleRate: Int
        let start: Int64
        let count: Int64

        init(_ anchor: ConversationAudioAnchor) {
            store = anchor.storeID; source = anchor.source
            let identity = anchor.identity
            generation = identity.recordingGeneration; continuity = identity.continuityID
            sampleRate = identity.sampleRate; start = identity.startSample; count = identity.sampleCount
        }
    }
    private var retainedRecordingClocks: Set<RecordingClock> = []
    @Published private(set) var speakers: [CompanionSpeakerPresentation] = []
    @Published private(set) var transcriptFeed = LiveTranscriptFeed()
    @Published private(set) var conversationReading = ConversationReading()
    private var conversationAnchors: [Int64: ConversationAudioAnchor] = [:]
    private(set) var pinnedReadingID: String?
    /// Navigation metadata only. A mutation removes text, playback and screen
    /// selections immediately. The reader can recover only freshly admitted rows.
    private struct PinnedRecording {
        let id: Int64
        let source: AudioSource
        let session: String?
        let created, start, end: Date
        let file, batch: String?
        let pass: Int
        let confirmedWordingOriginalID: Int64?
        let anchor: ConversationAudioAnchor?
        let passageID: String?

        init(_ row: AudioTranscription, anchor: ConversationAudioAnchor?, passageID: String?) {
            id = row.id; source = row.source; session = row.sessionID
            created = row.createdAt; start = row.startTime; end = row.endTime
            file = row.audioPath; batch = row.batchAudioPath; pass = row.transcriptionPass
            confirmedWordingOriginalID = AudioPreparationMetadata.localConfirmedWordingOriginalID(row.qualityFlags)
            self.anchor = anchor; self.passageID = passageID
        }

        func isOriginal(_ row: AudioTranscription) -> Bool {
            row.id == id && row.source == source && row.sessionID == session && row.createdAt == created &&
            row.startTime == start && row.endTime == end && row.audioPath == file && row.batchAudioPath == batch
        }

        func isSuccessor(_ row: AudioTranscription, _ current: ConversationAudioAnchor?) -> Bool {
            guard let anchor, let current, row.source == source else { return false }
            let lhs = anchor.identity, rhs = current.identity
            guard RecordingClock(anchor) == RecordingClock(current),
                  PreparedTranscriptProjection.sameClockOrigin(lhs.approximateOrigin, rhs.approximateOrigin) else { return false }
            let nextOriginalID = AudioPreparationMetadata.localConfirmedWordingOriginalID(row.qualityFlags)
            if confirmedWordingOriginalID != nil || nextOriginalID != nil {
                // An explicit approval can replace its own draft, and only Undo can
                // move that slot back. Both rows must have the same registered recording.
                guard let file, row.audioPath?.utf8.elementsEqual(file.utf8) == true,
                      row.startTime == start, row.endTime == end, row.sessionID == session else { return false }
                let whole = lhs.startSample..<(lhs.startSample + lhs.sampleCount)
                if let confirmedWordingOriginalID {
                    return nextOriginalID == nil && row.id == confirmedWordingOriginalID && pass == 3 &&
                        row.transcriptionPass == 1 && row.batchAudioPath == nil && batch == file &&
                        AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags) &&
                        anchor.samples == whole && anchor.recognisedRanges.isEmpty
                }
                return nextOriginalID == id && pass == 1 && row.transcriptionPass == 3 &&
                    batch == nil && row.batchAudioPath == file && current.samples == whole && current.recognisedRanges.isEmpty
            }
            guard row.transcriptionPass >= pass else { return false }
            if anchor.samples == current.samples { return true }
            // A provisional excerpt can acquire the full original's words. Only
            // the same canonical original and its complete bounds own the slot.
            guard let file, row.audioPath == file else { return false }
            return anchor.requiresExactPreviewRange && !current.requiresExactPreviewRange &&
                batch == nil && row.batchAudioPath == file && row.startTime == start && row.endTime == end &&
                current.samples == rhs.startSample..<(rhs.startSample + rhs.sampleCount)
        }
    }

    private struct PinnedScan {
        let ids: [Int64]
        let interval: DateInterval
        var cursor: AudioContextCursor?
    }
    private var revokedPinnedRows: [Int64: PinnedRecording] = [:]
    private var pinnedScan: PinnedScan?
    private var restoredPassageIDs: [Int64: String] = [:]
    private var pinnedStoreID: UUID?
    func noteReadingPosition(_ value: String?) {
        if let value, pinnedReadingID != value {
            pinnedReadingID = value
            scheduleOverlapVerification()
        }
    }
    var transcriptItems: [LiveTranscriptItem] { transcriptFeed.items }
    @Published private(set) var isFindingEarlierSavedWords = false
    private var earlierWordsTask: Task<LiveTranscriptFeed.SavedWords?, Never>?
    @Published private(set) var turnsTruncated = false
    @Published private(set) var audioScanIncomplete = false
    @Published private(set) var speakerCoverageIncomplete = false
    @Published private(set) var speakerError: String?
    @Published private(set) var speakerCursor: String?
    @Published private(set) var selectedTurn: CompanionTurnPresentation?
    @Published private(set) var screens: [DashboardScreenshotRow] = []
    @Published private(set) var nextCursor: AudioContextCursor?
    // The reader may skip days of empty audio. Keep the raw Details cursor
    // independent, including when the user opens Details from a pinned passage.
    @Published private var conversationCursor: AudioContextCursor?
    @Published private(set) var loadingEarlierConversation = false
    @Published private(set) var earlierConversationFailed = false
    @Published private(set) var screensHaveMore = false
    @Published private(set) var audioError: String?
    @Published private(set) var screenError: String?
    @Published private(set) var isLoading = false
    /// Retained history stays mounted while hidden, but is not evidence until
    /// the resumed owner has checked its exact sources again.
    @Published private(set) var presentationReady = false
    @Published private(set) var followingLive = true {
        didSet { if !followingLive, initialEndingCheck != nil { initialEndingCheck = nil } }
    }
    @Published private(set) var hasNewerContent = false
    @Published private(set) var latestTranscriptAt: Date?
    @Published private(set) var preparationStatus: AudioPreparationStatus?
    @Published private(set) var selectedAudioID: Int64?
    private var selectedExternalAudio: AudioTranscription?
    @Published private(set) var selectedScreenID: ScreenshotEvidenceSelection?
    @Published private(set) var requestRevision: UInt64 = 0
    @Published private(set) var sourceInvalidationRevision: UInt64 = 0
    @Published private(set) var transcriptRevision: UInt64 = 0
    @Published private(set) var olderPageRevision: UInt64 = 0
    @Published private(set) var screenReadRevision: UInt64 = 0
    @Published private(set) var range: LiveContextRange = .history
    @Published private(set) var interval: DateInterval?
    @Published private(set) var query = ""
    private var customFrom = Date().addingTimeInterval(-1_800)
    private var customTo = Date()
    private var active = false
    private var includesScreens = true
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var taskID: UUID?
    private var taskGeneration: UInt64?
    private enum Continuation { case recordings, conversation }
    private var taskContinuation: Continuation?
    private var olderRefreshCompletions: [Continuation: UInt64] = [:]
    private let readPreparationStatus: @Sendable () async -> AudioPreparationStatus?
    private let loadAudio: @Sendable (DateInterval, AudioContextCursor?, String?) async throws -> AudioContextPage
    private let loadWordPage: (@Sendable (DateInterval, AudioContextCursor?, String?) async throws -> AudioContextPage)?
    private let loadSavedWordCandidates: @Sendable (DateInterval) async throws -> [AudioTranscription]
    private let loadScreens: @Sendable (DateInterval) async throws -> LiveContextScreenPage
    private let readEntry: @Sendable (Int64) async throws -> AudioTranscription?
    private let loadSpeakers: @Sendable (DateInterval, String?) async throws -> CompanionSpeakerPage
    private let resolveTurn: @Sendable (CompanionTurnReference) async throws -> CompanionTurnPresentation
    private let readSpeaker: @Sendable (String) async throws -> CompanionSpeakerPresentation?
    private let sourceChanges: (@Sendable () async throws -> ContextRangePresentationService)?
    private let speakerChanges: (@Sendable () async throws -> CompanionController)?
    private var observationOwner: ContextRangePresentationService?
    private var observationID: UUID?
    private var speakerObservationOwner: CompanionController?
    private var speakerObservationID: UUID?
    private var sourceEpoch: UInt64 = 0
    private var hasPublishedTranscript = false
    private var needsResumeValidation = false
    private var recordingReferences: [V23TranscriptReference] = []
    private var retryHeadReferences = false
    private var projectedInterval: DateInterval?
    /// Keep only the identity needed to reread a corrected job outside the newest page.
    private struct PendingSpeakerRead {
        let store: UUID
        let track: AudioSource
        let source: LiveAudioSampleIdentity
        let dependencies: NativeSourceDependencies
    }
    private var pendingSpeakerReads: [String: PendingSpeakerRead] = [:]
    private var lastAudioReadFailure: LiveContextAudioReadFailure?
    private let recordOlderPage: @Sendable (Int, Bool) async -> Void
    private let referenceRecordings: @Sendable ([AudioTranscription]) async throws -> [V23TranscriptReference]
    private let readConversationSources: @Sendable ([AudioTranscription]) async throws -> (UUID?, [Int64: ConversationAudioAnchor])
    private let verifyConversationOverlap: (@Sendable (ConversationOverlapCandidate) async throws -> ConversationOverlapProof?)?
    private enum OverlapResult {
        case verified(ConversationOverlapProof)
        case rejected
        case deferred(attempts: Int, retryAfter: ContinuousClock.Instant, waitsForCapacity: Bool)

        var proof: ConversationOverlapProof? {
            if case .verified(let proof) = self { return proof }
            return nil
        }
    }
    private var visibleConversationPassages: [String] = []
    private var overlapResults: [(candidate: ConversationOverlapCandidate, result: OverlapResult)] = []
    private var overlapVerification: (id: UUID, candidate: ConversationOverlapCandidate, task: Task<Void, Never>)?
    private var overlapRetry: (deadline: ContinuousClock.Instant, task: Task<Void, Never>)?
    private var overlapAwaitingHead = false

    var selectedAudio: AudioTranscription? { selectedExternalAudio ?? transcripts.first { $0.id == selectedAudioID } }
    var selectedScreen: DashboardScreenshotRow? { screens.first { $0.id == selectedScreenID } }
    var audioScanNotice: String? {
        audioScanIncomplete ? "Earlier history is still being checked as you scroll." : nil
    }
    var canLoadOlder: Bool {
        nextCursor != nil || speakerCursor != nil
    }
    private var usesWordPages: Bool { loadWordPage != nil && range == .history && query.isEmpty }
    var canLoadEarlierConversation: Bool {
        (usesWordPages ? conversationCursor : nextCursor) != nil || (speakerCursor != nil && speakerError == nil)
    }
    var canFindEarlierSavedWords: Bool {
        active && presentationReady &&
            ((nextCursor != nil && audioError == nil) || (speakerCursor != nil && speakerError == nil))
    }
    var selectedInterval: DateInterval? {
        if let selectedTurn { return .init(start: selectedTurn.approximateStart, end: selectedTurn.approximateEnd) }
        return selectedAudio.map { .init(start: $0.startTime, end: max($0.endTime, $0.startTime.addingTimeInterval(0.001))) }
    }

    init(loadAudio: @escaping @Sendable (DateInterval, AudioContextCursor?, String?) async throws -> AudioContextPage,
         loadScreens: @escaping @Sendable (DateInterval) async throws -> LiveContextScreenPage,
         readEntry: @escaping @Sendable (Int64) async throws -> AudioTranscription? = { _ in nil },
         loadSpeakers: @escaping @Sendable (DateInterval, String?) async throws -> CompanionSpeakerPage = { _, _ in .init(items: [], nextCursor: nil, incomplete: false) },
         resolveTurn: @escaping @Sendable (CompanionTurnReference) async throws -> CompanionTurnPresentation = { _ in throw CompanionError.unavailable },
         readSpeaker: @escaping @Sendable (String) async throws -> CompanionSpeakerPresentation? = { _ in nil },
         sourceChanges: (@Sendable () async throws -> ContextRangePresentationService)? = nil,
         speakerChanges: (@Sendable () async throws -> CompanionController)? = nil,
         referenceRecordings: @escaping @Sendable ([AudioTranscription]) async throws -> [V23TranscriptReference] = { _ in [] },
         readConversationAnchors: @escaping @Sendable ([AudioTranscription]) async -> [Int64: ConversationAudioAnchor] = { _ in [:] },
         readConversationSources: (@Sendable ([AudioTranscription]) async throws -> (UUID, [Int64: ConversationAudioAnchor]))? = nil,
         recordOlderPage: @escaping @Sendable (Int, Bool) async -> Void = { _, _ in },
         conversation: LiveConversationModel? = nil,
         readPreparationStatus: @escaping @Sendable () async -> AudioPreparationStatus? = { nil },
         loadSavedWordCandidates: @escaping @Sendable (DateInterval) async throws -> [AudioTranscription] = { _ in [] },
         loadConversationPage: (@Sendable (DateInterval, AudioContextCursor) async throws -> AudioContextPage)? = nil,
         verifyConversationOverlap: (@Sendable (ConversationOverlapCandidate) async throws -> ConversationOverlapProof?)? = nil) {
        self.loadAudio = loadAudio
        if let loadConversationPage {
            self.loadWordPage = { interval, cursor, query in
                guard let cursor, query == nil else { throw AudioContextReadError.invalidContinuation }
                return try await loadConversationPage(interval, cursor)
            }
        } else { self.loadWordPage = nil }
        self.loadSavedWordCandidates = loadSavedWordCandidates
        self.loadScreens = loadScreens
        self.readEntry = readEntry
        self.loadSpeakers = loadSpeakers; self.resolveTurn = resolveTurn; self.readSpeaker = readSpeaker; self.sourceChanges = sourceChanges
        self.speakerChanges = speakerChanges
        self.referenceRecordings = referenceRecordings
        self.readConversationSources = { rows in
            if let readConversationSources { return try await readConversationSources(rows) }
            return (nil, await readConversationAnchors(rows))
        }
        self.recordOlderPage = recordOlderPage
        self.conversation = conversation ?? LiveConversationModel()
        self.readPreparationStatus = readPreparationStatus
        self.verifyConversationOverlap = verifyConversationOverlap
    }

    deinit {
        eventRefreshTask?.cancel()
        earlierWordsTask?.cancel()
        task?.cancel()
        overlapVerification?.task.cancel()
        overlapRetry?.task.cancel()
        if let observationID { observationOwner?.removeInvalidationObserver(observationID) }
        if let speakerObservationID { speakerObservationOwner?.removeSpeakerChangeObserver(speakerObservationID) }
    }

    convenience init(coordinator: AppCoordinator) {
        self.init(loadAudio: { interval, cursor, query in
            let reader = try await coordinator.getLiveAudioContextReader()
            return try await reader.getContextPage(from: interval.start, to: interval.end,
                limit: Self.audioPageSize, before: cursor, query: query)
        }, loadScreens: { interval in
            let service = try await coordinator.progressiveRecall()
            let rows = try await DashboardScreenshotIdentityPolicy.readRows(
                sourceGeneration: { try await service.sourceGeneration(source: $0) }
            ) {
                try await coordinator.getMostRecentFramesWithVideoInfo(limit: Self.maximumScreens + 1,
                    filters: FilterCriteria(startDate: interval.start, endDate: interval.end))
            }
            return LiveContextScreenPage(rows: Array(rows.prefix(Self.maximumScreens)), hasMore: rows.count > Self.maximumScreens)
        }, readEntry: { id in
            let reader = try await coordinator.getLiveAudioContextReader()
            return try await reader.getContextEntry(id: id)
        }, loadSpeakers: { interval, cursor in
            try await coordinator.companion().speakerHistory(from: interval.start, to: interval.end, before: cursor, limit: 16)
        }, resolveTurn: { try await coordinator.companion().resolveTurn($0) },
           readSpeaker: { try await coordinator.companion().currentSpeakerPresentation(jobID: $0) },
           speakerChanges: { try await coordinator.companion() }, referenceRecordings: { rows in
               try await coordinator.liveContextSearch().transcriptReferences(rows).compactMap {
                   if case .transcript(let reference) = $0 { return reference }; return nil
               }
           }, readConversationSources: { try await coordinator.conversationAudioSources(for: $0) },
           recordOlderPage: { count, failed in
               try? await coordinator.recordMetricEvent(metricType: .dashboardTranscriptLoadOlder,
                   metadata: "{\"surface\":\"live_scroll\",\"added\":\(count),\"failed\":\(failed)}")
           }, conversation: LiveConversationModel(
               subscribe: { await coordinator.liveTranscriptionUpdates() },
               readHealth: { await coordinator.liveAudioHealth() },
               setEnabled: { await coordinator.setLiveTranscriptionEnabled($0) },
               prepareAssets: { try await coordinator.prepareLiveTranscriptionAssets() },
               didPaint: { await coordinator.liveTranscriptionDidPaint($0, continuousNanos: $1) },
               audioPrivacyCoordinator: coordinator,
               recordCaptionAction: { action in
                   try? await coordinator.recordMetricEvent(metricType: .liveCaptions, metadata: action)
               }),
              readPreparationStatus: { await coordinator.audioPreparationStatus() },
              loadSavedWordCandidates: { interval in
                  let reader = try await coordinator.getLiveAudioContextReader()
                  return try await reader.getRecentSavedWordCandidates(from: interval.start, to: interval.end)
              },
              loadConversationPage: { interval, cursor in
                  let reader = try await coordinator.getLiveAudioContextReader()
                  return try await reader.getConversationContextPage(from: interval.start, to: interval.end,
                      limit: Self.audioPageSize, before: cursor)
              }, verifyConversationOverlap: { try await coordinator.verifyConversationOverlap($0) })
    }

    func refreshPreparationStatus() async {
        guard active, !Task.isCancelled else { return }
        let token = generation
        let preparation = await readPreparationStatus()
        guard active, generation == token, !Task.isCancelled else { return }
        preparationStatus = preparation
    }

    func setIncludesScreens(_ value: Bool) {
        guard includesScreens != value else { return }
        includesScreens = value
        if !value {
            selectedScreenID = nil; screens = []
            screensHaveMore = false; screenError = nil
        }
        if active { invalidate(clear: false) }
    }

    /// A burst of commits is one joined read; a commit arriving during that read
    /// requests one more pass so the latest publication cannot be missed.
    func audioTextCommitted() {
        guard active else { return }
        eventRefreshPending = true
        guard eventRefreshTask == nil else { return }
        let id = UUID(); eventRefreshID = id
        eventRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.eventRefreshID == id { self.eventRefreshTask = nil } }
            while self.active && self.eventRefreshPending && !Task.isCancelled {
                self.eventRefreshPending = false
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                await self.refresh(forceAfterJoin: true)
            }
        }
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        presentationReady = false
        if !value {
            let hadProofs = overlapResults.contains { $0.result.proof != nil } || conversationReading.hasPageEndings
            if conversationReading.hasPageEndings { clearPageEndings() }
            clearOverlapVerification()
            if hadProofs { projectConversation() }
            conversation.setActive(false)
            eventRefreshTask?.cancel()
            eventRefreshTask = nil
            eventRefreshID = UUID()
            eventRefreshPending = false
            preparationStatus = nil
            needsResumeValidation = hasPublishedTranscript || !transcripts.isEmpty || !speakers.isEmpty ||
                selectedExternalAudio != nil || selectedTurn != nil
            if let observationID { observationOwner?.removeInvalidationObserver(observationID) }
            observationID = nil; observationOwner = nil
            if let speakerObservationID { speakerObservationOwner?.removeSpeakerChangeObserver(speakerObservationID) }
            speakerObservationID = nil; speakerObservationOwner = nil
        }
        // Keep the bounded reading snapshot and its cursor scope. The cancelled
        // owner stays retained until refresh joins it, including a rapid reopen.
        invalidate(clear: false)
        if !value { isLoading = false }
    }

    func configure(range: LiveContextRange, from: Date, to: Date, query: String) {
        self.range = range
        customFrom = from
        customTo = to
        self.query = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        followingLive = range != .custom
        invalidate(clear: true)
    }

    func pauseFollowing() {
        guard followingLive else { return }
        followingLive = false
        invalidate(clear: false)
    }

    func selectAudio(_ row: AudioTranscription) {
        guard active, presentationReady else { return }
        followingLive = false
        selectedTurn = nil
        selectedExternalAudio = transcripts.contains { $0.id == row.id } ? nil : row
        selectedAudioID = row.id
        selectedScreenID = nil
        screens = []
        invalidate(clear: false)
        scheduleOverlapVerification()
    }

    func selectTurn(_ reference: CompanionTurnReference) async throws {
        guard active, presentationReady else { throw CancellationError() }
        let token = generation, epoch = sourceEpoch
        let current = try await resolveTurn(reference)
        try Task.checkCancellation()
        guard active, presentationReady, generation == token, sourceEpoch == epoch else { throw CancellationError() }
        followingLive = false
        selectedTurn = current; selectedAudioID = nil; selectedExternalAudio = nil
        selectedScreenID = nil; screens = []
        invalidate(clear: false)
    }

    func selectScreen(_ row: DashboardScreenshotRow) {
        guard active, presentationReady else { return }
        let wasFollowing = followingLive
        followingLive = false
        selectedScreenID = row.id
        if wasFollowing { invalidate(clear: false) }
    }

    func returnToLive() {
        clearPinnedRecovery()
        pendingSpeakerReads.removeAll()
        followingLive = true
        range = .history
        query = ""
        selectedAudioID = nil
        selectedTurn = nil
        selectedExternalAudio = nil
        selectedScreenID = nil
        hasNewerContent = false
        overlapAwaitingHead = true
        overlapVerification?.task.cancel()
        cancelOverlapRetry()
        invalidate(clear: false)
    }

    func sourceChanged() {
        conversation.sourceChanged()
        invalidate(clear: true)
    }

    /// Historical rows are a presentation snapshot, not lasting permission to
    /// play or copy. Read each exact retained row again at the action boundary.
    func validateForAction(_ rows: [AudioTranscription]) async -> Bool {
        guard active, presentationReady, !rows.isEmpty, rows.count <= Self.maximumActionRecordings else { return false }
        let token = generation, epoch = sourceEpoch
        do {
            for row in rows {
                try Task.checkCancellation()
                guard let current = try await readEntry(row.id), LiveContextPresentation.sameRecording(current, row),
                      active, presentationReady, generation == token, sourceEpoch == epoch, !Task.isCancelled else { return false }
            }
            return active && presentationReady && generation == token && sourceEpoch == epoch && !Task.isCancelled
        } catch { return false }
    }

    private func invalidate(clear: Bool) {
        generation &+= 1
        requestRevision &+= 1
        screenReadRevision &+= 1
        task?.cancel()
        earlierWordsTask?.cancel()
        loadingEarlierConversation = false
        earlierConversationFailed = false
        isLoading = active
        if clear {
            clearOverlapVerification()
            clearPinnedRecovery()
            pinnedStoreID = nil
            presentationReady = false
            needsResumeValidation = false
            selectedExternalAudio = nil
            transcripts = []; screens = []; nextCursor = nil; conversationCursor = nil
            speakers = []; speakerCursor = nil; transcriptFeed = LiveTranscriptFeed(); selectedTurn = nil
            conversationAnchors = [:]
            retainedRecordingClocks = []
            conversationReading = ConversationReading()
            hasPublishedTranscript = false
            recordingReferences = []
            retryHeadReferences = false
            projectedInterval = nil
            pendingSpeakerReads = [:]
            audioScanIncomplete = false
            speakerError = nil; turnsTruncated = false; speakerCoverageIncomplete = false
            selectedAudioID = nil; selectedScreenID = nil
            audioError = nil; screenError = nil; latestTranscriptAt = nil
            interval = nil; hasNewerContent = false; screensHaveMore = false
        }
    }

    func refresh(now: Date = Date(), loadOlder: Bool = false, forceAfterJoin: Bool = false) async {
        await refresh(now: now, continuation: loadOlder ? .recordings : nil, forceAfterJoin: forceAfterJoin)
    }

    private func refresh(now: Date, continuation: Continuation?, forceAfterJoin: Bool = false) async {
        guard active, !Task.isCancelled else { return }
        if conversationReading.needsEndingRefresh {
            clearPageEndings(onlyExpired: true)
            projectConversation()
        }
        let loadOlder = continuation != nil
        let wordsOnly = continuation == .conversation
        let generation = generation
        let olderCompletionsAtEntry = continuation.flatMap { olderRefreshCompletions[$0] }
        while let task {
            let joinedGeneration = taskGeneration
            let joinedContinuation = taskContinuation
            await task.value
            guard active, self.generation == generation, !Task.isCancelled else { return }
            // A head read cannot fulfil an explicit continuation request. Keep
            // one joined owner; multiple older callers still share one page.
            if !forceAfterJoin, joinedGeneration == generation, !task.isCancelled {
                guard let continuation else { return }
                if joinedContinuation == continuation || olderRefreshCompletions[continuation] != olderCompletionsAtEntry { return }
            }
        }
        guard !loadOlder || (wordsOnly ? canLoadEarlierConversation : canLoadOlder) else { return }
        let id = UUID(), epoch = sourceEpoch
        isLoading = true
        let owned = Task { [weak self] in
            defer {
                if self?.taskID == id {
                    if let continuation, !Task.isCancelled {
                        self?.olderRefreshCompletions[continuation, default: 0] &+= 1
                        self?.olderPageRevision &+= 1
                    }
                    self?.task = nil; self?.taskID = nil; self?.taskGeneration = nil; self?.taskContinuation = nil
                    self?.isLoading = false
                }
            }
            guard let self else { return }
            guard await self.observeSources(generation: generation, epoch: epoch),
                  self.canPublish(generation: generation, epoch: epoch) else { return }
            if self.needsResumeValidation {
                guard await self.revalidateRetainedPresentation(generation: generation, epoch: epoch),
                      self.canPublish(generation: generation, epoch: epoch) else { return }
                self.needsResumeValidation = false
            }
            let retainedWindow = (loadOlder || !self.followingLive) ? self.interval : nil
            guard let window = retainedWindow ?? self.range.interval(now: now, from: self.customFrom, to: self.customTo) else {
                self.audioError = "Choose a start time before the end time."
                // A rejected, cleared scope has no evidence to revalidate. Keep
                // its date controls reachable so the user can repair the range.
                if self.transcripts.isEmpty && self.transcriptItems.isEmpty && self.speakers.isEmpty &&
                    self.screens.isEmpty && self.selectedExternalAudio == nil && self.selectedTurn == nil {
                    self.presentationReady = true
                }
                return
            }
            // A scroll can cancel a periodic refresh. Until the new audio
            // page is accepted, the previous cursors must keep their dates.
            if self.interval == nil { self.interval = window }
            // A fresh head reports arrivals without changing a pinned interval,
            // its visible row identities or its pagination cursor.
            let audioWindow: DateInterval
            if !loadOlder, !self.followingLive, self.hasPublishedTranscript, self.range != .custom {
                audioWindow = self.range.interval(now: now, from: self.customFrom, to: self.customTo) ?? window
            } else { audioWindow = window }
            let screenWindow = self.selectedInterval ?? window
            let cursor = wordsOnly ? self.conversationCursor : (loadOlder ? self.nextCursor : nil)
            let speakerBefore = loadOlder ? self.speakerCursor : nil
            let readAudio = !loadOlder || (cursor != nil && (wordsOnly || self.audioError == nil))
            let readSpeakers = !loadOlder || (self.speakerCursor != nil && self.speakerError == nil)
            let countBefore = self.transcripts.count
            let replaceVisible = self.followingLive || !self.hasPublishedTranscript
            let query = self.query.isEmpty ? nil : self.query
            let showSavedWordHead = !loadOlder && self.followingLive && self.range == .history && query == nil
            var proofRows: [AudioTranscription] = []
            // Screens are re-read after suspension. Retained audio has already
            // passed exact validation, so either core lane may reveal its result
            // without exposing an old unvalidated screen while the other waits.
            if !self.presentationReady { self.screens = [] }
            let loadAudio = wordsOnly ? self.loadWordPage ?? self.loadAudio : self.loadAudio
            let loadScreens = self.loadScreens, readSources = self.readConversationSources
            let loadSavedWordCandidates = self.loadSavedWordCandidates
            await withTaskGroup(of: LiveContextCoreRead.self) { group in
                if readAudio {
                    group.addTask {
                        do {
                            let page = try await Self.readAudioPage(loadAudio, interval: audioWindow, cursor: cursor, query: query)
                            var rows = page.entries
                            if showSavedWordHead, !rows.contains(where: Self.hasSavedWords) {
                                rows += await Self.savedWordHead(loadAudio, candidates: loadSavedWordCandidates,
                                    interval: audioWindow, excluding: Set(rows.map(\.id)))
                            }
                            let (store, anchors) = try await readSources(rows)
                            return .audio(.init(entries: rows, nextCursor: page.nextCursor,
                                scanIncomplete: page.scanIncomplete, scannedCandidates: page.scannedCandidates), store, anchors)
                        }
                        catch { return .audioUnavailable(LiveContextAudioReadFailure(error)) }
                    }
                }
                if !loadOlder && self.includesScreens {
                    group.addTask {
                        do { return .screens(try await loadScreens(screenWindow)) }
                        catch { return .screensUnavailable }
                    }
                }
                for await result in group {
                    guard self.canPublish(generation: generation, epoch: epoch) else {
                        group.cancelAll()
                        return
                    }
                    switch result {
                    case .audio(let page, let storeID, let anchors):
                        if let old = self.pinnedStoreID, old != storeID {
                            self.sourceChanged()
                            group.cancelAll()
                            return
                        }
                        self.pinnedStoreID = storeID
                        if !loadOlder {
                            self.overlapAwaitingHead = false
                            let latest = LiveContextPresentation.latestTranscriptDate(page.entries)
                            if self.latestTranscriptAt != latest { self.latestTranscriptAt = latest }
                        }
                        var changed = !self.hasPublishedTranscript
                        if loadOlder {
                            self.followingLive = false
                            let additions = page.entries.filter { self.transcriptIndices[$0.id] == nil }
                            if !additions.isEmpty { self.transcripts += additions; changed = true }
                            proofRows = additions
                            if wordsOnly {
                                self.conversationCursor = page.nextCursor
                            } else {
                                if self.conversationCursor == cursor || page.nextCursor == nil {
                                    self.conversationCursor = page.nextCursor
                                }
                                self.nextCursor = page.nextCursor
                                self.audioScanIncomplete = page.scanIncomplete
                            }
                        } else if replaceVisible {
                            if self.interval != audioWindow { self.interval = audioWindow }
                            if self.transcripts != page.entries {
                                let priorIndices = self.transcriptIndices
                                let priorRows = self.transcripts
                                proofRows = page.entries.filter { row in
                                    priorIndices[row.id].map { priorRows[$0] != row } ?? true
                                }
                                self.transcripts = page.entries
                                let revisedIDs = Set(proofRows.map(\.id))
                                self.recordingReferences.removeAll { self.transcriptIndices[$0.rowID] == nil || revisedIDs.contains($0.rowID) }
                                changed = true
                            }
                            let current = anchors.filter { self.transcriptIndices[$0.key] != nil }
                            if current != self.conversationAnchors { self.conversationAnchors = current; changed = true }
                            if self.retryHeadReferences { proofRows = page.entries }
                            self.nextCursor = page.nextCursor
                            self.conversationCursor = page.nextCursor
                            self.audioScanIncomplete = page.scanIncomplete
                            self.hasNewerContent = false
                        } else {
                            let revision = self.refreshPinnedRows(from: page.entries, anchors: anchors)
                            proofRows = revision.rows
                            changed = changed || revision.changed
                            if let head = page.entries.first,
                               self.transcripts.first.map({ head.startTime >= $0.startTime }) ?? true,
                               self.transcriptIndices[head.id] == nil,
                               self.revokedPinnedRows[head.id] == nil,
                               !self.revokedPinnedRows.values.contains(where: { $0.isSuccessor(head, anchors[head.id]) }) {
                                self.hasNewerContent = true
                            }
                        }
                        if loadOlder || !replaceVisible {
                            for (key, anchor) in anchors where self.transcriptIndices[key] != nil && self.conversationAnchors[key] != anchor {
                                self.conversationAnchors[key] = anchor
                                changed = true
                            }
                        }
                        if !wordsOnly { self.recordAudioReadOutcome(nil) }
                        if changed || self.speakerProjectionChanged(in: window) { self.projectTranscript() }
                    case .audioUnavailable(let failure):
                        if wordsOnly { self.earlierConversationFailed = true }
                        else { self.recordAudioReadOutcome(failure) }
                    case .screens(let page):
                        self.screens = Array(page.rows.prefix(Self.maximumScreens))
                        self.screensHaveMore = page.hasMore || page.rows.count > Self.maximumScreens
                        if self.followingLive || self.selectedScreenID == nil { self.selectedScreenID = self.screens.first?.id }
                        self.screenReadRevision &+= 1
                        self.screenError = nil
                    case .screensUnavailable:
                        self.screens = []
                        self.screenReadRevision &+= 1
                        self.screenError = "Recorded screens could not be read."
                    }
                    if !self.presentationReady { self.presentationReady = true }
                    self.scheduleOverlapVerification()
                }
            }
            guard self.canPublish(generation: generation, epoch: epoch) else { return }
            if !self.followingLive, !self.revokedPinnedRows.isEmpty {
                proofRows += await self.restorePinnedPage(generation: generation, epoch: epoch)
                guard self.canPublish(generation: generation, epoch: epoch) else { return }
            }
            // Optional enrichment starts only after both structured core children
            // have joined; cancellation never abandons a reader or starts a rival.
            if readSpeakers { do {
                let page = try await self.loadSpeakers(audioWindow, speakerBefore)
                guard self.canPublish(generation: generation, epoch: epoch) else { return }
                let changed: Bool
                if loadOlder {
                    let existing = Set(self.speakers.map(\.jobID))
                    let additions = page.items.filter { !existing.contains($0.jobID) }
                    changed = !additions.isEmpty
                    if changed { self.speakers += additions }
                    self.speakerCursor = page.nextCursor
                } else if replaceVisible {
                    changed = self.speakers.count != page.items.count ||
                        !zip(self.speakers, page.items).allSatisfy(Self.sameSpeaker)
                    if changed { self.speakers = page.items }
                    self.speakerCursor = page.nextCursor
                } else {
                    changed = self.refreshPinnedSpeakers(from: page.items)
                }
                self.speakerCoverageIncomplete = page.incomplete
                self.speakerError = nil
                if changed || self.speakerProjectionChanged(in: window) { self.projectTranscript() }
            } catch {
                guard self.canPublish(generation: generation, epoch: epoch) else { return }
                self.speakerError = "Saved speaker turns could not be refreshed. Original recordings remain available."
            } }
            for (job, expected) in self.pendingSpeakerReads.prefix(16) {
                do {
                    let current = try await self.readSpeaker(job)
                    guard self.canPublish(generation: generation, epoch: epoch) else { return }
                    self.pendingSpeakerReads.removeValue(forKey: job)
                    if let current, current.jobID == job, current.nativeStoreID == expected.store,
                       current.enhancement.captureTrack == expected.track, current.firstPassSourceIdentity == expected.source,
                       !self.speakers.contains(where: { $0.jobID == job }) {
                        self.speakers.append(current)
                        self.projectTranscript()
                    }
                } catch {
                    guard self.canPublish(generation: generation, epoch: epoch) else { return }
                    self.speakerError = "A speaker correction is waiting to refresh."
                }
            }
            // Only eligible first-pass text can ever collapse into an exact
            // original disclosure. Pending recordings need no deduplication proof.
            proofRows = proofRows.filter { $0.transcriptionPass == 1 && LiveTranscriptFeed.readableWords($0.text) != nil }
            if !proofRows.isEmpty {
                let proofs = try? await self.referenceRecordings(proofRows)
                guard self.canPublish(generation: generation, epoch: epoch) else { return }
                if !loadOlder && replaceVisible { self.retryHeadReferences = proofs == nil }
                if let proofs {
                    let refreshedIDs = Set(proofRows.map(\.id))
                    let current = proofs.filter { refreshedIDs.contains($0.rowID) }
                    if self.recordingReferences.filter({ refreshedIDs.contains($0.rowID) }) != current {
                        self.recordingReferences.removeAll { refreshedIDs.contains($0.rowID) }
                        self.recordingReferences += current
                        self.projectTranscript()
                    }
                }
            }
            if loadOlder, self.canPublish(generation: generation, epoch: epoch) {
                await self.recordOlderPage(max(0, self.transcripts.count - countBefore), self.audioError != nil || self.speakerError != nil)
            }
        }
        task = owned; taskID = id; taskGeneration = generation; taskContinuation = continuation
        await withTaskCancellationHandler { await owned.value } onCancel: { owned.cancel() }
    }

    /// Called only by visible trailing rows/the lazy footer. Duplicate visible
    /// rows share one continuation; hiding or changing scope cancels its owner.
    func loadOlderIfNeeded(near itemID: String? = nil) async {
        guard !Task.isCancelled, active, presentationReady,
              (nextCursor != nil && audioError == nil) || (speakerCursor != nil && speakerError == nil) else { return }
        if let itemID, !transcriptItems.suffix(10).contains(where: { $0.id == itemID }) { return }
        pauseFollowing()
        await refresh(loadOlder: true)
    }

    /// A page ending in a quiet stretch, a duplicate of the initial jump, or
    /// a hidden sound cue is not progress for the reader. Bound retries per
    /// gesture and leave a usable continuation if the disk is still busy.
    func loadEarlierConversation() async {
        guard active, presentationReady, !Task.isCancelled, !loadingEarlierConversation,
              canLoadEarlierConversation else { return }
        pauseFollowing()
        let token = generation, epoch = sourceEpoch
        loadingEarlierConversation = true
        earlierConversationFailed = false
        defer { if token == generation { loadingEarlierConversation = false } }
        let priorCount = conversationReading.savedCount
        let priorLast = conversationReading.lastSavedID
        for _ in 0..<6 {
            let audio = usesWordPages ? conversationCursor : nextCursor
            let speaker = speakerCursor
            await refresh(now: Date(), continuation: usesWordPages ? .conversation : .recordings)
            guard canPublish(generation: token, epoch: epoch), presentationReady, !earlierConversationFailed,
                  canLoadEarlierConversation, conversationReading.savedCount <= priorCount,
                  conversationReading.lastSavedID == priorLast,
                  audio != (usesWordPages ? conversationCursor : nextCursor) || speaker != speakerCursor else { return }
            await Task.yield()
        }
    }

    /// An explicit request follows the same cursors as scrolling. A quiet day
    /// must never turn opening Live, or asking once, into an archive scan.
    func findEarlierSavedWords() async -> LiveTranscriptFeed.SavedWords? {
        guard active, presentationReady, !Task.isCancelled else { return nil }
        if let words = transcriptFeed.latestSavedWords { return words }

        let owner: Task<LiveTranscriptFeed.SavedWords?, Never>
        let created: Bool
        if let earlierWordsTask {
            owner = earlierWordsTask
            created = false
        } else {
            guard canFindEarlierSavedWords else { return nil }
            pauseFollowing()
            let token = generation, epoch = sourceEpoch
            isFindingEarlierSavedWords = true
            owner = Task { [weak self] in
                guard let self else { return nil }
                defer { self.earlierWordsTask = nil; self.isFindingEarlierSavedWords = false }
                for _ in 0..<3 {
                    guard self.canPublish(generation: token, epoch: epoch), self.canFindEarlierSavedWords else { return nil }
                    let audio = self.nextCursor, speaker = self.speakerCursor
                    let readingAudio = audio != nil && self.audioError == nil
                    let readingSpeakers = speaker != nil && self.speakerError == nil
                    await self.refresh(loadOlder: true)
                    guard self.canPublish(generation: token, epoch: epoch), self.presentationReady else { return nil }
                    if let words = self.transcriptFeed.latestSavedWords { return words }
                    guard !(readingAudio && self.audioError != nil), !(readingSpeakers && self.speakerError != nil),
                          self.nextCursor != audio || self.speakerCursor != speaker else { return nil }
                    await Task.yield()
                }
                return nil
            }
            earlierWordsTask = owner
            created = true
        }
        let token = generation, epoch = sourceEpoch
        let found = await withTaskCancellationHandler { await owner.value } onCancel: { if created { owner.cancel() } }
        guard canPublish(generation: token, epoch: epoch), presentationReady, found == transcriptFeed.latestSavedWords else { return nil }
        return found
    }

    private nonisolated static func hasSavedWords(_ row: AudioTranscription) -> Bool {
        ConversationReading.spokenWords(row.text) != nil && LiveTranscriptFeed.savedWords(in: .recording(row)) != nil
    }

    /// Find a readable edge with the status index, then read its immediate
    /// neighbourhood with the regular reader. Keep the original head cursor.
    private nonisolated static func savedWordHead(
        _ read: @Sendable (DateInterval, AudioContextCursor?, String?) async throws -> AudioContextPage,
        candidates: @Sendable (DateInterval) async throws -> [AudioTranscription],
        interval: DateInterval, excluding headIDs: Set<Int64>
    ) async -> [AudioTranscription] {
        guard let rows = try? await candidates(interval), !Task.isCancelled,
              let latest = rows.first(where: { !headIDs.contains($0.id) && hasSavedWords($0) }) else { return [] }
        let end = min(interval.end, latest.startTime.addingTimeInterval(0.001))
        guard end > interval.start else { return [] }
        let nearby = try? await readAudioPage(read, interval: .init(start: interval.start, end: end), cursor: nil, query: nil)
        var seen = headIDs
        return Array(([latest] + (nearby?.entries ?? [])).filter {
            hasSavedWords($0) && seen.insert($0.id).inserted
        }.prefix(8))
    }

    /// Retry only the typed pre-query mutex admission failure. Other failures
    /// retain their category, and owner cancellation interrupts the short waits.
    private nonisolated static func readAudioPage(
        _ read: @Sendable (DateInterval, AudioContextCursor?, String?) async throws -> AudioContextPage,
        interval: DateInterval, cursor: AudioContextCursor?, query: String?
    ) async throws -> AudioContextPage {
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                let page = try await read(interval, cursor, query)
                try Task.checkCancellation()
                return page
            } catch AudioContextReadError.connectionBusy where retries < 2 {
                retries += 1
                try await Task.sleep(for: .milliseconds(retries == 1 ? 50 : 150))
            }
        }
    }

    private func recordAudioReadOutcome(_ failure: LiveContextAudioReadFailure?) {
        audioError = failure?.message
        guard failure != lastAudioReadFailure else { return }
        lastAudioReadFailure = failure
        // Fixed categories only: no error strings, SQL, source identities,
        // recorded content or recording times enter diagnostics.
        if let failure { Log.warning("live_audio_read category=\(failure.rawValue)", category: .ui) }
        else { Log.info("live_audio_read category=recovered", category: .ui) }
    }

    private func canPublish(generation: UInt64, epoch: UInt64) -> Bool {
        active && self.generation == generation && sourceEpoch == epoch && !Task.isCancelled
    }

    /// Registration belongs to the same owner as reads, so hiding during an
    /// awaited provider acquisition cannot install a late observer.
    private func observeSources(generation: UInt64, epoch: UInt64) async -> Bool {
        if speakerObservationOwner == nil, let speakerChanges {
            do {
                let owner = try await speakerChanges()
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                speakerObservationID = try owner.addSpeakerChangeObserver(invalidate: { [weak self] change in
                    Task { @MainActor [weak self] in self?.speakerChanged(change) }
                })
                speakerObservationOwner = owner
            } catch {
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                withholdForMissingSourceObserver()
                return false
            }
        }
        if observationOwner == nil, let sourceChanges {
            do {
                let owner = try await sourceChanges()
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                observationID = try owner.subscribeSourceChanges { [weak self] change in
                    Task { @MainActor [weak self] in self?.nativeSourceChanged(change) }
                }
                observationOwner = owner
            } catch {
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                withholdForMissingSourceObserver()
                return false
            }
        }
        return canPublish(generation: generation, epoch: epoch)
    }

    private func withholdForMissingSourceObserver() {
        // A configured observer is part of the native admission fence, including
        // the companion observer that forwards source changes in production.
        // Preserve the reading snapshot behind the gate for a verified retry.
        presentationReady = false
        needsResumeValidation = hasPublishedTranscript || !transcripts.isEmpty || !speakers.isEmpty ||
            selectedExternalAudio != nil || selectedTurn != nil
        audioError = "Source updates could not be connected. Retry to verify and reopen this history."
    }

    private func revalidateRetainedPresentation(generation: UInt64, epoch: UInt64) async -> Bool {
        do {
            var validRows: [AudioTranscription] = []
            var changedRows: Set<Int64> = []
            for row in transcripts {
                let current = try await readEntry(row.id)
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                if let current, LiveContextPresentation.sameRecordedInterval(current, row) {
                    validRows.append(current)
                    if current != row { changedRows.insert(row.id) }
                }
            }
            var external = selectedExternalAudio
            if let retained = external {
                let current = try await readEntry(retained.id)
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                if current.map({ LiveContextPresentation.sameRecording($0, retained) }) != true { external = nil }
            }
            var validSpeakers: [CompanionSpeakerPresentation] = []
            var speakerRevised = false
            var currentSpeakers: [String: CompanionSpeakerPresentation] = [:]
            var checkedJobs = Set<String>()
            for speaker in speakers {
                // One canonical App lookup validates the complete bounded job,
                // including every turn's correction revision, not just turn zero.
                let current = try await readSpeaker(speaker.jobID)
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                checkedJobs.insert(speaker.jobID)
                if let current {
                    currentSpeakers[speaker.jobID] = current
                    if Self.sameSpeakerSource(current, speaker) {
                        validSpeakers.append(current)
                        if !Self.sameSpeaker(current, speaker) { speakerRevised = true }
                    }
                }
            }
            var turn = selectedTurn
            if let retained = turn {
                let jobID = retained.reference.jobID
                if !checkedJobs.contains(jobID) {
                    let current = try await readSpeaker(jobID)
                    guard canPublish(generation: generation, epoch: epoch) else { return false }
                    currentSpeakers[jobID] = current
                }
                guard canPublish(generation: generation, epoch: epoch) else { return false }
                let current = currentSpeakers[jobID]
                let index = retained.reference.turnIndex
                if current?.turnReferences.contains(retained.reference) != true ||
                    current?.enhancement.turns.indices.contains(index) != true ||
                    current?.enhancement.turns[index] != retained.turn ||
                    current?.firstPassText != retained.firstPassText ||
                    current?.firstPassSourceIdentity != retained.firstPassSourceIdentity ||
                    current?.firstPassReferences != retained.firstPassReferences {
                    turn = nil
                }
            }
            let removed = validRows.count != transcripts.count || validSpeakers.count != speakers.count ||
                (selectedExternalAudio != nil && external == nil) || (selectedTurn != nil && turn == nil)
            if validRows.count != transcripts.count || !changedRows.isEmpty { latestTranscriptAt = LiveContextPresentation.latestTranscriptDate(validRows) }
            transcripts = validRows; speakers = validSpeakers
            selectedExternalAudio = external; selectedTurn = turn
            if let selectedAudioID, !validRows.contains(where: { $0.id == selectedAudioID }), external?.id != selectedAudioID {
                self.selectedAudioID = nil
            }
            let retainedIDs = Set(validRows.map(\.id))
            conversationAnchors = conversationAnchors.filter { retainedIDs.contains($0.key) && !changedRows.contains($0.key) }
            recordingReferences.removeAll { !retainedIDs.contains($0.rowID) || changedRows.contains($0.rowID) }
            if removed {
                sourceInvalidationRevision &+= 1
                selectedScreenID = nil; screens = []
                speakerCoverageIncomplete = true
                speakerError = "Some saved context changed while Live was hidden. Return to live to reload it."
            }
            if removed || speakerRevised || !changedRows.isEmpty { projectTranscript() }
            return true
        } catch {
            guard canPublish(generation: generation, epoch: epoch) else { return false }
            audioError = "Saved context could not be verified. Retry before reopening this history."
            return false
        }
    }

    private static func sameSpeakerSource(_ lhs: CompanionSpeakerPresentation, _ rhs: CompanionSpeakerPresentation) -> Bool {
        lhs.jobID == rhs.jobID && lhs.nativeStoreID == rhs.nativeStoreID &&
        lhs.enhancement.captureTrack == rhs.enhancement.captureTrack && lhs.firstPassSourceIdentity == rhs.firstPassSourceIdentity
    }

    private static func sameSpeaker(_ lhs: CompanionSpeakerPresentation, _ rhs: CompanionSpeakerPresentation) -> Bool {
        lhs.jobID == rhs.jobID && lhs.nativeStoreID == rhs.nativeStoreID &&
        lhs.firstPassText == rhs.firstPassText && lhs.firstPassSourceIdentity == rhs.firstPassSourceIdentity &&
        lhs.enhancement == rhs.enhancement && lhs.corrections == rhs.corrections && lhs.wordingSnapshot == rhs.wordingSnapshot &&
        lhs.firstPassReferences == rhs.firstPassReferences && lhs.turnReferences == rhs.turnReferences &&
        lhs.sourceDependencies == rhs.sourceDependencies && lhs.processingStage == rhs.processingStage &&
        lhs.wordingRevisions == rhs.wordingRevisions && lhs.linkedVoices == rhs.linkedVoices &&
        lhs.pendingWording == rhs.pendingWording && lhs.turnSamples == rhs.turnSamples
    }

    private func refreshPinnedRows(from page: [AudioTranscription], anchors: [Int64: ConversationAudioAnchor])
        -> (rows: [AudioTranscription], changed: Bool) {
        let potentialChanges = page.filter { current in
            if let index = transcriptIndices[current.id] { return transcripts[index] != current }
            guard let anchor = anchors[current.id], retainedRecordingClocks.contains(RecordingClock(anchor)) else { return false }
            return LiveTranscriptFeed.readableWords(current.text) != nil
        }
        guard !potentialChanges.isEmpty else { return ([], false) }
        let head = Dictionary(page.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let successors = potentialChanges.compactMap { row -> (clock: RecordingClock, row: AudioTranscription)? in
            guard transcriptIndices[row.id] == nil, let anchor = anchors[row.id] else { return nil }
            return (RecordingClock(anchor), row)
        }
        let successorsByClock = Dictionary(grouping: successors, by: \.clock)
        var revised: [AudioTranscription] = []
        var changed = false
        let updated = transcripts.compactMap { retained -> AudioTranscription? in
            let current: AudioTranscription
            if let refreshed = head[retained.id] {
                guard refreshed != retained else { return retained }
                current = refreshed
            } else if let original = conversationAnchors[retained.id], let successors = successorsByClock[RecordingClock(original)] {
                let slot = PinnedRecording(retained, anchor: original, passageID: conversationReading.recordingPassageIDs[retained.id])
                let matches = successors.filter { slot.isSuccessor($0.row, anchors[$0.row.id]) }
                guard matches.count == 1, let replacement = matches.first?.row,
                      !revised.contains(where: { $0.id == replacement.id }) else { return retained }
                // A committed pass may allocate a new row. Only the identical
                // store, track, generation and sample extent can take its slot.
                conversationAnchors.removeValue(forKey: retained.id)
                recordingReferences.removeAll { $0.rowID == retained.id }
                if selectedAudioID == retained.id { selectedAudioID = replacement.id; selectedScreenID = nil; screens = [] }
                restoredPassageIDs[replacement.id] = slot.passageID
                revised.append(replacement)
                changed = true
                return replacement
            } else { return retained }
            changed = true
            conversationAnchors.removeValue(forKey: retained.id)
            recordingReferences.removeAll { $0.rowID == retained.id }
            guard LiveContextPresentation.sameRecordedInterval(current, retained) else {
                if selectedAudioID == retained.id { selectedAudioID = nil; selectedScreenID = nil; screens = [] }
                return nil
            }
            revised.append(current)
            return current
        }
        if changed { transcripts = updated }
        return (revised, changed)
    }

    private func refreshPinnedSpeakers(from page: [CompanionSpeakerPresentation]) -> Bool {
        guard !page.isEmpty else { return false }
        var known = Dictionary(speakers.enumerated().map { ($0.element.jobID, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var changed = false
        for current in page {
            if let index = known[current.jobID], Self.sameSpeakerSource(current, speakers[index]) {
                if !Self.sameSpeaker(current, speakers[index]) { speakers[index] = current; changed = true }
            } else if current.hasMatchingTrackReferences,
                      current.firstPassReferences.allSatisfy(recordingReferences.contains) {
                // This is a newer reading of words already on the pinned page.
                // Other newly arriving turns wait behind Return to live.
                if let index = known[current.jobID] { speakers[index] = current }
                else { known[current.jobID] = speakers.count; speakers.append(current) }
                changed = true
            } else { hasNewerContent = true }
        }
        return changed
    }

    private func speakerProjectionChanged(in window: DateInterval) -> Bool {
        guard !speakers.isEmpty, let previous = projectedInterval, previous != window else { return false }
        return speakers.contains { speaker in
            let source = speaker.enhancement.sourceIdentity
            guard source.isValid else { return false }
            let origin = source.approximateOrigin.addingTimeInterval(Double(source.startSample) / Double(source.sampleRate))
            return speaker.enhancement.turns.contains { turn in
                guard turn.start.isFinite, turn.end.isFinite else { return false }
                let start = origin.addingTimeInterval(turn.start), end = origin.addingTimeInterval(turn.end)
                return (start < previous.end && end > previous.start) != (start < window.end && end > window.start)
            }
        }
    }

    private func projectTranscript() {
        guard let interval else { transcriptFeed = LiveTranscriptFeed(); conversationReading = ConversationReading(); return }
        let projection = LiveTranscriptProjection.make(recordings: transcripts, speakers: speakers, interval: interval,
            recordingReferences: recordingReferences,
            maximumTurns: max(500, speakers.reduce(0) { $0 + $1.enhancement.turns.count }))
        transcriptFeed = LiveTranscriptFeed(items: projection.items, previous: transcriptFeed)
        retainedRecordingClocks = Set(conversationAnchors.values.map(RecordingClock.init))
        projectedInterval = interval
        projectConversation()
        turnsTruncated = projection.truncated
        hasPublishedTranscript = true
        transcriptRevision &+= 1
    }

    // A second ending can arrive before its audio comparison finishes. Only
    // annotate that arrival. Never merge text, move a playback target or start
    // a new comparison merely to suppress a duplicate.
    @Published private var initialEndingCheck: UUID?

    func comparingNewEnding(in rows: ConversationPassages) -> UUID? {
        guard let id = initialEndingCheck, let check = overlapVerification,
              id == check.id, !check.task.isCancelled, active, presentationReady, followingLive,
              !overlapAwaitingHead, check.candidate.allowsCurrentComparison, rows.count >= 2 else { return nil }
        let later = rows[0], earlier = rows[1], match = check.candidate
        guard !later.isLive, !earlier.isLive, later.speaker == nil, earlier.speaker == nil,
              later.item?.recording?.id == match.laterRowID,
              earlier.item?.recording?.id == match.earlierRowID,
              visibleConversationPassages.contains(earlier.id),
              match.matchesShortReading(later.text, earlier: false),
              match.matchesShortReading(earlier.text, earlier: true) else { return nil }
        return id
    }

    private func clearPageEndings(onlyExpired: Bool = false) {
        for id in Array(conversationAnchors.keys) {
            guard let receipt = conversationAnchors[id]?.checkedEnding,
                  !onlyExpired || receipt.candidate == nil else { continue }
            conversationAnchors[id]?.checkedEnding = nil
        }
    }

    private func projectConversation() {
        let prior = conversationReading
        conversationReading = ConversationReading(feed: transcriptFeed, anchors: conversationAnchors,
            previous: prior, restoredPassageIDs: restoredPassageIDs,
            overlapProofs: overlapResults.compactMap { $0.result.proof },
            preferredPassageID: followingLive ? nil : pinnedReadingID)
        restoredPassageIDs.removeAll(keepingCapacity: true)
        overlapResults.removeAll { !isCurrentOverlap($0.candidate) }
        scheduleOverlapVerification()
        if followingLive, let check = overlapVerification, !check.task.isCancelled,
           check.candidate.shortReading != nil, !prior.recordingPassageIDs.isEmpty,
           prior.recordingPassageIDs[check.candidate.laterRowID] == nil,
           let earlier = prior.recordingPassageIDs[check.candidate.earlierRowID],
           visibleConversationPassages.contains(earlier) {
            initialEndingCheck = check.id
        }
    }

    /// The lazy Conversation rows are the source of demand. The retained
    /// transcript can contain many pages outside the reading viewport.
    func noteVisibleConversationPassage(_ id: String, visible: Bool) {
        guard verifyConversationOverlap != nil else { return }
        if visible {
            guard active, !visibleConversationPassages.contains(id) else { return }
            if visibleConversationPassages.count == 32 { visibleConversationPassages.removeFirst() }
            visibleConversationPassages.append(id)
        } else {
            visibleConversationPassages.removeAll { $0 == id }
        }
        scheduleOverlapVerification()
    }

    private func clearOverlapVerification() {
        if initialEndingCheck != nil { initialEndingCheck = nil }
        overlapVerification?.task.cancel()
        cancelOverlapRetry()
        visibleConversationPassages.removeAll()
        overlapResults.removeAll()
        overlapAwaitingHead = false
    }

    private func isCurrentOverlap(_ candidate: ConversationOverlapCandidate) -> Bool {
        guard let passageID = conversationReading.recordingPassageIDs[candidate.earlierRowID] else { return false }
        return conversationReading.overlapCandidates(forPassageID: passageID).contains(candidate)
    }

    private func visibleOverlaps() -> [ConversationOverlapCandidate] {
        guard active, presentationReady, !overlapAwaitingHead, !visibleConversationPassages.isEmpty else { return [] }
        let selected = selectedAudioID.flatMap { conversationReading.recordingPassageIDs[$0] }
        let prioritised = [selected, pinnedReadingID].compactMap { $0 }.filter(visibleConversationPassages.contains)
        var result: [ConversationOverlapCandidate] = []
        for id in prioritised + visibleConversationPassages.reversed() {
            for candidate in conversationReading.overlapCandidates(forPassageID: id) where !result.contains(candidate) {
                result.append(candidate)
            }
        }
        return result
    }

    private func scheduleOverlapVerification() {
        guard let verifyConversationOverlap else { return }
        let visible = visibleOverlaps()
        if let operation = overlapVerification {
            if !visible.contains(operation.candidate) {
                operation.task.cancel()
                if initialEndingCheck == operation.id { initialEndingCheck = nil }
            }
            return
        }
        let now = ContinuousClock.now
        var nextRetry: ContinuousClock.Instant?
        for candidate in visible {
            let attempts: Int
            switch overlapResults.first(where: { $0.candidate == candidate })?.result {
            case nil: attempts = 0
            case .deferred(let count, let retryAfter, let waitsForCapacity) where count < 3 || waitsForCapacity:
                if now < retryAfter {
                    nextRetry = min(nextRetry ?? retryAfter, retryAfter)
                    continue
                }
                attempts = count
            default: continue
            }
            cancelOverlapRetry()
            let id = UUID()
            let task = Task(priority: .utility) { [weak self] in
                let result: OverlapResult
                do {
                    try Task.checkCancellation()
                    guard candidate.allowsCurrentComparison else { throw CancellationError() }
                    if let proof = try await verifyConversationOverlap(candidate), proof.candidate == candidate {
                        result = .verified(proof)
                    } else { result = .rejected }
                } catch {
                    // The capture governor may cancel its permit while the
                    // view still needs the answer. Wait for quiet without
                    // rereading the transcript or competing with live speech.
                    let waitsForCapacity: Bool
                    switch error {
                    case ConversationOverlapVerificationError.deferred, is CancellationError: waitsForCapacity = true
                    default: waitsForCapacity = false
                    }
                    let delay = [3, 8, 20, 30][attempts]
                    result = .deferred(attempts: min(3, attempts + 1), retryAfter: ContinuousClock.now + .seconds(delay),
                                       waitsForCapacity: waitsForCapacity)
                }
                self?.finishOverlapVerification(id: id, candidate: candidate, result: result)
            }
            overlapVerification = (id, candidate, task)
            return
        }
        if overlapRetry?.deadline == nextRetry { return }
        cancelOverlapRetry()
        guard let nextRetry else { return }
        let timer = Task(priority: .utility) { [weak self] in
            do { try await ContinuousClock().sleep(until: nextRetry, tolerance: .milliseconds(100)) }
            catch { return }
            guard let self, self.overlapRetry?.deadline == nextRetry, !Task.isCancelled else { return }
            self.overlapRetry = nil
            self.scheduleOverlapVerification()
        }
        overlapRetry = (nextRetry, timer)
    }

    private func cancelOverlapRetry() {
        overlapRetry?.task.cancel()
        overlapRetry = nil
    }

    private func finishOverlapVerification(id: UUID, candidate: ConversationOverlapCandidate, result: OverlapResult) {
        guard overlapVerification?.id == id else { return }
        overlapVerification = nil
        if initialEndingCheck == id { initialEndingCheck = nil }
        defer { scheduleOverlapVerification() }
        guard !Task.isCancelled, visibleOverlaps().contains(candidate) else { return }
        overlapResults.removeAll { $0.candidate == candidate }
        let evicted = overlapResults.count == 64 ? overlapResults.removeFirst().result : nil
        overlapResults.append((candidate, result))
        if result.proof != nil || evicted?.proof != nil { projectConversation() }
    }

    private static func dependencies(for row: AudioTranscription) -> NativeSourceDependencies {
        .init(targets: Set([NativeSourceTarget.audioRow(row.id)] +
            [row.audioPath, row.batchAudioPath].compactMap { $0.map(NativeSourceTarget.audioBatch) }))
    }

    private func nativeSourceChanged(_ change: NativeSourceMutation) {
        sourceEpoch &+= 1
        task?.cancel() // Every mutation fences reads already in progress.
        guard active else { return }
        if change.dependencies.all { clearRevokedSources(); return }
        func affectsOverlap(_ candidate: ConversationOverlapCandidate) -> Bool {
            [candidate.earlierRowID, candidate.laterRowID].contains { rowID in
                guard let index = transcriptIndices[rowID] else { return true }
                return change.affects(Self.dependencies(for: transcripts[index]))
            }
        }
        if let operation = overlapVerification, affectsOverlap(operation.candidate) { operation.task.cancel() }
        overlapResults.removeAll { affectsOverlap($0.candidate) }
        pendingSpeakerReads = pendingSpeakerReads.filter { !change.affects($0.value.dependencies) }
        let oldAudioCount = transcripts.count, oldSpeakerCount = speakers.count, oldScreenCount = screens.count
        if !followingLive {
            rememberPinned(transcripts.filter { change.affects(Self.dependencies(for: $0)) })
        }
        transcripts.removeAll { change.affects(Self.dependencies(for: $0)) }
        speakers.removeAll { change.affects($0.sourceDependencies) }
        var selectionChanged = false
        if let external = selectedExternalAudio, change.affects(Self.dependencies(for: external)) {
            selectedExternalAudio = nil; selectionChanged = true
        }
        if let selectedAudioID, selectedExternalAudio?.id != selectedAudioID,
           !transcripts.contains(where: { $0.id == selectedAudioID }) {
            self.selectedAudioID = nil; selectionChanged = true
        }
        if let selectedTurn, change.affects(selectedTurn.sourceDependencies) {
            self.selectedTurn = nil; selectionChanged = true
        }
        screens.removeAll { change.affects(.init(targets: [.frame($0.frame.id.value), .segment($0.frame.segmentID.value)])) }
        if selectionChanged { screens = []; selectedScreenID = nil }
        if let selectedScreenID, !screens.contains(where: { $0.id == selectedScreenID }) { self.selectedScreenID = nil }
        let audioChanged = transcripts.count != oldAudioCount || speakers.count != oldSpeakerCount || selectionChanged
        let screensChanged = screens.count != oldScreenCount
        guard audioChanged || screensChanged else { return }
        sourceInvalidationRevision &+= 1
        if audioChanged {
            if transcripts.count != oldAudioCount { latestTranscriptAt = LiveContextPresentation.latestTranscriptDate(transcripts) }
            let retainedIDs = Set(transcripts.map(\.id))
            conversationAnchors = conversationAnchors.filter { retainedIDs.contains($0.key) }
            recordingReferences.removeAll { !retainedIDs.contains($0.rowID) }
            projectTranscript()
        }
        // Scoped screen/OCR writes cannot discard unrelated audio, pagination,
        // the pinned interval or the user's reading position.
        invalidate(clear: false)
    }

    private func speakerChanged(_ change: CompanionSpeakerChange) {
        switch change {
        case .source(let mutation): nativeSourceChanged(mutation)
        case .all: nativeSourceChanged(.all)
        case .correction(let jobID, let speakerID):
            sourceEpoch &+= 1; task?.cancel()
            guard active else { return }
            let affected = speakers.first { $0.jobID == jobID && $0.enhancement.turns.contains { $0.speakerID == speakerID } }
            let selectedAffected = selectedTurn?.reference.jobID == jobID
            guard affected != nil || selectedAffected else { return }
            if let affected {
                pendingSpeakerReads[jobID] = PendingSpeakerRead(store: affected.nativeStoreID, track: affected.enhancement.captureTrack,
                    source: affected.firstPassSourceIdentity, dependencies: affected.sourceDependencies)
            }
            speakers.removeAll { $0.jobID == jobID }
            if selectedAffected { selectedTurn = nil; selectedScreenID = nil; screens = [] }
            sourceInvalidationRevision &+= 1
            projectTranscript()
            invalidate(clear: false)
        }
    }

    func resetForAudioPrivacy() {
        invalidate(clear: true)
        conversation.resetForAudioPrivacy()
        guard active else { return }
        Task { await refresh(forceAfterJoin: true) }
    }

    private func clearRevokedSources() {
        let retainedInterval = interval, pinned = !followingLive && hasPublishedTranscript
        if pinned { rememberPinned(transcripts) }
        let pending = revokedPinnedRows, visible = pinnedReadingID, store = pinnedStoreID
        let audioCursor = nextCursor, wordCursor = conversationCursor, turnCursor = speakerCursor
        var jobs = pendingSpeakerReads
        if pinned {
            for speaker in speakers {
                jobs[speaker.jobID] = PendingSpeakerRead(store: speaker.nativeStoreID, track: speaker.enhancement.captureTrack,
                    source: speaker.firstPassSourceIdentity, dependencies: speaker.sourceDependencies)
            }
        }
        sourceInvalidationRevision &+= 1; invalidate(clear: true)
        interval = retainedInterval
        if pinned {
            revokedPinnedRows = pending; pinnedReadingID = visible; pinnedStoreID = store
            nextCursor = audioCursor; conversationCursor = wordCursor; speakerCursor = turnCursor; pendingSpeakerReads = jobs
            hasPublishedTranscript = true
        }
    }

    private func clearPinnedRecovery() {
        revokedPinnedRows.removeAll(); pinnedScan = nil; restoredPassageIDs.removeAll()
        pinnedReadingID = nil
    }

    private func rememberPinned(_ rows: [AudioTranscription]) {
        guard !rows.isEmpty else { return }
        let aliases = conversationReading.recordingPassageIDs
        for row in rows {
            revokedPinnedRows[row.id] = PinnedRecording(row, anchor: conversationAnchors[row.id], passageID: aliases[row.id])
        }
    }

    /// One keyset read per refresh. Only previously displayed rows are candidates,
    /// starting around the paragraph on screen. A timestamp narrows the query;
    /// only the exact recording identity or verified source samples admit words.
    private func restorePinnedPage(generation: UInt64, epoch: UInt64) async -> [AudioTranscription] {
        do {
            if pinnedScan == nil {
                let pending = revokedPinnedRows.values.sorted { $0.start > $1.start || ($0.start == $1.start && $0.id > $1.id) }
                guard !pending.isEmpty, let interval else { return [] }
                let limit = Self.audioPageSize / 2
                let index = pinnedReadingID.flatMap { wanted in pending.firstIndex { $0.passageID == wanted } } ?? 0
                let first = max(0, min(index - limit / 2, pending.count - limit))
                let group = pending[first..<min(pending.count, first + limit)]
                guard let oldest = group.last?.start, let latest = group.map(\.end).max() else { return [] }
                let from = max(interval.start, oldest.addingTimeInterval(-0.002))
                let to = min(interval.end, latest.addingTimeInterval(0.002))
                guard from < to else { for slot in group { revokedPinnedRows.removeValue(forKey: slot.id) }; return [] }
                pinnedScan = PinnedScan(ids: group.map(\.id), interval: DateInterval(start: from, end: to), cursor: nil)
            }
            guard let scan = pinnedScan else { return [] }
            let page = try await Self.readAudioPage(loadAudio, interval: scan.interval, cursor: scan.cursor, query: query.isEmpty ? nil : query)
            let (store, anchors) = try await readConversationSources(page.entries)
            guard canPublish(generation: generation, epoch: epoch) else { return [] }
            guard pinnedStoreID == store else { sourceChanged(); return [] }
            var refreshed = [AudioTranscription]()
            var accepted = Set(transcripts.map(\.id))
            let expected = scan.ids.compactMap { revokedPinnedRows[$0] }
            for slot in expected {
                let row: AudioTranscription
                if let original = page.entries.first(where: slot.isOriginal) { row = original }
                else {
                    // A second matching replacement beyond an unfinished page
                    // would make the successor ambiguous.
                    guard page.nextCursor == nil, scan.cursor == nil else { continue }
                    let matches = page.entries.filter { slot.isSuccessor($0, anchors[$0.id]) }
                    guard matches.count == 1, let revised = matches.first,
                          expected.filter({ $0.isSuccessor(revised, anchors[revised.id]) }).count == 1 else { continue }
                    row = revised
                }
                revokedPinnedRows.removeValue(forKey: slot.id)
                guard accepted.insert(row.id).inserted else { continue }
                conversationAnchors[row.id] = anchors[row.id]
                restoredPassageIDs[row.id] = slot.passageID
                refreshed.append(row)
            }
            if page.nextCursor == nil || scan.ids.allSatisfy({ revokedPinnedRows[$0] == nil }) {
                for id in scan.ids { revokedPinnedRows.removeValue(forKey: id) }
                pinnedScan = nil
            } else { pinnedScan?.cursor = page.nextCursor }
            if !refreshed.isEmpty {
                transcripts += refreshed
                transcripts.sort {
                    if $0.startTime != $1.startTime { return $0.startTime > $1.startTime }
                    return $0.endTime == $1.endTime ? $0.id > $1.id : $0.endTime > $1.endTime
                }
                projectTranscript()
            }
            return refreshed
        } catch {
            if canPublish(generation: generation, epoch: epoch) { recordAudioReadOutcome(LiveContextAudioReadFailure(error)) }
            return []
        }
    }
}
