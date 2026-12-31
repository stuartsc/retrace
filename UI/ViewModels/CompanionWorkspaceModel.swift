import App
import Combine
import Database
import Foundation
import Shared

@MainActor
final class CompanionWorkspaceModel: ObservableObject {
    enum EditScope: Sendable {
        case history(DateInterval)
        case recording(AudioTranscription)
        case job(String, DateInterval?)
    }

    enum WordingEditIssue: Equatable {
        case overlap, unavailable, legacy, empty, tooLong, unsupportedCharacter

        var message: String {
            switch self {
            case .overlap: return "Wording edits are unavailable where speaker turns overlap."
            case .legacy: return "This older recording supports playback and speaker names only."
            case .unavailable: return "This turn’s exact audio range is unavailable for editing."
            case .empty: return "Enter words to save the edit."
            case .tooLong: return "This edit exceeds 8 KB. Shorten it before saving."
            case .unsupportedCharacter: return "Remove the unsupported null character before saving."
            }
        }
    }

    @Published private(set) var title = "Companion unavailable"
    @Published private(set) var processing: CompanionProcessingStatus?
    @Published private var scope: EditScope?
    @Published private var retainedPresentations: [CompanionSpeakerPresentation] = []
    @Published private var retainedLocalWordingReview: LocalWordingReview?
    private var retainedHeldJobIDs: Set<String> = []
    private var editIssues: [String: [Int: WordingEditIssue]] = [:]
    private(set) var isLocalWordingEditor = false
    @Published private(set) var message: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isSaving = false
    @Published private(set) var savedRevision = UUID()
    @Published private(set) var localWordingRevision = UUID()
    @Published private(set) var playingTurn: CompanionTurnReference?
    @Published private(set) var loadingTurn: CompanionTurnReference?
    @Published private(set) var playbackMessage: String?
    var editorSessionID: UUID { generation }

    // A successful write retires the old cards synchronously. The sheet can
    // stay open during that handoff, but has no authority to show the old
    // scope, play it, or start another edit until the fresh read completes.
    var presentsEditor: Bool {
        if editingScope != nil { return true }
        guard isSaving, scope != nil, let sessionFence else { return false }
        return (try? sessionFence.withJoinedAdmission { true }) == true
    }

    var editingScope: EditScope? {
        guard let editorFence else { return nil }
        return try? editorFence.withJoinedAdmission { scope }
    }
    var localWordingReview: LocalWordingReview? {
        guard let editorFence, let review = retainedLocalWordingReview else { return nil }
        return try? editorFence.withJoinedAdmission { review.isCurrent ? review : nil }
    }
    var presentations: [CompanionSpeakerPresentation] {
        guard let publication else { return [] }
        return (try? publication.withAdmission { retainedPresentations }) ?? []
    }
    var heldJobIDs: Set<String> {
        guard let publication else { return [] }
        return (try? publication.withAdmission { retainedHeldJobIDs }) ?? []
    }
    var selectedJobID: String? {
        guard case .job(let id, _) = editingScope else { return nil }
        return id
    }

    private let service: @Sendable () async throws -> CompanionController
    private let playbackService: (@Sendable () async throws -> CompanionTurnPlayback)?
    private let privacyFence: (@Sendable () throws -> NativeMutationFence)?
    private let readLocalWording: (@Sendable (AudioTranscription) async throws -> LocalWordingReview?)?
    private let writeLocalWording: (@Sendable (LocalWordingReview, NativeMutationFence) async throws -> LocalWordingReview?)?
    private var playbackOwner: CompanionTurnPlayback?
    private var playbackTask: Task<Void, Never>?
    private var playbackRevision = UUID()
    private var generation = UUID()
    private var editorRead: Task<Void, Never>?
    private var sessionFence: NativeMutationFence?
    private var editorFence: NativeMutationFence?
    private var publication: TranscriptPublicationGuard?
    private var write: Task<Void, Never>?

    init(service: @escaping @Sendable () async throws -> CompanionController,
         playbackService: (@Sendable () async throws -> CompanionTurnPlayback)? = nil,
         privacyFence: (@Sendable () throws -> NativeMutationFence)? = nil,
         readLocalWording: (@Sendable (AudioTranscription) async throws -> LocalWordingReview?)? = nil,
         writeLocalWording: (@Sendable (LocalWordingReview, NativeMutationFence) async throws -> LocalWordingReview?)? = nil) {
        self.service = service; self.playbackService = playbackService; self.privacyFence = privacyFence
        self.readLocalWording = readLocalWording; self.writeLocalWording = writeLocalWording
    }

    deinit {
        editorRead?.cancel()
        write?.cancel()
        playbackTask?.cancel()
        editorFence?.invalidate()
        sessionFence?.invalidate()
    }

    func refreshStatus() async {
        do {
            let status = try await service().status()
            if !Task.isCancelled { applyStatus(status) }
        } catch {
            if !Task.isCancelled { title = "Companion unavailable"; processing = nil }
        }
    }

    private func applyStatus(_ status: CompanionControllerStatus) {
        processing = status.processing
        switch status.state {
        case .unconfigured: title = "Companion not configured"
        case .connecting: title = "Checking companion connection"
        case .offline: title = "Companion offline · \(status.pendingCount) pending"
        case .ready: title = status.pendingCount == 0 ? "Companion connected" : "Companion · \(status.pendingCount) pending"
        case .suspended: title = "Companion suspended"
        case .closed: title = "Companion closed"
        }
    }

    static func canReviewWording(_ recording: AudioTranscription) -> Bool {
        guard recording.id > 0, recording.transcriptionPass > 0,
              TranscriptDisplayText.spokenWords(recording.text) != nil else { return false }
        return recording.source == .microphone || canReviewLocalWording(recording) || canReviewMacAudioWording(recording)
    }

    private static func canReviewMacAudioWording(_ recording: AudioTranscription) -> Bool {
        guard recording.source == .system, recording.startTime < recording.endTime,
              !AudioPreparationMetadata.hasMixedCaption(recording.qualityFlags),
              !AudioPreparationMetadata.isLocalConfirmedWording(recording.qualityFlags) else { return false }

        // This only controls menu visibility. The editor revalidates the current
        // transcript, retained proposal and audio through the companion owner.
        let path: String?
        if let batch = recording.batchAudioPath, !batch.isEmpty {
            path = batch
        } else if recording.isRetainedCompanionDraft || isPendingMacAudioDraft(recording) {
            path = recording.audioPath
        } else {
            return false
        }
        guard let path, path.utf8.count <= 1_024, !path.contains("\\") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard (2...8).contains(components.count), components.first == "audio",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              let name = components.last, name.hasSuffix(".m4a") || name.hasSuffix(".aac") else { return false }
        let fields = name.split(separator: "_", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == "batch", fields[2] == "system",
              let milliseconds = Int64(fields[1]), milliseconds > 0, String(milliseconds) == fields[1] else { return false }
        return true
    }

    private static func isPendingMacAudioDraft(_ recording: AudioTranscription) -> Bool {
        guard recording.transcriptionPass == 1, recording.transcriptStatus == "needs_repair",
              let flags = recording.qualityFlags?.split(separator: ",") else { return false }
        return flags.contains(Substring(AudioPreparationMetadata.nativeFirstPassPending)) &&
            flags.contains(Substring(AudioPreparationMetadata.firstPassRepairPending))
    }

    private static func canReviewLocalWording(_ recording: AudioTranscription) -> Bool {
        guard recording.source.isNativeCaptureTrack else { return false }
        if AudioPreparationMetadata.isLocalConfirmedWording(recording.qualityFlags) {
            return recording.transcriptionPass == 3
        }
        return recording.transcriptionPass == 1 &&
            AudioPreparationMetadata.isReviewedWindowedExcerpt(recording.qualityFlags) &&
            recording.qualityFlags?.split(separator: ",").contains(Substring(AudioPreparationMetadata.wordReview)) == true
    }

    @discardableResult
    func open(_ scope: EditScope) -> Task<Void, Never> {
        hide()
        do {
            let session = NativeMutationFence(requiring: try privacyFence?())
            try session.withJoinedAdmission {
                sessionFence = session
                editorFence = NativeMutationFence(requiring: session)
                self.scope = scope
                isLoading = true
            }
        } catch {
            message = "Transcript review is unavailable while audio access is restricted."
            return Task {}
        }
        let token = generation, priorPlayback = playbackTask
        let read = Task { [weak self] in
            await priorPlayback?.value
            guard let self else { return }
            guard token == self.generation, !Task.isCancelled else { return }
            await self.refreshEditor(scope, generation: token)
        }
        editorRead = read
        return read
    }

    private func refreshEditor(_ scope: EditScope, generation token: UUID) async {
        guard let fence = editorFence else { return }
        do {
            if case .recording(let recording) = scope, Self.canReviewLocalWording(recording), let readLocalWording {
                let review = try await readLocalWording(recording)
                try checkEditor(token)
                if let review {
                    guard review.recording == recording, review.isCurrent else { throw CompanionError.staleEvidence }
                    try fence.withJoinedAdmission {
                        isLocalWordingEditor = true
                        retainedLocalWordingReview = review
                        isLoading = false
                        message = nil
                    }
                    return
                }
                if AudioPreparationMetadata.isLocalConfirmedWording(recording.qualityFlags) {
                    throw CompanionError.staleEvidence
                }
            }
            let owner = try await service()
            try checkEditor(token)
            let publication = TranscriptPublicationGuard(owner: owner, privacyFence: fence, revocationFence: fence)
            try publication.withAdmission {}
            let values: [CompanionSpeakerPresentation]
            var originals: [AudioTranscription] = []
            var checkHeld = true
            var notice: String?
            switch scope {
            case .recording(let recording):
                originals = [recording]
                values = try await owner.speakerProposalsForEditing(for: recording)
            case .history(let interval):
                let page = try await owner.speakerProposalsForEditing(from: interval.start, to: interval.end)
                values = page.items
                if page.nextCursor != nil {
                    notice = "Showing part of this interval. Open a recording directly to review its wording."
                }
            case .job(let id, let interval):
                checkHeld = false
                guard let selected = try await owner.currentSpeakerPresentation(jobID: id) else { throw CompanionError.staleEvidence }
                if let interval {
                    let page = try await owner.speakerHistory(from: interval.start, to: interval.end)
                    values = [selected] + page.items.filter { $0.jobID != id }
                } else {
                    values = [selected]
                }
            }

            var held = Set<String>()
            if checkHeld {
                for proposal in values {
                    try checkEditor(token)
                    if let current = try await owner.currentSpeakerPresentation(jobID: proposal.jobID) {
                        guard current.nativeStoreID == proposal.nativeStoreID,
                              current.firstPassReferences == proposal.firstPassReferences,
                              current.wordingSnapshot == proposal.wordingSnapshot,
                              current.enhancement == proposal.enhancement,
                              current.turnReferences == proposal.turnReferences else { throw CompanionError.staleEvidence }
                    } else {
                        held.insert(proposal.jobID)
                    }
                }
            }
            let status = await owner.status()
            let issues = Dictionary(values.map { ($0.jobID, Self.wordingEditIssues(in: $0)) },
                                    uniquingKeysWith: { first, _ in first })
            publication.narrow(recordings: originals, speakers: values)
            try checkEditor(token)
            try publication.withAdmission {
                let readID = publication.id
                publication.observeVisibleInvalidation { [weak self] change in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.publication?.id == readID else { return }
                        if self.isSaving {
                            // Publication and the write grant are already
                            // closed. Let the operation acknowledge a commit,
                            // while deletion still closes the whole editor.
                            switch change {
                            case .source: break
                            case .all, .correction: return
                            }
                        }
                        self.hide()
                    }
                }
                self.publication = publication
                retainedHeldJobIDs = held
                editIssues = issues
                retainedPresentations = values
                applyStatus(status)
                message = notice
                isLoading = false
            }
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            guard (try? fence.withJoinedAdmission {}) != nil else { hide(); return }
            retainedPresentations = []; retainedHeldJobIDs = []; editIssues = [:]; isLoading = false
            message = "The saved recording or its wordings could not be checked. Open the editor again to retry."
        }
    }

    private func checkEditor(_ token: UUID) throws {
        try Task.checkCancellation()
        guard token == generation, editingScope != nil else { throw CancellationError() }
    }

    func discardStaleLocalWordingReview() {
        guard !isSaving, retainedLocalWordingReview != nil, localWordingReview == nil else { return }
        retainedLocalWordingReview = nil
        message = "This recording changed or the review expired. Reopen Review wording to check it again."
    }

    func editorSourceChanged() {
        if isLocalWordingEditor { discardStaleLocalWordingReview() }
        else { hide() }
    }

    func changeLocalWording(_ id: UUID) {
        guard write == nil, let writeLocalWording, let fence = editorFence, let session = sessionFence,
              let review = localWordingReview, review.id == id else { return }
        let token = generation
        isSaving = true
        message = nil
        write = Task { [weak self] in
            guard let self else { return }
            defer { self.write = nil; self.isSaving = false }
            do {
                try self.checkEditor(token)
                guard self.localWordingReview?.id == review.id else { throw CompanionError.staleEvidence }
                let updated = try await writeLocalWording(review, fence)
                try Task.checkCancellation()
                guard self.generation == token else { return }
                try session.withJoinedAdmission {
                    self.editorFence = NativeMutationFence(requiring: session)
                    self.retainedLocalWordingReview = nil
                    if let updated, updated.isCurrent {
                        self.scope = .recording(updated.recording)
                        self.retainedLocalWordingReview = updated
                    }
                    self.savedRevision = UUID()
                    self.localWordingRevision = UUID()
                    if review.isConfirmed {
                        self.message = "Original draft restored."
                    } else {
                        self.message = self.retainedLocalWordingReview == nil
                            ? "Wording saved. Reopen Review wording to undo."
                            : "Wording saved for this recording."
                    }
                }
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                guard self.editingScope != nil else { self.hide(); return }
                if self.localWordingReview == nil { self.retainedLocalWordingReview = nil }
                self.message = "The wording could not be changed. Reopen Review wording if the recording has changed."
            }
        }
    }

    func playableReference(_ presentation: CompanionSpeakerPresentation, index: Int) -> CompanionTurnReference? {
        guard playbackService != nil, presentation.hasMatchingTrackReferences,
              presentation.enhancement.turns.indices.contains(index),
              presentation.turnReferences.indices.contains(index) else { return nil }
        let reference = presentation.turnReferences[index]
        guard Self.turnSamples(in: presentation, index: index) != nil, (try? reference.validate()) != nil else { return nil }
        return reference
    }

    func toggleEditorPlayback(_ reference: CompanionTurnReference) {
        guard let editorFence, editingScope != nil, !isSaving,
              presentations.contains(where: { playableReference($0, index: reference.turnIndex) == reference }) else { return }
        if playingTurn == reference || loadingTurn == reference { stopPlayback() }
        else { playTurn(reference, commandFence: editorFence) }
    }

    func playTurn(_ reference: CompanionTurnReference, commandFence: NativeMutationFence? = nil) {
        let prior = stopPlayback(), token = UUID()
        playbackRevision = token
        loadingTurn = reference; playingTurn = nil; playbackMessage = nil
        playbackTask = Task { [weak self, playbackService] in
            await prior?.value
            do {
                try Task.checkCancellation()
                guard let playbackService else { throw CompanionError.unavailable }
                let owner = try await playbackService()
                guard let self, self.playbackRevision == token, !Task.isCancelled else { return }
                self.playbackOwner = owner
                try await owner.play(reference, commandFence: commandFence)
                guard self.playbackRevision == token, !Task.isCancelled else { return }
                let publish = { self.loadingTurn = nil; self.playingTurn = reference; self.playbackTask = nil }
                if let commandFence { try commandFence.withJoinedAdmission(publish) } else { publish() }
            } catch {
                guard let self, self.playbackRevision == token else { return }
                self.loadingTurn = nil; self.playingTurn = nil; self.playbackTask = nil
                if !Task.isCancelled { self.playbackMessage = "This turn's original audio is unavailable or its saved evidence changed." }
            }
        }
    }

    func refreshPlayback() async {
        guard let owner = playbackOwner, let current = playingTurn else { return }
        let token = playbackRevision, state = await owner.snapshot()
        guard playbackRevision == token else { return }
        if state.reference != current || !state.isPlaying { playingTurn = nil }
        if state.reference == nil, state.errorCode != nil { playbackMessage = "Turn playback is unavailable." }
    }

    @discardableResult
    func stopPlayback() -> Task<Void, Never>? {
        let prior = playbackTask, owner = playbackOwner, reference = playingTurn ?? loadingTurn
        guard prior != nil || reference != nil else {
            playbackMessage = nil
            return nil
        }
        let token = UUID()
        playbackRevision = token
        prior?.cancel(); playingTurn = nil; loadingTurn = nil; playbackMessage = nil
        let stop = Task { [weak self] in
            await prior?.value
            if let reference { await owner?.stop(ifCurrent: reference) }
            guard let self, self.playbackRevision == token else { return }
            self.playbackTask = nil; self.playbackOwner = nil
        }
        playbackTask = stop
        return stop
    }

    func correct(_ presentation: CompanionSpeakerPresentation, speakerID: String, name: String?) {
        guard presentations.contains(where: {
            $0.jobID == presentation.jobID && $0.turnReferences == presentation.turnReferences &&
                $0.corrections == presentation.corrections
        }) else { return }
        let current = presentation.corrections.first { $0.speakerID == speakerID }
        let command = CompanionSpeakerCorrectionCommand(jobID: presentation.jobID, speakerID: speakerID,
            displayName: name?.trimmingCharacters(in: .whitespacesAndNewlines), expectedRevision: current?.revision)
        save(message: name == nil ? "Manual speaker label removed." : "Speaker label saved for this recording.") { owner, fence in
            _ = try await owner.correctSpeaker(command, mutationFence: fence)
        }
    }

    func correctWords(_ reference: CompanionTurnReference, text: String?) {
        guard editingScope != nil, containsTurn(reference) else { return }
        if let issue = wordingEditIssue(for: reference) ?? text.flatMap(Self.wordingInputIssue) {
            message = issue.message
            return
        }
        save(message: text == nil ? "Your wording edit was removed." : "Your wording is saved at this point in the recording.",
             editingWording: text != nil) { owner, fence in
            _ = try await owner.correctTranscriptWording(reference, text: text, mutationFence: fence)
        }
    }

    func changeVoiceLink(_ reference: CompanionTurnReference, change: CompanionVoiceLinkChange) {
        guard presentations.contains(where: { $0.supportsTurnEdits && $0.turnReferences.contains(reference) }) else { return }
        if case .link(let other, _) = change, !containsTurn(other) { return }
        let success: String
        if case .unlink = change { success = "The voices have been unlinked." }
        else { success = "Your name now applies to these tracked voices across their recordings." }
        save(message: success) { owner, fence in
            _ = try await owner.changeVoiceLink(reference, change: change, mutationFence: fence)
        }
    }

    static func wordingInputIssue(_ text: String) -> WordingEditIssue? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.isEmpty { return .empty }
        if words.utf8.count > 8192 { return .tooLong }
        if words.contains("\0") { return .unsupportedCharacter }
        return nil
    }

    func wordingEditIssue(for reference: CompanionTurnReference) -> WordingEditIssue? {
        guard let publication else { return .unavailable }
        do {
            return try publication.withAdmission { editIssues[reference.jobID]?[reference.turnIndex] }
        } catch {
            return .unavailable
        }
    }

    static func wordingEditIssues(in presentation: CompanionSpeakerPresentation) -> [Int: WordingEditIssue] {
        let turns = presentation.enhancement.turns
        guard presentation.supportsTurnEdits else {
            return Dictionary(uniqueKeysWithValues: turns.indices.map { ($0, .legacy) })
        }
        let intervals = turns.indices.compactMap { index -> (index: Int, start: Int64, end: Int64)? in
            guard let samples = turnSamples(in: presentation, index: index) else { return nil }
            return (index, samples.startSample, samples.startSample + samples.sampleCount)
        }
        guard intervals.count == turns.count else {
            return Dictionary(uniqueKeysWithValues: turns.indices.map { ($0, .unavailable) })
        }
        var issues = [Int: WordingEditIssue]()
        var farthest: (index: Int, end: Int64)?
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if let previous = farthest, interval.start < previous.end {
                issues[previous.index] = .overlap
                issues[interval.index] = .overlap
            }
            if farthest.map({ interval.end > $0.end }) ?? true {
                farthest = (interval.index, interval.end)
            }
            if turns[interval.index].speakerStatus == .overlap { issues[interval.index] = .overlap }
        }
        return issues
    }

    private static func turnSamples(in presentation: CompanionSpeakerPresentation, index: Int) -> LiveAudioSampleIdentity? {
        let span = presentation.turnSamples[index] ?? (try? TranscriptWordingProjection.samples(
            of: presentation.enhancement.turns[index], in: presentation.enhancement.sourceIdentity))
        guard let span, span.isValid else { return nil }
        return span
    }

    private func containsTurn(_ reference: CompanionTurnReference) -> Bool {
        presentations.contains { $0.turnReferences.contains(reference) }
    }

    private func save(message success: String, editingWording: Bool = false,
                      operation: @escaping @Sendable (CompanionController, NativeMutationFence) async throws -> Void) {
        guard write == nil, let scope = editingScope, let fence = editorFence, let session = sessionFence else { return }
        let token = generation
        let stop = stopPlayback()
        isSaving = true; message = nil
        write = Task { [weak self, service] in
            defer { self?.write = nil; self?.isSaving = false }
            guard let self else { return }
            do {
                await stop?.value
                try self.checkEditor(token)
                let owner = try await service()
                try self.checkEditor(token)
                try await operation(owner, fence)
                try Task.checkCancellation()
                guard self.generation == token, self.sessionFence === session else { return }
                // Never request a replacement privacy permission. Reuse the
                // original session only and recheck this exact saved row.
                try session.withJoinedAdmission {
                    self.publication = nil
                    self.editorFence = NativeMutationFence(requiring: session)
                    self.retainedPresentations = []
                    self.retainedHeldJobIDs = []
                    self.editIssues = [:]
                    self.isLoading = true
                    self.savedRevision = UUID()
                }
                await self.refreshEditor(scope, generation: token)
                try self.checkEditor(token)
                if !self.presentations.isEmpty { self.message = success }
                else if self.message == nil { self.message = success + " No further wordings are available here." }
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                guard self.editingScope != nil else { self.hide(); return }
                self.message = editingWording
                    ? "The wording could not be saved. Your draft is still here. Reopen the recording to check its current wording."
                    : "The change could not be saved. Reopen the recording to check its current speaker and wording."
            }
        }
    }

    func hide() {
        generation = UUID()
        editorRead?.cancel(); editorRead = nil
        write?.cancel()
        editorFence?.invalidate()
        sessionFence?.invalidate()
        editorFence = nil; sessionFence = nil; publication = nil; scope = nil
        retainedPresentations = []; retainedHeldJobIDs = []; editIssues = [:]; retainedLocalWordingReview = nil
        isLocalWordingEditor = false; message = nil; isLoading = false
        stopPlayback()
    }

    func finishPendingWrite() async { await write?.value }
}
