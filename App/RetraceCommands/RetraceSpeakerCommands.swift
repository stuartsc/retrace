import Foundation
import Shared

actor RetraceSpeakerCommands {
    private let owner: @Sendable () async throws -> CompanionController
    private struct Cursor { let client: String; let from: Date; let to: Date; let native: String; let expires: Date }
    private var cursors: [UUID: Cursor] = [:]
    init(owner: @escaping @Sendable () async throws -> CompanionController) { self.owner = owner }

    func read(_ context: RetraceCommandContext) async throws -> RetraceJSON {
        let input: Query = try context.decode(keys: ["from", "to", "cursor"])
        guard input.from < input.to else { throw RetraceCommandError.invalidArguments }
        try await context.authorize(.evidenceRead)
        cursors = cursors.filter { $0.value.expires > Date() }
        var native: String?
        if let id = input.cursor {
            guard let cursor = cursors[id], cursor.client == context.clientID,
                  cursor.from == input.from, cursor.to == input.to else { throw RetraceCommandError.revisionConflict }
            native = cursor.native
        }
        let service = try await owner()
        // A result can include a full original first pass. One job bounds every response
        // without silently truncating its turns or advancing past omitted jobs.
        let page = try await service.speakerPresentations(from: input.from, to: input.to, before: native, limit: 1)
        var values: [RetraceJSON] = []
        for item in page.items {
            guard let current = try await service.currentSpeakerPresentation(jobID: item.jobID),
                  current.enhancement == item.enhancement, current.corrections == item.corrections, current.turnReferences == item.turnReferences,
                  current.firstPassText == item.firstPassText,
                  current.firstPassSourceIdentity == item.firstPassSourceIdentity else { throw RetraceCommandError.revisionConflict }
            let revision = try TranscriptPreparation.revisionID(item)
            let metadata = TranscriptPreparation.wireFields(TranscriptPreparation.revision(item), id: revision)
            values.append(.object(metadata.merging(["jobID": .string(item.jobID), "nativeStoreID": .string(item.nativeStoreID.uuidString),
                "source": .string(item.enhancement.captureTrack.rawValue),
                "firstPassText": .string(item.firstPassText), "firstPassSourceIdentity": try .encode(item.firstPassSourceIdentity),
                "enhancement": try Self.enhancement(item, revision: revision), "corrections": try .encode(item.corrections),
                "preparation": .string(item.processingStage == .repair ? "Reviewed transcript" : "Refined transcript"),
                "sourceReferences": try .encode(item.firstPassReferences),
                "turnReferences": try .encode(item.turnReferences),
                "pending_word_alignment": .array(try item.pendingWording.map { .object(["text": .string($0.text),
                    "samples": try .encode($0.source), "provisional": .bool(true), "recording_level": .bool($0.recordingLevel)]) }),
                "timingPrecision": .string("Full refined text is recording-level; only timed turns have exact source ranges")]) { current, _ in current }))
        }
        try await context.authorize(.evidenceRead)
        var next: UUID?
        if let native = page.nextCursor {
            guard cursors.count < 128 else { throw RetraceCommandError.unavailable }
            let id = UUID(); next = id
            cursors[id] = .init(client: context.clientID, from: input.from, to: input.to, native: native, expires: Date().addingTimeInterval(120))
        }
        return .object(["entries": .array(values), "nextCursor": next.map { .string($0.uuidString) } ?? .null,
            "coverage": .string("Retained locally validated enrichment only; speaker coverage is incomplete. Anonymous speakers remain distinct. Suggested names are not confirmed identity. Recording labels and user-confirmed voice links retain their sources; the first-pass transcript is retained separately and can extend beyond the enhanced interval."),
            "transportStarted": .bool(false)])
    }
    private static func enhancement(_ item: CompanionSpeakerPresentation, revision: String) throws -> RetraceJSON {
        guard case .object(var object) = try RetraceJSON.encode(item.enhancement),
              case .array(let turns) = object["turns"], turns.count == item.enhancement.turns.count else {
            throw RetraceCommandError.unavailable
        }
        object["turns"] = .array(try turns.enumerated().map { index, value in
            guard case .object(var fields) = value else { throw RetraceCommandError.unavailable }
            let turn = item.enhancement.turns[index]
            fields["user_locked"] = .bool(item.wordingRevisions[index] != nil)
            let details = TranscriptPreparation.revision(item, turn: turn)
            fields.merge(TranscriptPreparation.wireFields(details, id: "\(revision):\(index)")) { _, current in current }
            fields["voice_links"] = try .encode(item.linkedVoices[turn.speakerID]?.links ?? [])
            if let name = item.manualName(for: turn) {
                fields["display_name"] = .string(name)
            }
            return .object(fields)
        })
        return .object(object)
    }

    func correctWording(_ context: RetraceCommandContext) async throws -> RetraceJSON {
        let input: Wording = try context.decode(keys: ["reference", "text"])
        guard case .object(let fields) = context.arguments, fields["text"] != nil else { throw RetraceCommandError.invalidArguments }
        try await context.authorize(.evidenceRead)
        try await context.authorize(.annotationsWrite)
        let revision = try await owner().correctTranscriptWording(input.reference, text: input.text,
            clientID: context.clientID, requestID: context.requestID, mutationFence: context.mutationFence)
        return .object(["revision": .string(revision.uuidString), "historicalOutcome": .bool(true)])
    }
    private struct Wording: Decodable { let reference: CompanionTurnReference; let text: String? }

    func changeLink(_ context: RetraceCommandContext, unlink: Bool) async throws -> RetraceJSON {
        let reference: CompanionTurnReference, change: CompanionVoiceLinkChange
        if unlink {
            struct Undo: Decodable { let reference: CompanionTurnReference; let link: UUID }
            let input: Undo = try context.decode(keys: ["reference", "link"])
            reference = input.reference
            change = .unlink(id: input.link)
        } else {
            struct Merge: Decodable { let reference: CompanionTurnReference; let other: CompanionTurnReference; let displayName: String }
            let input: Merge = try context.decode(keys: ["reference", "other", "displayName"])
            reference = input.reference
            change = .link(with: input.other, displayName: input.displayName)
        }
        try await context.authorize(.evidenceRead)
        try await context.authorize(.annotationsWrite)
        let id = try await owner().changeVoiceLink(reference, change: change, client: context.clientID, request: context.requestID,
                                                    mutationFence: context.mutationFence)
        return .object(["link": .string(id.uuidString), "historicalOutcome": .bool(true)])
    }

    func correct(_ context: RetraceCommandContext) async throws -> RetraceJSON {
        let input: Correction = try context.decode(keys: ["jobID", "speakerID", "displayName", "personID", "expectedRevision"])
        try await context.authorize(.annotationsWrite)
        let saved = try await owner().correctSpeaker(.init(clientID: context.clientID, requestID: context.requestID,
            jobID: input.jobID, speakerID: input.speakerID, displayName: input.displayName,
            personID: input.personID, expectedRevision: input.expectedRevision))
        // Durable command receipts retain identity/revision only, never a deleted label.
        return .object(["speakerID": .string(saved.speakerID), "nativeStoreID": .string(saved.nativeStoreID.uuidString),
            "revision": .string(saved.revision.uuidString), "historicalOutcome": .bool(true)])
    }
    private struct Query: Decodable { let from: Date; let to: Date; let cursor: UUID? }
    private struct Correction: Decodable {
        let jobID: String; let speakerID: String; let displayName: String?; let personID: String?; let expectedRevision: UUID?
    }
}
