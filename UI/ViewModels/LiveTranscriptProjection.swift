import App
import Database
import Foundation
import Shared

// Live and Timeline consume the same App-owned, exact-source projection.
typealias LiveTranscriptTurn = PreparedTranscriptTurn
typealias LiveTranscriptOriginal = PreparedTranscriptOriginal
typealias LiveTranscriptItem = PreparedTranscriptItem
typealias LiveTranscriptProjection = PreparedTranscriptProjection

/// A reading view of one already-ordered, source-checked history snapshot.
/// Grouping changes presentation only. Each recording keeps its exact action identity.
struct LiveTranscriptFeed {
    enum WaitingReason {
        case waiting, review, likelySilent

        static func forRecording(_ recording: AudioTranscription) -> Self? {
            let reason: Self
            switch recording.transcriptStatus {
            case "pending": reason = .waiting
            case "needs_repair", "needs_review": reason = .review
            case "probable_silence":
                if recording.text.isEmpty { return .likelySilent }
                guard LiveTranscriptFeed.readableWords(recording.text) == nil else { return nil }
                // Older rows may carry a diagnostic in their text column as well as a status.
                switch recording.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "[decode_error]", "[hallucination]": return nil
                default: return .likelySilent
                }
            default: return nil
            }
            return recording.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? reason : nil
        }
    }

    struct WaitingRun: Identifiable {
        let id: String
        let recordings: [AudioTranscription]
        let isLikelySilent: Bool
        let waitingCount: Int
        var reviewCount: Int { isLikelySilent ? 0 : recordings.count - waitingCount }
        var likelySilentCount: Int { isLikelySilent ? recordings.count : 0 }
        let startTime: Date
        let endTime: Date
        let lastItemID: String
    }

    enum Row: Identifiable {
        case item(LiveTranscriptItem)
        case waiting(WaitingRun)

        var id: String {
            switch self {
            case .item(let item): return item.id
            case .waiting(let run): return run.id
            }
        }

        /// The lazy cursor belongs to the original item even when its run is closed.
        var lastItemID: String {
            switch self {
            case .item(let item): return item.id
            case .waiting(let run): return run.lastItemID
            }
        }
    }

    struct SavedWords: Equatable, Sendable {
        let id: String
        let recordingTime: Date
        let stage: AudioTranscriptPassStage
        let isProvisional: Bool
    }

    let items: [LiveTranscriptItem]
    private(set) var rows: [Row] = []
    private(set) var latestSavedWords: SavedWords?
    private(set) var latestCompleted: SavedWords?
    private(set) var latestDraft: SavedWords?

    init(items: [LiveTranscriptItem] = [], previous: LiveTranscriptFeed? = nil, calendar: Calendar = .current) {
        self.items = items
        let previousRunIDs = Set(previous?.rows.compactMap { row -> String? in
            if case .waiting(let run) = row { return run.id }
            return nil
        } ?? [])

        var index = 0
        while index < items.count {
            let item = items[index]
            index += 1
            guard let first = item.recording, let reason = WaitingReason.forRecording(first) else {
                rows.append(.item(item))
                if (latestCompleted == nil || latestDraft == nil), let words = Self.savedWords(in: item) {
                    if latestSavedWords == nil || (latestSavedWords?.recordingTime == words.recordingTime &&
                        latestSavedWords?.isProvisional == true && !words.isProvisional) { latestSavedWords = words }
                    if words.isProvisional {
                        if latestDraft == nil { latestDraft = words }
                    } else if latestCompleted == nil { latestCompleted = words }
                }
                continue
            }

            let dayStart = calendar.startOfDay(for: first.startTime)
            let isLikelySilent = reason == .likelySilent
            let prefix = isLikelySilent ? "quiet:" : "waiting:"
            let firstID = prefix + item.id
            var retainedID = previousRunIDs.contains(firstID) ? firstID : nil
            var recordings = [first]
            var waitingCount = reason == .waiting ? 1 : 0
            var start = first.startTime, end = first.endTime, lastItemID = item.id
            while index < items.count, let next = items[index].recording,
                  next.startTime >= dayStart, let reason = WaitingReason.forRecording(next),
                  (reason == .likelySilent) == isLikelySilent {
                lastItemID = items[index].id
                if retainedID == nil {
                    let candidate = prefix + lastItemID
                    if previousRunIDs.contains(candidate) { retainedID = candidate }
                }
                recordings.append(next)
                if reason == .waiting { waitingCount += 1 }
                start = next.startTime
                end = max(end, next.endTime)
                index += 1
            }
            rows.append(.waiting(.init(id: retainedID ?? firstID, recordings: recordings, isLikelySilent: isLikelySilent,
                                       waitingCount: waitingCount, startTime: start, endTime: end, lastItemID: lastItemID)))
        }
    }

    /// Older libraries can contain literal decoder outcomes in the text column.
    static func readableWords(_ text: String) -> String? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        if words.first == "[", words.last == "]" {
            let token = words.lowercased()
            switch token {
            case "[silence]", "[hallucination]", "[decode_error]", "[blank_audio]", "[no audio]", "[_beg_]": return nil
            default: break
            }
            if token.hasPrefix("[_tt_"), token.count > 6, token.dropFirst(5).dropLast().allSatisfy(\.isNumber) { return nil }
        }
        return words
    }

    private static func savedWords(in item: LiveTranscriptItem) -> SavedWords? {
        let revision: AudioTranscriptRevision
        switch item {
        case .recording(let row):
            guard readableWords(row.text) != nil, let saved = TranscriptPreparation.revision(row) else { return nil }
            switch row.transcriptStatus {
            case "transcribed", "needs_repair", "needs_review": break
            case "pending" where AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags): break
            default: return nil
            }
            // A legacy status/pass combination cannot make an explicitly
            // outstanding first-pass attempt into a finished quality result.
            if !saved.provisional, let flags = row.qualityFlags, flags.split(separator: ",").contains(where: {
                $0 == AudioPreparationMetadata.nativeFirstPassPending || $0 == AudioPreparationMetadata.firstPassRepairPending ||
                $0 == AudioPreparationMetadata.windowedExcerpt || $0 == AudioPreparationMetadata.reviewedWindowedExcerpt
            }) { return nil }
            revision = saved
        case .turn(let turn):
            // The shared projection has verified this exact turn and its source samples.
            guard readableWords(turn.turn.text) != nil else { return nil }
            revision = TranscriptPreparation.revision(turn.presentation, turn: turn.turn)
        case .original(let original):
            let saved = original.presentation
            let originalAudio = saved.firstPassSourceIdentity, enhancedAudio = saved.enhancement.sourceIdentity
            // The recording-level entry is dated at the original recording.
            // Even a partial enhancement must identify samples in that recording.
            guard !original.hasDisplayedTurns, saved.hasMatchingTrackReferences, originalAudio.isValid, enhancedAudio.isValid,
                  originalAudio.recordingGeneration == enhancedAudio.recordingGeneration,
                  originalAudio.continuityID == enhancedAudio.continuityID, originalAudio.sampleRate == enhancedAudio.sampleRate,
                  originalAudio.approximateOrigin == enhancedAudio.approximateOrigin,
                  originalAudio.startSample < enhancedAudio.startSample + enhancedAudio.sampleCount,
                  enhancedAudio.startSample < originalAudio.startSample + originalAudio.sampleCount,
                  readableWords(saved.enhancement.enhancedText) != nil else { return nil }
            revision = TranscriptPreparation.revision(saved)
        }
        return .init(id: item.id, recordingTime: item.startedAt, stage: revision.stage, isProvisional: revision.provisional)
    }
}
