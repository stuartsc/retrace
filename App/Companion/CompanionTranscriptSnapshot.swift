import Foundation
import Database
import Shared

public enum CompanionTranscriptSnapshot {
    /// Speaker enhancement can retain a completed but uncertain first pass. Pending
    /// raw placeholders and later refinement rows are not first-pass publication.
    public static func firstPassReferences(for rows: [AudioTranscription], nativeStoreID: UUID,
                                           source: AudioSource = .microphone) throws -> [V23TranscriptReference] {
        guard (1...1024).contains(rows.count), Set(rows.map(\.id)).count == rows.count,
              let path = rows.first.flatMap(firstPassMediaPath), !path.isEmpty, path.utf8.count <= 1024,
              !path.contains("\0"), AudioPrivacySuccessorPath.generation(path) == nil, rows.allSatisfy({ row in
                  source.isNativeCaptureTrack && row.source == source && row.transcriptionPass == 1 && firstPassMediaPath(row) == path &&
                  !AudioPreparationMetadata.hasMixedCaption(row.qualityFlags) &&
                  (["transcribed", "needs_repair"].contains(row.transcriptStatus) ||
                      (rows.count == 1 && row.isRetainedCompanionDraft))
              }) else { throw CompanionError.invalidPayload }
        return try rows.map { try recordingReference(for: $0, nativeStoreID: nativeStoreID) }
    }
    static func firstPassMediaPath(_ row: AudioTranscription) -> String? {
        if let batch = row.batchAudioPath, !batch.isEmpty { return batch }
        return isNativeDraft(row) || row.isRetainedCompanionDraft ? row.audioPath : nil
    }
    private struct Fields: Codable {
        let id: Int64; let sessionID: String?; let text: String; let startTime: Date; let endTime: Date
        let source: AudioSource; let confidence: Double?; let createdAt: Date; let audioPath: String?
        let batchAudioPath: String?; let transcriptStatus: String; let detectedLanguage: String?
        let audioVariant: String; let qualityFlags: String?; let transcriptionPass: Int
        init(_ row: AudioTranscription) {
            id = row.id; sessionID = row.sessionID; text = row.text; startTime = row.startTime; endTime = row.endTime
            source = row.source; confidence = row.confidence; createdAt = row.createdAt; audioPath = row.audioPath
            batchAudioPath = row.batchAudioPath; transcriptStatus = row.transcriptStatus; detectedLanguage = row.detectedLanguage
            audioVariant = row.audioVariant; qualityFlags = row.qualityFlags; transcriptionPass = row.transcriptionPass
        }
    }
    private static func isNativeDraft(_ row: AudioTranscription) -> Bool {
        row.transcriptStatus == "needs_repair" && !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            row.qualityFlags?.split(separator: ",").contains(Substring(AudioPreparationMetadata.nativeFirstPassPending)) == true
    }
    static func revisionID(for row: AudioTranscription) throws -> String {
        CompanionWire.digest(try CompanionWire.encode(Fields(row)))
    }
    /// Search can return rows that are still waiting for local repair.
    /// Their state is normal and must not abort a neighbour's context proof.
    static func permitsContextReference(_ row: AudioTranscription) -> Bool {
        (row.batchAudioPath ?? row.audioPath).flatMap(AudioPrivacySuccessorPath.generation) == nil &&
            !AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags) &&
            !AudioPreparationMetadata.hasMixedCaption(row.qualityFlags) &&
            (row.transcriptStatus == "transcribed" || isNativeDraft(row))
    }
    public static func reference(for row: AudioTranscription, nativeStoreID: UUID) throws -> V23TranscriptReference {
        guard permitsContextReference(row) else { throw CompanionError.invalidPayload }
        return try recordingReference(for: row, nativeStoreID: nativeStoreID)
    }
    /// Exact current-row proof, including pending/repair states; it asserts no transcript or media availability.
    public static func recordingReference(for row: AudioTranscription, nativeStoreID: UUID) throws -> V23TranscriptReference {
        guard row.id > 0, row.source == .microphone || row.source == .system,
              row.transcriptionPass > 0,
              row.text.utf8.count <= 262_144, row.endTime >= row.startTime else { throw CompanionError.invalidPayload }
        try CompanionBounds.date(row.startTime); try CompanionBounds.date(row.endTime); try CompanionBounds.date(row.createdAt)
        return V23TranscriptReference(nativeStoreID: nativeStoreID, source: row.source, rowID: row.id,
            snapshotSHA256: try revisionID(for: row))
    }
    public static func matches(_ reference: V23TranscriptReference, record: AudioTranscription, nativeStoreID: UUID) throws -> Bool {
        // A V23 row has no proven PCM generation column. Reject an invented optional generation.
        guard reference.recordingGeneration == nil else { return false }
        return try self.reference(for: record, nativeStoreID: nativeStoreID) == reference
    }
    /// Only for joining a selected, revalidated speaker job to its own
    /// first-pass row. Marker context continues to use the narrower matches().
    public static func matchesFirstPass(_ reference: V23TranscriptReference, record: AudioTranscription,
                                        nativeStoreID: UUID) throws -> Bool {
        guard record.transcriptionPass == 1 else { return false }
        if record.isRetainedCompanionDraft {
            return try matchesRecording(reference, record: record, nativeStoreID: nativeStoreID)
        }
        return try matches(reference, record: record, nativeStoreID: nativeStoreID)
    }

    public static func matchesRecording(_ reference: V23TranscriptReference, record: AudioTranscription, nativeStoreID: UUID) throws -> Bool {
        guard reference.recordingGeneration == nil else { return false }
        return try recordingReference(for: record, nativeStoreID: nativeStoreID) == reference
    }
}
