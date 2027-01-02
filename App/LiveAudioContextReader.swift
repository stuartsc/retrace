import Database
import Foundation
import Processing
import Shared

/// One reader lifetime owns its pagination identity and its read-only connection.
/// The service container joins active reads before releasing the recording store.
public actor LiveAudioContextReader: PendingAudioQueueReading, AutomaticAudioReviewReading {
    private let openConnection: @Sendable () async throws -> SQLiteConnection
    private let conversationLineage: ConversationAudioLineage?
    private var connection: SQLiteConnection?
    private var queries: AudioTranscriptionQueries?
    private var opening: (id: UUID, task: Task<SQLiteConnection, Error>)?
    private var closed = false
    private var activeReads = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
    private var closeRequestForTesting: (@Sendable () -> Void)?
    func setCloseRequestForTesting(_ request: @escaping @Sendable () -> Void) {
        closeRequestForTesting = request
    }
    #endif

    init(database: DatabaseManager, busyTimeoutMilliseconds: Int32? = nil,
         conversationLineage: ConversationAudioLineage? = nil) {
        self.conversationLineage = conversationLineage
        openConnection = { try await database.makeRecallReadConnection(busyTimeoutMilliseconds: busyTimeoutMilliseconds) }
    }

    init(openConnection: @escaping @Sendable () async throws -> SQLiteConnection) {
        self.conversationLineage = nil
        self.openConnection = openConnection
    }

    public func getContextPage(
        from start: Date, to end: Date, source: AudioSource? = nil,
        limit: Int = 100, before cursor: AudioContextCursor? = nil, query: String? = nil
    ) async throws -> AudioContextPage {
        try beginRead()
        defer { endRead() }
        let reader = try await acquireReader()
        return try await reader.getContextPage(from: start, to: end, source: source,
            limit: limit, before: cursor, query: query)
    }

    /// Word-only continuation of a validated Live page. Details keeps its own
    /// recording cursor, including the original audio between conversations.
    public func getConversationContextPage(
        from start: Date, to end: Date, limit: Int = 100, before cursor: AudioContextCursor
    ) async throws -> AudioContextPage {
        try beginRead()
        defer { endRead() }
        let reader = try await acquireReader()
        return try await reader.getConversationContextPage(from: start, to: end, limit: limit, before: cursor)
    }

    public func getContextEntry(id: Int64) async throws -> AudioTranscription? {
        try beginRead()
        defer { endRead() }
        let reader = try await acquireReader()
        let row = try await reader.getContextEntry(id: id)
        if let row, row.isSpellingRevision, try await !reader.matchesRetainedSpellingRevision(row) { return nil }
        return row
    }

    public func getRecentSavedWordCandidates(from start: Date, to end: Date) async throws -> [AudioTranscription] {
        try beginRead()
        defer { endRead() }
        let reader = try await acquireReader()
        return try await reader.getRecentSavedWordCandidates(from: start, to: end)
    }

    /// Bounded recording rows for the transcript panel, read on this reader's
    /// own read-only connection so they never queue behind the writer's mutex.
    public func getTranscriptions(from start: Date, to end: Date, limit: Int,
                                  includeActivityRows: Bool) async throws -> [AudioTranscription] {
        try beginRead()
        defer { endRead() }
        let reader = try await acquireReader()
        return try await reader.getTranscriptions(from: start, to: end, limit: limit,
            includeActivityRows: includeActivityRows)
    }

    func hasRecoveryRecordingsForReview() async throws -> Bool {
        try await automaticRead { try await $0.hasRecoveryRecordingsForReview() }
    }

    /// Automatic refinement uses a separate instance so it never queues behind
    /// transcript browsing or the canonical writer's connection mutex.
    public func selectAutomaticRefinement(inputPass: Int, scope: AudioTranscriptionQueries.AutomaticRefinementScope,
        cursor: AudioTranscriptionQueries.AutomaticRefinementCandidate?, excluding paths: [String],
        requireNearbyContext: Bool) async throws -> AudioTranscriptionQueries.AutomaticRefinementSelection {
        try await automaticRead {
            try await $0.selectAutomaticRefinement(inputPass: inputPass, scope: scope,
                cursor: cursor, excluding: paths, requireNearbyContext: requireNearbyContext)
        }
    }

    public func automaticRecordingForRefinement(batchAudioPath: String, inputPass: Int) async throws
        -> AudioTranscriptionQueries.RefinementRecording? {
        try await automaticRead {
            try await $0.automaticRecordingForRefinement(batchAudioPath: batchAudioPath, inputPass: inputPass)
        }
    }

    public func automaticNearbyRefinementText(forBatchPath path: String,
        recording: AudioTranscriptionQueries.RefinementRecording) async throws -> String? {
        try await automaticRefinementContext(forBatchPath: path, recording: recording)?.text
    }

    public func automaticRefinementContext(forBatchPath path: String, recording: AudioTranscriptionQueries.RefinementRecording)
        async throws -> AudioTranscriptionQueries.RefinementContext? {
        try await automaticRead { try await $0.automaticRefinementContext(forBatchPath: path, recording: recording) }
    }

    public func automaticPendingRawBatchMatches(_ batch: UntranscribedBatch, isRepair: Bool) async throws -> Bool {
        try await automaticRead { try await $0.automaticPendingRawBatchMatches(batch, isRepair: isRepair) }
    }

    public func pendingRawBatchMatches(_ batch: UntranscribedBatch) async throws -> Bool {
        try await automaticRead { try await $0.pendingRawBatchMatches(batch) }
    }

    /// Each identity check runs on our read connection. Do not borrow an
    /// unrelated transaction from the capture writer or hold a SQLite
    /// transaction across the media read. The writer validates again at commit.
    func readRegisteredRecording(_ batch: UntranscribedBatch, storeID: UUID,
                                 markers: TimelineMarkerService, media: MarkerAudioMediaService) async throws
        -> (manifest: AudioMediaManifest, bytes: Data) {
        try await automaticRead { queries in
            try await WindowedExcerptAudio.readRegistered(batch, storeID: storeID, queries: queries,
                                                          markers: markers, media: media)
        }
    }

    public func getRetainedFirstPassEntry(id: Int64) async throws -> AudioTranscription? {
        try await automaticRead { try await $0.getRetainedFirstPassEntry(id: id) }
    }

    public func selectPendingAudio(_ selection: AudioTranscriptionQueries.PendingAudioSelection) async throws -> UntranscribedBatch? {
        try await automaticRead { try await $0.selectPendingAudio(selection) }
    }

    public func getPendingAudioSummary(limit: Int) async throws -> AudioPreparationStatus {
        try await automaticRead { try await $0.getPendingAudioSummary(limit: limit) }
    }

    /// DataAdapter owns a dedicated instance for these synchronous FTS and
    /// exact-hit reads. Neither a screen cursor nor a Live page uses its handle.
    func withSearchConnection<Value: Sendable>(
        _ read: @Sendable (SQLiteConnection) throws -> Value
    ) async throws -> Value {
        try beginRead()
        defer { endRead() }
        _ = try await acquireReader()
        try Task.checkCancellation()
        guard !closed, let connection else { throw AudioContextReadError.closed }
        return try read(connection)
    }

    private func automaticRead<Value: Sendable>(
        _ operation: (AudioTranscriptionQueries) async throws -> Value
    ) async throws -> Value {
        try BackgroundProcessingContext.checkCancellation()
        try beginRead()
        defer { endRead() }
        let reader = try await acquireReader()
        try BackgroundProcessingContext.checkCancellation()
        guard !closed else { throw AudioContextReadError.closed }
        let result = try await operation(reader)
        try BackgroundProcessingContext.checkCancellation()
        guard !closed else { throw AudioContextReadError.closed }
        return result
    }

    private func acquireReader() async throws -> AudioTranscriptionQueries {
        if let queries { return queries }
        let request: (id: UUID, task: Task<SQLiteConnection, Error>)
        if let opening { request = opening }
        else {
            request = (UUID(), Task { [openConnection] in try await openConnection() })
            opening = request
        }
        let opened: SQLiteConnection
        do { opened = try await request.task.value }
        catch {
            if opening?.id == request.id { opening = nil }
            throw error
        }
        if opening?.id == request.id { opening = nil }
        try Task.checkCancellation()
        guard !closed else { throw AudioContextReadError.closed }
        // An overlapping request can finish opening first. All successful reads
        // must share that first published actor, including its cursor identity.
        if let queries { return queries }
        guard let pointer = opened.getConnection() else { throw AudioContextReadError.closed }
        let reader = AudioTranscriptionQueries(db: pointer, conversationLineage: conversationLineage)
        connection = opened
        queries = reader
        return reader
    }

    private func beginRead() throws {
        try Task.checkCancellation()
        guard !closed else { throw AudioContextReadError.closed }
        activeReads += 1
    }

    private func endRead() {
        activeReads -= 1
        if activeReads == 0 {
            let waiters = closeWaiters
            closeWaiters = []
            waiters.forEach { $0.resume() }
        }
    }

    public func close() async {
        closed = true
        #if DEBUG
        closeRequestForTesting?()
        closeRequestForTesting = nil
        #endif
        opening?.task.cancel()
        if activeReads > 0 {
            await withCheckedContinuation { closeWaiters.append($0) }
        }
        queries = nil
        connection = nil
    }
}
