import CryptoKit
import Foundation
import Shared
import Database
import Storage
import CoreGraphics

/// Pass-3 contextual refinement uses neighboring text as a hint for a new reading.
/// Recent work can also compare against first-pass text retained after a quality review.
/// Owner: PROCESSING agent
public actor AudioContextualRefinementManager {

    private let transcriptionService: any TranscriptionProtocol
    private let transcriptionQueries: AudioTranscriptionQueries
    private let audioWriter: AudioSegmentWriter
    private let storageRoot: URL
    private let mediaReader: AudioRefinementMediaReader?
    private let automaticReader: AutomaticAudioReviewReader
    private let power: @Sendable () -> (onAC: Bool, lowPower: Bool)
    private var isRunning = false
    private var automaticProgress = AutomaticRefinementProgression()

    private enum ConfirmationLane {
        case missed, historical

        init?(_ scope: AudioTranscriptionQueries.AutomaticRefinementScope) {
            switch scope {
            case .missed: self = .missed
            case .oldestBefore: self = .historical
            default: return nil
            }
        }
    }

    private struct ConfirmationTurn {
        let lane: ConfirmationLane
        let position: AudioTranscriptionQueries.ConfirmationPosition
        let start: Date
        var transientRetries = 0
    }

    /// A following sentence may suggest a change. Retain only its keyed
    /// proof, timing evidence and queue position until the target can be
    /// heard alone under a new permit.
    private struct PendingConfirmation: Sendable {
        typealias Digest = HashedAuthenticationCode<SHA256>
        let input: Digest
        let wording: Digest
        let support: SavedFollowingSupport
        let privacy: NativeMutationFence
        let authority: NativeMutationFence
        var turn: ConfirmationTurn?
        let expiry = ContinuousClock.now.advanced(by: .seconds(900))

        var current: Bool {
            ContinuousClock.now < expiry &&
                AudioRefinementMediaReader.accessIsCurrent(privacy) &&
                AudioRefinementMediaReader.accessIsCurrent(authority)
        }
    }

    private var confirmations: [PendingConfirmation] = []
    private let confirmationKey = SymmetricKey(size: .bits256)

    private func takeConfirmation(in scope: AudioTranscriptionQueries.AutomaticRefinementScope) -> PendingConfirmation? {
        guard let lane = ConfirmationLane(scope), AudioTranscriptionQueries.allowSavedFollowingContext,
              !AudioTranscriptionQueries.automaticRecoveryOnly, AudioTranscriptionQueries.earlierReview == nil,
              !BackgroundProcessingContext.explicitRequest,
              let authority = AudioTranscriptionQueries.automaticReviewAdmission else { return nil }
        func isInScope(_ start: Date) -> Bool {
            switch scope {
            case .missed(let since, let before): return since <= start && start < before
            case .oldestBefore(let before): return start < before
            default: return false
            }
        }
        confirmations.removeAll { !$0.current }
        guard let index = confirmations.firstIndex(where: {
            guard $0.authority === authority, let turn = $0.turn else { return false }
            return turn.lane == lane && isInScope(turn.start)
        }) else { return nil }
        let selected = confirmations[index]
        confirmations[index].turn = nil
        return selected
    }

    private func restoreConfirmation(_ confirmation: PendingConfirmation, transient: Bool = false) {
        guard var turn = confirmation.turn, let index = confirmations.firstIndex(where: {
            $0.input == confirmation.input && $0.authority === confirmation.authority &&
                $0.privacy === confirmation.privacy && $0.current
        }) else { return }
        if transient {
            // A short lock is not an attempt. A perpetually bad row must
            // still yield to ordinary selection, which can recheck it later.
            guard turn.transientRetries < 2 else { return }
            turn.transientRetries += 1
        }
        confirmations[index].turn = turn
    }

    private func confirmationInput(recording: AudioTranscriptionQueries.RefinementRecording,
                                   cue: AudioTranscriptionQueries.SavedFollowing,
                                   files: AudioRefinementMediaReader.FollowingFiles) throws -> PendingConfirmation.Digest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func versionFields(_ version: SavedAACVersion) -> [String] {
            [String(version.device), String(version.inode), String(version.size),
             String(version.changedSeconds), String(version.changedNanos)]
        }
        let versions = [versionFields(files.targetVersion), versionFields(files.neighbourVersion)]
        var mac = HMAC<SHA256>(key: confirmationKey)
        mac.update(data: try recording.followingRevision(for: cue))
        mac.update(data: try encoder.encode([files.target, files.neighbour]))
        mac.update(data: try encoder.encode(versions))
        return mac.finalize()
    }

    static func reliableSavedFollowing(_ reading: DetailedTranscriptionResult, saved: String, text: String,
                                       duration: TimeInterval) -> Bool {
        guard let validation = validateSavedFollowing(reading, text: text, duration: duration) else { return false }
        return reliableSavedFollowing(saved: saved, text: text, validation: validation)
    }

    private struct FollowingFields {
        let proposed: [Substring]
        let scores: [Double]
        let exact: Bool

        var mean: Double { scores.reduce(0, +) / Double(scores.count) }
    }

    private static func validateSavedFollowing(_ reading: DetailedTranscriptionResult, text: String,
                                               duration: TimeInterval) -> FollowingFields? {
        guard reading.wordTimingCoverage == .complete, reading.language == "en",
              reading.text.utf8.elementsEqual(text.utf8), !reading.words.isEmpty,
              reading.words.count <= 256 else { return nil }
        var edge = 0.0
        var scores: [Double] = []
        for word in reading.words {
            guard edge <= word.start, word.start < word.end, word.end <= duration,
                  let probability = word.confidence, (0...1).contains(probability) else { return nil }
            scores.append(probability)
            edge = word.end
        }
        let proposed = reading.text.split(whereSeparator: \.isWhitespace)
        let heard = reading.words.map { $0.word.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard proposed.map(String.init) == heard else { return nil }
        return .init(proposed: proposed, scores: scores,
                     exact: zip(proposed, heard).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) })
    }

    private static func reliableSavedFollowing(saved: String, text: String, validation: FollowingFields) -> Bool {
        let weak = validation.scores.indices.filter { validation.scores[$0] < 0.90 }
        guard let weakIndex = weak.first else { return true }
        guard weak.count == 1, validation.scores[weakIndex] >= 0.70, validation.mean >= 0.90, validation.exact,
              let insertion = followingInsertion(saved: saved, proposed: validation.proposed, minimumSavedFields: 8),
              abs(weakIndex - insertion) > 1 else { return false }
        return TranscriptRevisionQuality.admitsWeakFollowingSupport(validation.proposed[weakIndex], in: text)
    }

    // Detect the edit structurally, before considering vocabulary or length.
    // Neither a short recording nor a common word should skip time checks.
    private static func interiorAddition(_ original: [Substring], _ proposed: [Substring]) -> Int? {
        guard proposed.count == original.count + 1 else { return nil }
        let insertion = zip(original, proposed).prefix { $0.0.utf8.elementsEqual($0.1.utf8) }.count
        guard insertion > 0, insertion < original.count,
              zip(original.dropFirst(insertion), proposed.dropFirst(insertion + 1)).allSatisfy({
                  $0.0.utf8.elementsEqual($0.1.utf8)
              }) else { return nil }
        return insertion
    }

    private static func followingInsertion(saved: String, proposed: [Substring], minimumSavedFields: Int) -> Int? {
        let original = saved.split(whereSeparator: \.isWhitespace)
        guard original.count >= minimumSavedFields, let insertion = interiorAddition(original, proposed),
              TranscriptRevisionQuality.admitsPlainInsertion(proposed[insertion]),
              !original.contains(where: { followingWordKey($0) == String(proposed[insertion]) }) else { return nil }
        return insertion
    }

    private static func followingWordKey(_ word: Substring) -> String {
        word.trimmingCharacters(in: .punctuationCharacters.union(.symbols)).lowercased()
    }

    fileprivate struct FollowingInsertion: Sendable {
        let position: Int
        let weakFields: Set<Int>
        let locations: [Range<TimeInterval>]

        // Optional times for unchanged grammatical words away from the
        // edit. Never retain the words themselves in a pending comparison.
        let unchangedGrammar: [Int: Range<TimeInterval>]

        func corroborates(_ other: Self, untimedLiveDraft: Bool) -> Bool {
            guard position == other.position, zip(locations, other.locations).allSatisfy({ a, b in
                let aMiddle = a.lowerBound + (a.upperBound - a.lowerBound) / 2
                let bMiddle = b.lowerBound + (b.upperBound - b.lowerBound) / 2
                return a.overlaps(b) && abs(aMiddle - bMiddle) <= 0.15
            }) else { return false }
            let shared = weakFields.intersection(other.weakFields)
            if shared.isEmpty { return true }
            // No new word time can be assigned to an uncertain old word.
            // The only exception keeps whole-recording playback and the
            // precise bytes of every field present before this correction.
            guard untimedLiveDraft, shared.count <= 3 else { return false }
            func aligned(_ a: Range<TimeInterval>, _ b: Range<TimeInterval>) -> Bool {
                a.overlaps(b) && abs(a.lowerBound - b.lowerBound) <= 0.05 &&
                    abs(a.upperBound - b.upperBound) <= 0.05
            }
            for i in shared {
                guard let a = unchangedGrammar[i], let b = other.unchangedGrammar[i], aligned(a, b)
                else { return false }
            }
            for (a, b) in zip(locations, other.locations) where !aligned(a, b) { return false }
            return true
        }
    }

    struct SavedFollowingSupport: Sendable {
        fileprivate let standard: Bool
        fileprivate let insertion: FollowingInsertion?

        func admitsIndependent(_ other: Self, wordingMatches: Bool, untimedLiveDraft: Bool = false) -> Bool {
            guard wordingMatches else { return false }
            if standard && other.standard { return true }
            guard let insertion, let confirmed = other.insertion else { return false }
            return insertion.corroborates(confirmed, untimedLiveDraft: untimedLiveDraft)
        }
    }

    struct SavedFollowingReading {
        let transcription: DetailedTranscriptionResult
        let support: SavedFollowingSupport
        let preservesSavedComma: Bool
    }

    static func savedFollowingReading(_ reading: DetailedTranscriptionResult, saved: String, text: String,
                                      duration: TimeInterval) -> SavedFollowingReading? {
        guard let validation = validateSavedFollowing(reading, text: text, duration: duration) else { return nil }
        let original = saved.split(whereSeparator: \.isWhitespace)
        if !original.isEmpty, original.count + 1 == validation.proposed.count,
           original.elementsEqual(validation.proposed.dropFirst(), by: { $0.utf8.elementsEqual($1.utf8) }) {
            guard let opening = corroboratableFollowingOpening(reading, saved: saved, original: original,
                                                                duration: duration, validation: validation)
            else { return nil }
            return .init(transcription: reading, support: .init(standard: false, insertion: opening),
                         preservesSavedComma: false)
        }
        if let projected = projectFollowingComma(reading, saved: saved, validation: validation),
           let fields = validateSavedFollowing(projected, text: projected.text, duration: duration),
           let insertion = corroboratableFollowingInsertion(projected, saved: saved, text: projected.text,
                                                              duration: duration, validation: fields, projected: true) {
            // Even if every confidence is high, the exact other reading must
            // meet the joint timing and field-evidence checks.
            return .init(transcription: projected, support: .init(standard: false, insertion: insertion),
                         preservesSavedComma: true)
        }
        // A changed comma or other retained punctuation in a single-word
        // insertion must never fall back to the general high-score rule.
        guard !isFollowingInsertionWithChangedFields(saved: saved, proposed: validation.proposed) else { return nil }
        // Two high scores alone do not prove that an interior insertion
        // belongs at the same instant. Route these through joint timing even
        // when every word would pass the ordinary confidence threshold.
        let standard = interiorAddition(original, validation.proposed) == nil
            && reliableSavedFollowing(saved: saved, text: text, validation: validation)
        let insertion = corroboratableFollowingInsertion(reading, saved: saved, text: text, duration: duration,
                                                         validation: validation)
        guard standard || insertion != nil else { return nil }
        return .init(transcription: reading, support: .init(standard: standard, insertion: insertion),
                     preservesSavedComma: false)
    }

    private static func isFollowingInsertionWithChangedFields(saved: String, proposed: [Substring]) -> Bool {
        let original = saved.split(whereSeparator: \.isWhitespace)
        // A recogniser can split a comma into its own field. Count lexical
        // units before comparing the retained bytes, including punctuation.
        let before = original.map(followingWordKey).filter { !$0.isEmpty }
        let heard = proposed.map(followingWordKey).filter { !$0.isEmpty }
        if !before.isEmpty, heard.count == before.count + 1 {
            // The opening path above already handled an unaltered suffix.
            if before.elementsEqual(heard.dropFirst()) ||
                TranscriptRevisionQuality.sameWords(saved, proposed.dropFirst().joined(separator: " ")) { return true }
        }
        let index = zip(before, heard).prefix { $0.0 == $0.1 }.count
        guard index > 0, index < before.count, heard.count > before.count else { return false }
        // A second unrelated edit must not make a rejected projection
        // eligible again via the all-high-confidence fallback.
        guard heard.count == before.count + 1,
              zip(before.dropFirst(index), heard.dropFirst(index + 1)).allSatisfy({ $0.0 == $0.1 })
        else {
            let originalCommas = saved.lazy.filter { $0 == "," }.count
            let heardCommas = proposed.reduce(0) { $0 + $1.lazy.filter { $0 == "," }.count }
            return originalCommas != heardCommas
        }
        // This looser comparison only detects changes to reject. It never
        // qualifies a word or punctuation for publication.
        guard original.count + 1 == proposed.count else { return true }
        return !original.indices.allSatisfy { i in
            original[i].utf8.elementsEqual(proposed[i + (i < index ? 0 : 1)].utf8)
        }
    }

    private static func projectFollowingComma(_ reading: DetailedTranscriptionResult, saved: String,
                                              validation: FollowingFields) -> DetailedTranscriptionResult? {
        func differsByComma(_ a: Substring, _ b: Substring) -> Bool {
            (a.last == "," && a.dropLast().utf8.elementsEqual(b.utf8)) ||
                (b.last == "," && b.dropLast().utf8.elementsEqual(a.utf8))
        }
        let original = saved.split(whereSeparator: \.isWhitespace)
        let proposed = validation.proposed
        guard validation.exact, (6...255).contains(original.count), saved.utf8.count <= 4_096,
              reading.text.utf8.count <= 4_096, proposed.count == original.count + 1 else { return nil }
        let index = zip(original, proposed).prefix {
            $0.0.utf8.elementsEqual($0.1.utf8) || differsByComma($0.0, $0.1)
        }.count
        guard index > 0, index < original.count,
              TranscriptRevisionQuality.admitsPlainInsertion(proposed[index]),
              TranscriptRevisionQuality.admitsCorroboratedFollowingInsertion(proposed[index], in: reading.text) else { return nil }
        var commaIndex: Int?
        var words = reading.words
        for i in original.indices {
            let heardIndex = i + (i < index ? 0 : 1)
            let before = original[i]
            let heard = proposed[heardIndex]
            if before.utf8.elementsEqual(heard.utf8) { continue }
            guard commaIndex == nil, i > 0, i < original.count - 1, abs(heardIndex - index) > 1,
                  differsByComma(before, heard) else { return nil }
            let (bare, context) = before.last == "," ? (heard, reading.text) : (before, saved)
            guard TranscriptRevisionQuality.admitsPlainInsertion(bare),
                  TranscriptRevisionQuality.admitsCorroboratedFollowingInsertion(bare, in: context) else { return nil }
            commaIndex = heardIndex
            let word = words[heardIndex]
            words[heardIndex] = .init(word: String(before), start: word.start, end: word.end,
                                     confidence: word.confidence)
        }
        guard commaIndex != nil else { return nil }

        // Insert into the exact saved bytes; only the new word and its
        // separating space are new. Projection leaves all word times intact.
        let split = original[index].startIndex
        let text = String(saved[..<split]) + String(proposed[index]) + " " + String(saved[split...])
        return .init(text: text, words: words, language: reading.language, duration: reading.duration,
                     wordTimingCoverage: reading.wordTimingCoverage, whisperArchitecture: reading.whisperArchitecture)
    }

    private static func corroboratableFollowingOpening(_ reading: DetailedTranscriptionResult, saved: String,
                                                       original: [Substring], duration: TimeInterval,
                                                       validation: FollowingFields) -> FollowingInsertion? {
        let opener = validation.proposed[0]
        let openerKey = followingWordKey(opener)
        let expected = String(opener) + " " + saved
        guard original.count >= 2, duration.isFinite, validation.exact,
              expected.utf8.count <= 4_096, expected.utf8.elementsEqual(reading.text.utf8),
              validation.scores.allSatisfy({ $0 >= 0.90 }),
              !openerKey.isEmpty, openerKey != followingWordKey(original[0]),
              hasUniqueFollowingAnchors(original[0], original[1], in: original),
              let locations = followingLocations(0...2, in: reading, duration: duration) else { return nil }
        // An opening recovery keeps both readings at the full confidence threshold.
        return .init(position: 0, weakFields: [], locations: locations, unchangedGrammar: [:])
    }

    private static func hasUniqueFollowingAnchors(_ left: Substring, _ right: Substring,
                                                  in fields: [Substring]) -> Bool {
        let before = followingWordKey(left)
        let after = followingWordKey(right)
        let words = fields.map(followingWordKey).filter { !$0.isEmpty }
        return !before.isEmpty && !after.isEmpty &&
            zip(words, words.dropFirst()).filter({ $0.0 == before && $0.1 == after }).count == 1
    }

    private static func followingLocations(_ anchors: ClosedRange<Int>, in reading: DetailedTranscriptionResult,
                                           duration: TimeInterval) -> [Range<TimeInterval>]? {
        let phrase = reading.words[anchors]
        // The writer waits for a minimum sentence length. A local phrase
        // still needs to stay together before that minimum is reached.
        guard zip(phrase, phrase.dropFirst()).allSatisfy({ previous, next in next.start - previous.end <= 1.5 }) else { return nil }
        let segments = SentenceSegmenter.segment(words: reading.words, fullText: reading.text,
            fallbackDuration: duration, wordTimingCoverage: reading.wordTimingCoverage)
        let start = reading.words[anchors.lowerBound].start
        let end = reading.words[anchors.upperBound].end
        guard segments.contains(where: { !$0.words.isEmpty && $0.startTime <= start && $0.endTime >= end })
        else { return nil }
        return phrase.map { $0.start..<$0.end }
    }

    private static func corroboratableFollowingInsertion(_ reading: DetailedTranscriptionResult, saved: String,
                                                          text: String, duration: TimeInterval,
                                                          validation: FollowingFields,
                                                          projected: Bool = false) -> FollowingInsertion? {
        let fields = saved.split(whereSeparator: \.isWhitespace)
        let proposed = validation.proposed
        guard duration.isFinite, saved.utf8.count <= 4_096, text.utf8.count <= 4_096, validation.exact,
              let lexicalMean = LocalAudioRefinementDecode.revisionConfidence(reading.words), lexicalMean >= 0.90,
              validation.scores.allSatisfy({ $0 >= 0.35 }),
              let i = interiorAddition(fields, proposed),
              proposed[i - 1].last.map({ !".!?。！？".contains($0) }) == true else { return nil }
        let anchors = (i - 1)...(i + 1)
        let weakFields = Set(validation.scores.indices.filter { validation.scores[$0] < 0.90 })
        if projected || !weakFields.isEmpty {
            guard followingInsertion(saved: saved, proposed: proposed, minimumSavedFields: 6) == i,
                  TranscriptRevisionQuality.admitsCorroboratedFollowingInsertion(proposed[i], in: text)
            else { return nil }
        }
        guard weakFields.isDisjoint(with: anchors) else { return nil }

        // The adjacent pair must identify one location even when case or
        // outer punctuation varies elsewhere in the saved text.
        guard hasUniqueFollowingAnchors(proposed[i - 1], proposed[i + 1], in: fields),
              let locations = followingLocations(anchors, in: reading, duration: duration) else { return nil }

        // Inserting the new word must reproduce the observed sentence
        // byte-for-byte, including spaces, punctuation and Unicode form.
        let split = fields[i].startIndex
        let expected = String(saved[..<split]) + String(proposed[i]) + " " + String(saved[split...])
        guard expected.utf8.elementsEqual(text.utf8), saved.first?.isWhitespace == false,
              saved.last?.isWhitespace == false else { return nil }
        var grammar: [Int: Range<TimeInterval>] = [:]
        if anchors.allSatisfy({ validation.scores[$0] >= 0.95 }) {
            for field in weakFields {
                let word = String(proposed[field])
                if field == 0 {
                    guard i >= 3, validation.scores[field] >= 0.70,
                          ["a", "A", "an", "An", "the", "The", "I", "we", "We", "you", "You",
                           "he", "He", "she", "She", "it", "It", "they", "They"].contains(word) else { continue }
                } else {
                    // Exact readings only. Never combine extra uncertainty
                    // with a punctuation projection, or relax the threshold
                    // for content, names, modals, negations or instructions.
                    guard !projected, validation.scores[field] >= 0.80,
                          ["a", "an", "the", "is", "are", "was", "were", "be", "been", "being",
                           "my", "your", "his", "her", "its", "our", "their"].contains(word) else { continue }
                }
                grammar[field] = reading.words[field].start..<reading.words[field].end
            }
        }
        return .init(position: i, weakFields: weakFields, locations: locations, unchangedGrammar: grammar)
    }

    // Throttling — more conservative than pass-2 since this is idle-only
    private let batchesPerCycle = 3
    private let yieldDuration: TimeInterval = 15

    public struct RefinementResult: Sendable {
        public let attemptedCount: Int
        public let refinedCount: Int
        public let deferredCount: Int
        public let keptCount: Int
        public let skippedCount: Int
        public let failedCount: Int
        public let totalSentences: Int
        public internal(set) var automaticDispatch: AutomaticReviewDispatch = .noRequest
        /// A successful automatic lookup found no eligible recording. Failed
        /// or deferred preparation is deliberately not an empty selection.
        public internal(set) var emptySelection = false
    }

    public enum RunMode: Sendable {
        case automatic
        case manual
    }

    public init(
        transcriptionService: any TranscriptionProtocol,
        transcriptionQueries: AudioTranscriptionQueries,
        audioWriter: AudioSegmentWriter,
        storageRoot: URL,
        mediaReader: AudioRefinementMediaReader? = nil,
        automaticReader: AutomaticAudioReviewReader? = nil
    ) {
        self.init(transcriptionService: transcriptionService, transcriptionQueries: transcriptionQueries,
                  audioWriter: audioWriter, storageRoot: storageRoot, mediaReader: mediaReader,
                  automaticReader: automaticReader, power: {
                      (PowerStateMonitor.shared.isOnACPower, ProcessInfo.processInfo.isLowPowerModeEnabled)
                  })
    }

    // Deterministic power readings let the integration test exercise the
    // automatic path without depending on the build machine's power adapter.
    init(
        transcriptionService: any TranscriptionProtocol,
        transcriptionQueries: AudioTranscriptionQueries,
        audioWriter: AudioSegmentWriter,
        storageRoot: URL,
        mediaReader: AudioRefinementMediaReader? = nil,
        automaticReader: AutomaticAudioReviewReader? = nil,
        power: @escaping @Sendable () -> (onAC: Bool, lowPower: Bool)
    ) {
        self.transcriptionService = transcriptionService
        self.transcriptionQueries = transcriptionQueries
        self.audioWriter = audioWriter
        self.storageRoot = storageRoot
        self.mediaReader = mediaReader
        self.automaticReader = automaticReader ?? { transcriptionQueries }
        self.power = power
    }

    /// Work through eligible recordings until the batch limit or scheduling gate is reached.
    public func processAllPendingRefinements(
        runMode: RunMode = .automatic,
        maxBatches: Int? = nil,
        recentSince: Date? = nil,
        freshOnly: Bool = false,
        historicalBefore: Date? = nil,
        idleLowPowerPermitID: UUID? = nil
    ) async -> RefinementResult {
        guard !isRunning else {
            Log.warning("[ContextualRefinement] Already running, skipping", category: .processing)
            return RefinementResult(attemptedCount: 0, refinedCount: 0,
                deferredCount: BackgroundProcessingContext.explicitRequest ? 1 : 0,
                keptCount: 0, skippedCount: 0, failedCount: 0, totalSentences: 0)
        }

        let scope = AutomaticRefinementProgression.scope(since: recentSince, before: historicalBefore)
        let confirmationLane = scope.flatMap { ConfirmationLane($0) }
        let batchLimit = scope == nil ? maxBatches.map { max($0, 0) } : min(max(maxBatches ?? 1, 0), 1)
        if batchLimit == 0 {
            return RefinementResult(attemptedCount: 0, refinedCount: 0, deferredCount: 0, keptCount: 0, skippedCount: 0, failedCount: 0, totalSentences: 0)
        }

        isRunning = true
        defer { isRunning = false }

        var totalRefined = 0
        var totalDeferred = 0
        var totalKept = 0
        var totalSkipped = 0
        var totalFailed = 0
        var totalSentences = 0
        var batchesInCycle = 0
        var attemptedBatchPaths = Set<String>()
        // Missing originals and neighbours that repeat the same words share
        // one bounded allowance. Neither can supply an independent reading.
        let requireNearbyContext = runMode == .automatic || BackgroundProcessingContext.explicitRequest
        var screening = RefinementScreening()
        var dispatch = AutomaticReviewDispatch.noRequest
        var emptySelection = false
        var attemptedBatches: Int { screening.attempts }

        processingLoop: while !Task.isCancelled {
            if let batchLimit, attemptedBatches >= batchLimit { break }
            guard screening.canSelect() else { break }
            // A deferred third pass gives the next scheduling turn back to pass 2.
            if runMode == .automatic && !allowsAutomaticTurn(scheduled: scope != nil, idleLowPowerPermitID: idleLowPowerPermitID) {
                if scope != nil { dispatch = .interrupted }
                let reason = BackgroundProcessingContext.isCancelled ? "cancelled" : "idle_or_power_gate"
                Log.debug("[ContextualRefinement] phase=admission reason=\(reason)", category: .processing)
                break
            }

            if scope != nil, BackgroundProcessingContext.isCancelled {
                Log.debug("[ContextualRefinement] phase=selection reason=cancelled", category: .processing)
                break
            }

            // Only a supplementary read shares the remainder of the selection
            // budget. A timeout there must not cool down an untouched recording.
            let retryPoint = scope != nil ? automaticProgress : nil
            let reserved = runMode == .automatic && idleLowPowerPermitID == nil
                ? scope.flatMap { takeConfirmation(in: $0) } : nil
            let batchPaths: [String]
            var automaticCandidate: AutomaticRefinementProgression.Candidate? = nil
            do {
                if let turn = reserved?.turn, let scope {
                    // The ordinary history sweep might have backed this path off
                    // during the very same database outage. A reserved, bounded
                    // lookup revalidates exactly one row under the current policy
                    // and both media proofs, independent of that sweep's cooldown.
                    let checked = try await AudioTranscriptionQueries.$followingConfirmation.withValue(turn.position) {
                        try await AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(screening.selectionDeadline) {
                            try await automaticReader().selectAutomaticRefinement(inputPass: 2, scope: scope,
                                cursor: nil, excluding: [], requireNearbyContext: true)
                        }
                    }
                    try BackgroundProcessingContext.checkCancellation()
                    guard case .candidate(let candidate) = checked,
                          candidate.confirmationPosition == turn.position else {
                        screening.select()
                        screening.skipBeforeInference()
                        continue
                    }
                    automaticCandidate = candidate
                    batchPaths = [candidate.path]
                } else if let scope {
                    var progress = automaticProgress
                    defer { automaticProgress = progress }
                    let selected = try await AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(screening.selectionDeadline) {
                        try await progress.selectForReview(inputPass: 2, scope: scope,
                            freshOnly: freshOnly, requireNearbyContext: requireNearbyContext,
                            component: "ContextualRefinement", reader: automaticReader)
                    }
                    guard let candidate = selected else {
                        emptySelection = screening.selected == 0
                        break
                    }
                    automaticCandidate = candidate
                    batchPaths = [candidate.path]
                } else {
                    let fetchLimit = batchLimit.map { min(10, max($0 - attemptedBatches, 0)) } ?? 10
                    guard fetchLimit > 0 else { break }
                    let candidates = try await transcriptionQueries.getDistinctBatchPathsForContextualRefinement(limit: fetchLimit)
                    batchPaths = candidates.filter { !attemptedBatchPaths.contains($0) }
                }
            } catch {
                if let reserved {
                    if error is CancellationError || BackgroundProcessingContext.isCancelled {
                        restoreConfirmation(reserved)
                    } else if AutomaticRefinementProgression.deferralReason(error) != nil {
                        restoreConfirmation(reserved, transient: true)
                    }
                }
                if error is CancellationError || BackgroundProcessingContext.isCancelled {
                    totalDeferred += 1
                    Log.info("[ContextualRefinement] phase=selection reason=cancelled", category: .processing)
                } else if let reason = AutomaticRefinementProgression.deferralReason(error) {
                    totalDeferred += 1
                    Log.info("[ContextualRefinement] phase=selection reason=\(reason) outcome=deferred", category: .processing)
                } else {
                    totalFailed += 1
                    Log.error("[ContextualRefinement] phase=selection reason=candidate_query_failed", category: .processing)
                }
                break
            }

            guard !batchPaths.isEmpty else {
                Log.info("[ContextualRefinement] No more eligible recordings", category: .processing)
                break
            }

            for batchPath in batchPaths {
                if let batchLimit, attemptedBatches >= batchLimit { break }

                if Task.isCancelled, automaticCandidate == nil { break }

                attemptedBatchPaths.insert(batchPath)
                screening.select()
                var committed = false
                var retryUnattempted = false
                var awaitingIndependentRead = false
                // Release the turn even when a read or inference is interrupted.
                defer {
                    if let retryPoint, dispatch != .submitted,
                       BackgroundProcessingContext.isCancelled || dispatch.shouldRetryPreparedRecording {
                        // No speech ran. Retry the prepared row without
                        // classifying it as a media failure.
                        if let reserved { restoreConfirmation(reserved) }
                        else { automaticProgress = retryPoint }
                        if dispatch != .unavailable { dispatch = .interrupted }
                    } else if let reserved {
                        if dispatch == .submitted, !committed, let automaticCandidate {
                            automaticProgress.advance(automaticCandidate, needsCooldown: true, moveCursor: false)
                        } else if dispatch != .submitted && retryUnattempted {
                            restoreConfirmation(reserved, transient: true)
                        }
                    } else if retryUnattempted, screening.isExtraAutomaticLookup, let retryPoint {
                        automaticProgress = retryPoint
                        screening.skipBeforeInference()
                    } else if let automaticCandidate {
                        automaticProgress.advance(automaticCandidate, needsCooldown: !committed && !awaitingIndependentRead,
                                                  moveCursor: !freshOnly && historicalBefore == nil)
                    }
                }

                // Re-check idle and power before each batch.
                if runMode == .automatic && !allowsAutomaticTurn(scheduled: scope != nil, idleLowPowerPermitID: idleLowPowerPermitID) {
                    if scope != nil { dispatch = .interrupted }
                    totalDeferred += 1
                    let reason = BackgroundProcessingContext.isCancelled ? "cancelled" : "idle_or_power_gate"
                    Log.info("[ContextualRefinement] phase=admission reason=\(reason)", category: .processing)
                    break processingLoop
                }

                let lookupDeadline = screening.lookupDeadline
                let recording: AudioTranscriptionQueries.RefinementRecording
                let privacyFence: NativeMutationFence?
                do {
                    privacyFence = try mediaReader?.privacyPermit()
                    let original: AudioTranscriptionQueries.RefinementRecording?
                    if let automaticCandidate {
                        original = try await AutomaticRefinementProgression.retryBusyRead(until: lookupDeadline) { [automaticReader] in
                            try await automaticReader().automaticRecordingForRefinement(
                                batchAudioPath: batchPath, inputPass: automaticCandidate.inputPass
                            )
                        }
                        try BackgroundProcessingContext.checkCancellation()
                    } else {
                        original = try await transcriptionQueries.recordingForRefinement(batchAudioPath: batchPath, inputPass: 2)
                    }
                    if let turn = reserved?.turn, original?.startTime != turn.start {
                        screening.skipBeforeInference()
                        continue
                    }
                    guard let original else {
                        if BackgroundProcessingContext.explicitRequest { totalDeferred += 1 }
                        else { totalFailed += 1 }
                        Log.info("[ContextualRefinement] phase=recording reason=recording_unavailable", category: .processing)
                        continue
                    }
                    recording = original
                } catch {
                    if error is CancellationError || BackgroundProcessingContext.isCancelled {
                        totalDeferred += 1
                        Log.info("[ContextualRefinement] phase=recording reason=cancelled", category: .processing)
                    } else if automaticCandidate != nil, let reason = AutomaticRefinementProgression.deferralReason(error) {
                        if reserved != nil { retryUnattempted = true }
                        else if case AudioContextReadError.budgetExceeded = error { retryUnattempted = true }
                        totalDeferred += 1
                        Log.info("[ContextualRefinement] phase=recording reason=\(reason) outcome=deferred", category: .processing)
                    } else {
                        totalFailed += 1
                        Log.error("[ContextualRefinement] phase=recording reason=recording_query_failed", category: .processing)
                    }
                    break processingLoop
                }
                let fileURL = storageRoot.appendingPathComponent(batchPath)
                let version = SavedAACVersion(fileURL)
                let mediaIsCurrent: @Sendable () -> Bool = { SavedAACVersion(fileURL) == version }
                let confirmationTurn: ConfirmationTurn?
                if let confirmationLane, let automaticCandidate {
                    confirmationTurn = .init(lane: confirmationLane, position: automaticCandidate.confirmationPosition,
                                             start: recording.startTime)
                } else {
                    confirmationTurn = nil
                }
                let result = await processSingleBatch(batchPath, recording: recording, dispatch: &dispatch, fileURL: fileURL,
                    fileVersion: version, privacyFence: privacyFence, scoped: scope != nil, runMode: runMode,
                    lookupDeadline: lookupDeadline, idleLowPowerPermitID: idleLowPowerPermitID,
                    reserved: reserved, confirmationTurn: confirmationTurn)
                if case .failed = result {
                    Log.error("[ContextualRefinement] \(result.diagnostic)", category: .processing)
                } else {
                    Log.info("[ContextualRefinement] \(result.diagnostic)", category: .processing)
                }
                switch result {
                case .absentInput:
                    totalFailed += 1
                    screening.skipBeforeInference()
                    continue
                case .unavailableSource(let phase):
                    if phase == .commit, BackgroundProcessingContext.explicitRequest { totalDeferred += 1 }
                    else { totalFailed += 1 }
                case .deferred(let phase, let reason):
                    awaitingIndependentRead = phase == .context && reason == "confirm_without_hint"
                    retryUnattempted = phase == .context && (reason == "read_budget_exceeded" ||
                        (reserved != nil && (reason == "connection_busy" || reason == "privacy_read_unavailable")))
                    totalDeferred += 1
                    break processingLoop
                case .refined(let sentenceCount):
                    committed = true
                    totalRefined += 1
                    totalSentences += sentenceCount
                case .keptExisting(_, let snapshot, let legacyFence, _, _, _):
                    do {
                        try BackgroundProcessingContext.checkCancellation()
                        committed = try await transcriptionQueries.markWordingReviewed(batchAudioPath: batchPath,
                            expected: recording, expectedContext: snapshot?.text, contextProof: snapshot,
                            privacyFence: privacyFence ?? legacyFence, mediaIsCurrent: {
                                mediaIsCurrent() && AudioRefinementMediaReader.accessIsCurrent(legacyFence)
                            })
                    } catch {
                        if !BackgroundProcessingContext.isCancelled, !(error is CancellationError),
                           AutomaticRefinementProgression.deferralReason(error) == nil {
                            totalFailed += 1
                            Log.error("[AudioRevision] outcome=review_receipt_failed", category: .processing)
                            continue
                        }
                    }
                    if committed { totalKept += 1 }
                    else {
                        totalDeferred += 1
                        Log.info("[AudioRevision] outcome=review_receipt_deferred", category: .processing)
                    }
                case .skipped(let reason):
                    totalSkipped += 1
                    if automaticCandidate != nil, requireNearbyContext,
                       reason == "overlap_only" || reason == "unverified_following" || reason == "stale_confirmation" {
                        // A stale confirmation gives the remaining budget back
                        // to the normal scan. Only ordinary selections move its cursor.
                        screening.skipBeforeInference()
                        continue
                    }
                    if automaticCandidate == nil, reason != "overlap_only", reason != "no_context" {
                        await retireBatchCandidate(batchPath, status: .refinementSkipped, reason: reason, recording: recording,
                            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent)
                    }
                case .failed(_, let reason):
                    totalFailed += 1
                    if automaticCandidate == nil {
                        await retireBatchCandidate(batchPath, status: .refinementFailed, reason: reason, recording: recording,
                            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent)
                    }
                }

                batchesInCycle += 1
                if batchesInCycle >= batchesPerCycle {
                    batchesInCycle = 0
                    try? await Task.sleep(for: .milliseconds(Int64(yieldDuration * 1_000)), clock: .continuous)
                }
            }
        }

        if screening.selected > 0 {
            Log.info("[ContextualRefinement] Complete: attempted=\(attemptedBatches) deferred=\(totalDeferred) kept=\(totalKept) \(totalRefined) refined, \(totalSkipped) skipped, \(totalFailed) failed, \(totalSentences) sentences", category: .processing)
        }
        return RefinementResult(
            attemptedCount: attemptedBatches,
            refinedCount: totalRefined,
            deferredCount: totalDeferred,
            keptCount: totalKept,
            skippedCount: totalSkipped,
            failedCount: totalFailed,
            totalSentences: totalSentences,
            automaticDispatch: dispatch,
            emptySelection: emptySelection
        )
    }

    public var isCurrentlyRunning: Bool { isRunning }

    // MARK: - Idle Detection

    private nonisolated func allowsAutomaticTurn(scheduled: Bool, idleLowPowerPermitID: UUID?) -> Bool {
        guard (try? BackgroundProcessingContext.checkCancellation()) != nil else { return false }
        let permit = scheduled ? BackgroundProcessingContext.permit : nil
        let hasPermit = permit != nil
        let reading = power()
        if reading.lowPower {
            // The scoped caller can read at most one recording. An unrelated
            // permit or a change to battery power must not enable this path.
            guard let permit, permit.id == idleLowPowerPermitID, permit.threadCount == 1 else { return false }
            return reading.onAC
        }
        return Self.allowsAutomaticTurn(onAC: reading.onAC,
            lowPower: reading.lowPower, hasPermit: hasPermit,
            idleSeconds: hasPermit ? 0 : min(
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved),
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)))
    }

    static func allowsAutomaticTurn(onAC: Bool, lowPower: Bool, hasPermit: Bool, idleSeconds: Double) -> Bool {
        onAC && !lowPower && (hasPermit || idleSeconds >= 300)
    }

    // MARK: - Private

    private func processSingleBatch(_ batchPath: String, recording: AudioTranscriptionQueries.RefinementRecording,
                                    dispatch: inout AutomaticReviewDispatch, fileURL: URL, fileVersion: SavedAACVersion?,
                                    privacyFence: NativeMutationFence?, scoped: Bool,
                                    runMode: RunMode, lookupDeadline: ContinuousClock.Instant?, idleLowPowerPermitID: UUID?,
                                    reserved: PendingConfirmation?, confirmationTurn: ConfirmationTurn?) async -> AudioRefinementBatchResult {
        guard !BackgroundProcessingContext.isCancelled else { return .deferred(phase: .recording) }
        // 1. Get neighboring batch text for context
        var prompt: String
        let selectedContext: AudioTranscriptionQueries.RefinementContext
        do {
            // Manual and automatic reads need the same track, origin and
            // freshness checks. A closer row can belong to another conversation.
            let nearby: AudioTranscriptionQueries.RefinementContext?
            if scoped {
                nearby = try await AutomaticRefinementProgression.retryBusyRead(until: lookupDeadline) { [automaticReader] in
                    try await automaticReader().automaticRefinementContext(forBatchPath: batchPath, recording: recording)
                }
            } else {
                nearby = try await transcriptionQueries.refinementContext(forBatchPath: batchPath, recording: recording)
            }
            try BackgroundProcessingContext.checkCancellation()
            if reserved != nil, nearby?.savedFollowing == nil { return .skipped(reason: "stale_confirmation") }
            guard let nearby else { return .skipped(reason: "no_context") }
            guard !nearby.usesFollowingWords || (scoped && runMode == .automatic && mediaReader != nil)
            else { return .skipped(reason: "no_context") }
            selectedContext = nearby
            // Prompting with the five seconds shared by adjacent files can
            // make Whisper skip the opening.
            prompt = Self.independentContext(nearby.text, saved: recording.inputText)
        } catch {
            if error is CancellationError || BackgroundProcessingContext.isCancelled { return .deferred(phase: .context) }
            if scoped, let reason = AutomaticRefinementProgression.deferralReason(error) {
                return .deferred(phase: .context, reason: reason)
            }
            return .failed(phase: .context, reason: "neighbor_query_failed")
        }

        // A second decode with the very same inputs cannot establish that
        // a context check took place. Allow a later independent neighbour.
        guard !prompt.isEmpty else { return .skipped(reason: "overlap_only") }

        // 3. Resolve and decode batch audio
        let automatic = scoped && runMode == .automatic && mediaReader != nil
        let manual = runMode == .manual && BackgroundProcessingContext.explicitRequest
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .missingFile(fileURL, version: fileVersion, automatic: automatic, privacy: privacyFence)
        }

        guard let fileVersion else { return .unavailableSource(phase: .media) }
        let requiresManifest = scoped || recording.requiresRegisteredMedia
        let decoded: AudioFileDecoder.DecodedAudio
        let legacyFence: NativeMutationFence?
        let originalManifest: AudioMediaManifest?
        do {
            try privacyFence?.withAdmission {}
            if requiresManifest {
                guard let mediaReader else { return .deferred(phase: .media, reason: "reader_unavailable") }
                let legacy = manual && !recording.requiresRegisteredMedia ? (storageRoot, recording.startTime) : nil
                (decoded, legacyFence, originalManifest) = try await mediaReader.decode(path: batchPath, source: recording.source, file: fileURL,
                    version: fileVersion, legacy: legacy)
            } else {
                decoded = try AudioFileDecoder.decodeToPCM(fileURL: fileURL)
                legacyFence = nil
                originalManifest = nil
            }
            guard SavedAACVersion(fileURL) == fileVersion else { return .unavailableSource(phase: .media) }
        } catch {
            // A decode can fail on the same turn that loses power admission.
            // Keep the selection available when no inference could start.
            if automatic, (error as? ExactAudioDecodeError) == .decodeFailed,
               !BackgroundProcessingContext.isCancelled,
               !allowsAutomaticTurn(scheduled: scoped, idleLowPowerPermitID: idleLowPowerPermitID) {
                dispatch = .interrupted
                return .deferred(phase: .media, reason: "power_changed")
            }
            return .mediaFailure(error, automatic: automatic, requiresManifest: requiresManifest, privacy: privacyFence)
        }

        let contextSnapshot: AudioTranscriptionQueries.RefinementContext?
        let files: AudioRefinementMediaReader.FollowingFiles?
        let input: PendingConfirmation.Digest?
        let confirmation: PendingConfirmation?
        if selectedContext.savedFollowing != nil {
            do {
                guard automatic, idleLowPowerPermitID == nil, let privacyFence, let mediaReader, let originalManifest,
                      let authority = AudioTranscriptionQueries.automaticReviewAdmission
                else { return .skipped(reason: "unverified_following") }
                // At most three separate files in the 30-second window. One
                // overlapping or unavailable file must not mask a usable one.
                var chosen: (AudioTranscriptionQueries.SavedFollowing, AudioRefinementMediaReader.FollowingFiles)?
                for choice in selectedContext.savedCandidates {
                    try BackgroundProcessingContext.checkCancellation()
                    try privacyFence.withAdmission {}
                    try authority.withAdmission {}
                    do {
                        if let pair = try await mediaReader.followingFiles(for: choice, recording: recording,
                            original: originalManifest, root: storageRoot, version: fileVersion, privacy: privacyFence) {
                            chosen = (choice, pair)
                            break
                        }
                    } catch {
                        if error is CancellationError || AutomaticRefinementProgression.deferralReason(error) != nil {
                            throw error
                        }
                    }
                }
                guard let (cue, pair) = chosen, let verified = selectedContext.selecting(cue) else {
                    return .skipped(reason: "unverified_following")
                }
                prompt = Self.independentContext(verified.text, saved: recording.inputText)
                guard !prompt.isEmpty else { return .skipped(reason: "overlap_only") }
                let fingerprint = try confirmationInput(recording: recording, cue: cue, files: pair)
                confirmations.removeAll { !$0.current }
                let prior = confirmations.first { $0.privacy === privacyFence && $0.authority === authority &&
                    $0.input == fingerprint }
                if let reserved, prior?.input != reserved.input {
                    return .skipped(reason: "stale_confirmation")
                }
                let matches: (@Sendable (String) -> Bool)?
                if let prior {
                    matches = { [confirmationKey] wording in
                        prior.current && HMAC<SHA256>.isValidAuthenticationCode(prior.wording,
                            authenticating: Data(wording.utf8), using: confirmationKey)
                    }
                } else {
                    matches = nil
                }
                guard let context = verified.verifyingSavedFollowing(media: {
                    pair.current() && (prior?.current ?? true)
                }, matches: matches) else { return .deferred(phase: .context) }
                input = fingerprint
                confirmation = prior
                files = pair
                contextSnapshot = context
            } catch {
                if error is CancellationError || BackgroundProcessingContext.isCancelled ||
                    !AudioRefinementMediaReader.accessIsCurrent(privacyFence) {
                    return .deferred(phase: .context)
                }
                return .skipped(reason: "unverified_following")
            }
        } else {
            files = nil
            input = nil
            confirmation = nil
            contextSnapshot = selectedContext
        }

        let windows = LocalAudioRefinementDecode.excerptWindows(for: recording, manifest: originalManifest,
                                                                queries: transcriptionQueries)
        // Decoding releases the actor. A neighbour can change or lose access
        // before inference. Recheck here and under the final write transaction.
        if scoped, recording.isRetainedWindowedExcerpt || files != nil {
            do {
                guard let contextSnapshot,
                      let stillAvailable = try await automaticReader().automaticRefinementContext(
                        forBatchPath: batchPath, recording: recording),
                      stillAvailable.selecting(contextSnapshot.savedFollowing) == contextSnapshot
                else { return .deferred(phase: .context, reason: "context_changed") }
            } catch {
                return .deferred(phase: .context, reason: "context_unavailable")
            }
        }
        // 4. Re-read the original recording with a text hint.
        // Media and model work can each outlast a power-source change. Check
        // here as well as on the governor's next environment observation.
        let stillAdmitted: @Sendable () -> Bool = { [self] in
            runMode != .automatic || allowsAutomaticTurn(scheduled: scoped, idleLowPowerPermitID: idleLowPowerPermitID)
        }
        if !stillAdmitted() {
            dispatch = .interrupted
            return .deferred(phase: .inference, reason: "power_changed")
        }
        let decision: AudioTranscriptionDecision
        do {
            try privacyFence?.withAdmission {}
            try legacyFence?.withAdmission {}
            if scoped {
                decision = try await LocalAudioRefinementDecode.$promptSource.withValue(contextSnapshot) {
                    try LocalAudioRefinementDecode.checkPromptSource()
                    return try await LocalAudioRefinementDecode.run(decoded, service: transcriptionService,
                        prompt: confirmation == nil ? prompt : nil, dispatch: &dispatch,
                        automatic: automatic, admitted: stillAdmitted)
                }
            } else {
                decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
                    audioData: decoded.data, sampleRate: decoded.sampleRate, channels: 1,
                    transcriptionService: transcriptionService, wordLevel: true, initialPrompt: prompt)
            }
            try BackgroundProcessingContext.checkCancellation()
            if !stillAdmitted() { return .deferred(phase: .commit, reason: "power_changed") }
            try privacyFence?.withAdmission {}
            try legacyFence?.withAdmission {}
        } catch {
            if error is CancellationError || BackgroundProcessingContext.isCancelled { return .deferred(phase: .inference) }
            return .failed(phase: .inference, reason: "transcription_failed")
        }
        if let files {
            do {
                guard let mediaReader, try await mediaReader.confirmFollowingFiles(files) else {
                    return .deferred(phase: .context, reason: "context_changed")
                }
            } catch {
                return .deferred(phase: .context, reason: "context_unavailable")
            }
        }
        let saved = recording.inputText
        let completion: ExcerptReadingAgreement.Completion?
        if automatic, files == nil, decision.status == .transcribed, decision.qualityFlags.isEmpty,
           decision.audioVariant == .raw, decision.attempts == 1, let privacyFence, let originalManifest,
           let rowID = recording.retainedWindowedExcerptID, let agreement = mediaReader?.agreement {
            completion = agreement.completingTiming(rowID: rowID, start: recording.startTime, saved: saved,
                manifest: originalManifest, privacyFence: privacyFence, reading: decision.transcription,
                prompt: prompt, queries: transcriptionQueries)
        } else {
            completion = nil
        }
        func segment(_ reading: DetailedTranscriptionResult) -> [SentenceSegmenter.Sentence] {
            SentenceSegmenter.segment(words: reading.words, fullText: reading.text, fallbackDuration: decoded.duration,
                                      wordTimingCoverage: reading.wordTimingCoverage)
        }
        let decodedReading = completion?.reading ?? decision.transcription
        let decodedSentences = segment(decodedReading)
        let decodedText = decision.shouldStoreText ? decodedSentences.map(\.text).joined(separator: " ") : ""
        let following: SavedFollowingReading?
        if input != nil, decision.status == .transcribed, decision.qualityFlags.isEmpty,
           decision.audioVariant == .raw, decision.attempts == 1 {
            following = Self.savedFollowingReading(decodedReading, saved: saved, text: decodedText,
                                                   duration: decoded.duration)
        } else {
            following = nil
        }
        let transcription = following?.transcription ?? decodedReading
        let sentences = following?.preservesSavedComma == true ? segment(transcription) : decodedSentences
        let candidate = decision.shouldStoreText ? sentences.map(\.text).joined(separator: " ") : ""
        let confirmedEnding = transcription.wordTimingCoverage == .complete &&
            contextSnapshot?.usesFollowingWords == true && contextSnapshot?.supportsWording(candidate) == true
        let neighbours = transcriptionQueries.neighbouringSpeech(for: recording, confirmedEnding: confirmedEnding)
        let quality = TranscriptRevisionQuality.evaluateRecording(stage: .context, saved: saved, candidate: candidate,
            result: transcription, candidateIsClean: decision.status == .transcribed,
            verifiedExcerptDuration: recording.isRetainedWindowedExcerpt ? decoded.duration : nil,
            completesAgreedTiming: completion != nil,
            excerptWindows: windows,
            liveReadingDuration: recording.hasLiveWordOrigin && !recording.isRetainedWindowedExcerpt ? decoded.duration : nil,
            previousWordTimings: recording.inputPass == 2)
            .checkingSharedAudio(neighbours,
                stage: .context, saved: saved, candidate: candidate, reading: transcription, timed: true)
        let repair: ExcerptReadingAgreement.Spelling?
        if !quality.accept, completion == nil, automatic, contextSnapshot != nil,
           contextSnapshot?.usesFollowingWords != true,
           decision.status == .transcribed, decision.qualityFlags.isEmpty,
           decision.audioVariant == .raw, decision.attempts == 1, let privacyFence, let originalManifest,
           let rowID = recording.retainedWindowedExcerptID, let agreement = mediaReader?.agreement {
            repair = agreement.spelling(rowID: rowID, start: recording.startTime, saved: saved,
                manifest: originalManifest, privacyFence: privacyFence, reading: transcription,
                prompt: prompt, queries: transcriptionQueries)
        } else {
            repair = nil
        }
        let selected = repair.map(TranscriptRevisionQuality.spellingMeasurement) ?? quality
        Log.info("[AudioRevision] " + selected.diagnostic, category: .processing)
        guard selected.accept, !recording.isUnmarkedShortReply else {
            return .keptExisting(reason: "revision_quality", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
        }
        guard Self.acceptsContextualRevision(saved: saved, candidate: repair?.text ?? candidate,
                                            prompt: prompt, originalHint: contextSnapshot?.text, allowsUnchanged: !scoped) else {
            return .keptExisting(reason: "no_contextual_improvement", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
        }

        var writerContext = contextSnapshot
        var preserveWholeRecording = false
        if let input, let privacyFence, let authority = AudioTranscriptionQueries.automaticReviewAdmission {
            guard let following, let contextSnapshot,
                  candidate.utf8.elementsEqual(following.transcription.text.utf8) else {
                return .keptExisting(reason: "uncertain_following", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
            }
            if let confirmation {
                // Restrict the shared-opener exception to whole-recording
                // playback. A timed reading must meet the original rule.
                let untimed = recording.isUntimedNativeContextDraft && windows == nil
                let matches: @Sendable (String) -> Bool = { [support = following.support] wording in
                    confirmation.support.admitsIndependent(support,
                        wordingMatches: contextSnapshot.supportsWording(wording), untimedLiveDraft: untimed)
                }
                guard matches(candidate),
                      let confirmedContext = contextSnapshot.verifyingSavedFollowing(media: {
                          contextSnapshot.admitsMedia()
                      }, matches: matches) else {
                    return .keptExisting(reason: "uncertain_following", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
                }
                // Revised text may be clear even if the timestamps of
                // unchanged words are not. Keep the original playback extent
                // when agreement depended on this exception.
                preserveWholeRecording = untimed &&
                    !confirmation.support.admitsIndependent(following.support, wordingMatches: true)
                writerContext = confirmedContext
            } else {
                guard !BackgroundProcessingContext.isCancelled, contextSnapshot.admitsMedia(),
                      AudioRefinementMediaReader.accessIsCurrent(authority) else { return .deferred(phase: .context) }
                confirmations.removeAll { !$0.current || $0.input == input }
                if confirmations.count >= 8 { confirmations.removeFirst() }
                let wording = HMAC<SHA256>.authenticationCode(for: Data(candidate.utf8), using: confirmationKey)
                confirmations.append(.init(input: input, wording: wording, support: following.support,
                    privacy: privacyFence, authority: authority, turn: confirmationTurn))
                return .deferred(phase: .context, reason: "confirm_without_hint")
            }
        }
        guard writerContext?.supportsWording(candidate) != false else {
            return .keptExisting(reason: "revision_quality", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
        }

        // Contextual refinement shares the immutable raw batch with earlier passes.
        let transcriptAudioPath = AudioStoragePolicy.canonicalTranscriptPath(
            batchAudioPath: batchPath
        )

        // 10. Build pass-3 records
        func makeRecords() -> [AudioTranscriptionQueries.TranscriptionBatchRecord] {
            let playback = preserveWholeRecording
                ? SentenceSegmenter.segment(words: [], fullText: candidate, fallbackDuration: decoded.duration)
                : LocalAudioRefinementDecode.playbackSentences(sentences, candidate: candidate,
                    for: recording, windows: windows, duration: decoded.duration)
            return playback.map { sentence in
                (sessionID: nil, text: sentence.text,
                 startTime: recording.startTime.addingTimeInterval(sentence.startTime),
                 endTime: recording.startTime.addingTimeInterval(sentence.endTime),
                 source: recording.source, confidence: sentence.confidence, words: sentence.words,
                 audioPath: transcriptAudioPath, transcriptionPass: 3, batchAudioPath: batchPath,
                 transcriptStatus: decision.status.rawValue, detectedLanguage: transcription.language,
                 audioVariant: decision.audioVariant.rawValue, qualityFlags: Self.qualityFlags(decision))
            }
        }

        // 11. Atomically publish the new revision against the exact input and context.
        do {
            try BackgroundProcessingContext.checkCancellation()
            let mediaIsCurrent: @Sendable () -> Bool = { [transcriptionQueries] in
                SavedAACVersion(fileURL) == fileVersion && AudioRefinementMediaReader.accessIsCurrent(legacyFence)
                    && completion?.isCurrent() != false
                    && transcriptionQueries.neighbouringSpeech(for: recording, confirmedEnding: confirmedEnding) == neighbours
            }
            let inserted: [Int64]
            if let repair {
                // Never pass the rejected sentence or borrowed times to the writer.
                guard let privacyFence, let contextSnapshot else { return .deferred(phase: .commit) }
                inserted = try await transcriptionQueries.saveSpellingReview(repair, expected: recording,
                    context: contextSnapshot.text, contextProof: contextSnapshot,
                    privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent)
            } else {
                let records = makeRecords()
                guard !records.isEmpty else { return .skipped(reason: "empty_replacement_batch") }
                inserted = try await transcriptionQueries.replacePass2RecordsForBatch(
                    batchAudioPath: batchPath, with: records, expectedRecording: recording,
                    expectedContext: writerContext?.text, contextProof: writerContext,
                    privacyFence: privacyFence ?? legacyFence, mediaIsCurrent: mediaIsCurrent)
            }
            guard !inserted.isEmpty else {
                // The writer also returns an empty receipt when it rolls back a revoked permit.
                if BackgroundProcessingContext.isCancelled { return .deferred(phase: .commit) }
                return .unavailableSource(phase: .commit)
            }
            NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
            return .refined(sentenceCount: inserted.count)
        } catch ConversationAudioLineage.SpellingDisposition.linkedOpening {
            if Task.isCancelled || BackgroundProcessingContext.isCancelled { return .deferred(phase: .commit) }
            return .keptExisting(reason: "linked_opening", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
        } catch ConversationAudioLineage.SpellingDisposition.linkedTail {
            // The transaction deliberately preserved a neighbouring recording's
            // opening. Acknowledge the review through the normal fenced writer
            // so we do not repeatedly decode an already settled draft.
            if Task.isCancelled || BackgroundProcessingContext.isCancelled { return .deferred(phase: .commit) }
            return .keptExisting(reason: "linked_tail", contextSnapshot: contextSnapshot, legacyFence: legacyFence)
        } catch {
            if error is CancellationError || BackgroundProcessingContext.isCancelled { return .deferred(phase: .commit) }
            return .failed(phase: .commit, reason: "replace_failed")
        }
    }

    private func retireBatchCandidate(
        _ batchPath: String,
        status: AudioTranscriptStatus,
        reason: String,
        recording: AudioTranscriptionQueries.RefinementRecording,
        privacyFence: NativeMutationFence?, mediaIsCurrent: @escaping @Sendable () -> Bool
    ) async {
        guard recording.inputPass == 2 else { return }
        do {
            try BackgroundProcessingContext.checkCancellation()
            _ = try await transcriptionQueries.markBatchRefinementAttempted(
                batchAudioPath: batchPath,
                transcriptionPass: recording.inputPass,
                transcriptStatus: status.rawValue,
                qualityFlag: reason, expectedRecording: recording,
                privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent
            )
        } catch {
            Log.error("[ContextualRefinement] phase=commit reason=candidate_retirement_failed", category: .processing)
        }
    }

    // MARK: - Helpers

    static func independentContext(_ prior: String, saved: String) -> String {
        AudioRefinementHint.independentContext(prior, saved: saved)
    }

    /// Context is a hint for rescuing uncertain words. It supplies no evidence
    /// that words already heard in this recording can be removed.
    static func acceptsContextualRevision(saved: String, candidate: String, prompt: String, originalHint: String? = nil,
                                          allowsUnchanged: Bool = false) -> Bool {
        guard saved.utf8.count <= 4_096, candidate.utf8.count <= 4_096, prompt.utf8.count <= 4_096,
              (originalHint?.utf8.count ?? 0) <= 4_096 else { return false }
        let apostrophes = CharacterSet(charactersIn: "'")
        let currencyAndPercent = "$£€¥%"
        func words(_ text: String) -> [String] {
            text.lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && !currencyAndPercent.contains($0) })
                .map { $0.trimmingCharacters(in: apostrophes) }.filter { !$0.isEmpty }
        }
        func sentenceWords(_ text: String) -> [[String]] {
            text.split(whereSeparator: { ".!?。！？\n".contains($0) }).map { words(String($0)) }
                .filter { !$0.isEmpty }
        }
        let sentences = sentenceWords(saved)
        let before = sentences.flatMap { $0 }
        let proposed = sentenceWords(candidate), prior = sentenceWords(prompt)
        let after = proposed.flatMap { $0 }
        let context = prior.flatMap { $0 }
        // The omitted end of an earlier hint contains overlapping speech.
        // Those words can veto a reintroduced copy, but never reach inference.
        let original = originalHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? prompt
        let omitted = original.hasPrefix(prompt) ? sentenceWords(String(original.dropFirst(prompt.count))) : []
        let overlap = omitted.flatMap { $0 }
        guard !before.isEmpty, after.count >= before.count, after.count <= 256,
              context.count + overlap.count <= 256 else { return false }
        if before == after { return allowsUnchanged }

        func contains(_ span: ArraySlice<String>, in source: [String]) -> Bool {
            guard !span.isEmpty, span.count <= source.count else { return false }
            return (0...(source.count - span.count)).contains { start in
                source[start..<(start + span.count)].elementsEqual(span)
            }
        }
        func isHintExcerpt(_ span: ArraySlice<String>) -> Bool {
            contains(span, in: context) || contains(span, in: overlap)
        }
        guard after.count < 3 || !isHintExcerpt(after[...]) else { return false }

        func phrases(_ words: [String], length: Int) -> [[String]] {
            words.indices.dropLast(length - 1).map { Array(words[$0..<($0 + length)]) }
        }
        let wholeHintTriples = Set(phrases(context, length: 3) + phrases(overlap, length: 3))
        let hintSentences = prior + omitted
        let hintTriples = Set(hintSentences.flatMap { phrases($0, length: 3) })
        let hintPairs = Set(hintSentences.flatMap { phrases($0, length: 2) })
        let savedPairs = Set(sentences.flatMap { phrases($0, length: 2) })
        let savedWords = Set(before)
        var sentenceEnds = Set<Int>()
        var edgePairs = Set<Int>()
        var total = 0
        for sentence in proposed {
            if sentence.count >= 2 {
                edgePairs.insert(total)
                edgePairs.insert(total + sentence.count - 2)
            }
            total += sentence.count
            sentenceEnds.insert(total)
        }
        func echoesContext(_ changed: ArraySlice<String>, substituting: Bool = false) -> Bool {
            guard !changed.isEmpty else { return false }
            if !substituting, changed.count <= 2, changed.contains(where: { !savedWords.contains($0) }),
               isHintExcerpt(changed) { return true }
            // At either edge there may be only one neighbour available to
            // anchor a copied word. Keep actual sentence breaks on both sides.
            if edgePairs.contains(where: { i in
                let edge = i..<(i + 2)
                return edge.overlaps(changed.startIndex..<changed.endIndex) &&
                    hintPairs.contains(Array(after[edge]))
            }) { return true }
            // Check every triple touching a change. Preserve the stricter
            // existing check for whole new phrases, even if repunctuated.
            let start = max(after.startIndex, changed.startIndex - 2)
            let end = min(after.endIndex, changed.endIndex + 2)
            return after[start..<end].indices.dropLast(2).contains { i in
                let triple = Array(after[i..<(i + 3)])
                if i >= changed.startIndex, i + 3 <= changed.endIndex {
                    return wholeHintTriples.contains(triple)
                }
                // Don't manufacture a match by joining unrelated sentences.
                // Pure additions can introduce their own punctuation.
                if substituting, sentenceEnds.contains(i + 1) || sentenceEnds.contains(i + 2) { return false }
                return hintTriples.contains(triple)
            }
        }

        let criticalWords: Set<String> = [
            "no", "not", "never", "neither", "nor", "without", "cannot", "unable",
            "dont", "doesnt", "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent",
            "wasnt", "werent", "hasnt", "havent", "hadnt", "mustnt",
            "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
            "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
            "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion", "trillion"
        ]
        func isCritical(_ word: String) -> Bool {
            word.contains(where: { $0.isNumber || currencyAndPercent.contains($0) }) ||
                word.hasSuffix("n't") || criticalWords.contains(word)
        }
        func copiesSavedPhrase(_ inserted: ArraySlice<String>) -> Bool {
            inserted.indices.dropLast().contains { i in
                !sentenceEnds.contains(i + 1) && savedPairs.contains(Array(after[i..<(i + 2)]))
            }
        }
        func preservesGap(_ old: ArraySlice<String>, _ new: ArraySlice<String>) -> Bool {
            old.count <= 2 && old.count <= new.count &&
                old.filter(isCritical) == new.filter(isCritical) && !echoesContext(new, substituting: !old.isEmpty) &&
                (!old.isEmpty || !copiesSavedPhrase(new))
        }

        // A fragmentary second pass can be replaced by substantially fuller
        // speech. Do not use that exception to replace a number or negation,
        // or to fill the missing speech with wording from the prompt.
        if before.count <= 5, sentences.count == 1, !before.contains(where: isCritical), after.count >= max(8, before.count * 2) {
            var matched = 0
            for word in after where matched < before.count && before[matched] == word {
                matched += 1
            }
            if matched < before.count { return !echoesContext(after[...]) }
        }

        // Align shared words in order. A short substitution can repair wording,
        // but an unanchored stretch or a gap with fewer words loses evidence.
        let stride = after.count + 1
        var lengths = [Int](repeating: 0, count: (before.count + 1) * stride)
        for i in before.indices.reversed() {
            for j in after.indices.reversed() {
                lengths[i * stride + j] = before[i] == after[j]
                    ? 1 + lengths[(i + 1) * stride + j + 1]
                    : max(lengths[(i + 1) * stride + j], lengths[i * stride + j + 1])
            }
        }
        var i = 0, j = 0, beforeGap = 0, afterGap = 0
        var matches = Set<Int>()
        while i < before.count && j < after.count {
            if before[i] == after[j] {
                guard preservesGap(before[beforeGap..<i], after[afterGap..<j]) else { return false }
                matches.insert(i)
                i += 1
                j += 1
                beforeGap = i
                afterGap = j
            } else if lengths[(i + 1) * stride + j] > lengths[i * stride + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        guard preservesGap(before[beforeGap...], after[afterGap...]) else { return false }
        var offset = 0
        for sentence in sentences {
            let end = offset + sentence.count
            guard (offset..<end).contains(where: { matches.contains($0) }) else { return false }
            offset = end
        }
        return true
    }

    private static func calculateRMS(_ audioData: Data) -> Double {
        let int16Count = audioData.count / 2
        guard int16Count > 0 else { return 0 }
        var sumSquares: Double = 0
        audioData.withUnsafeBytes { buffer in
            let samples = buffer.bindMemory(to: Int16.self)
            for i in 0..<int16Count {
                let normalized = Double(samples[i]) / 32768.0
                sumSquares += normalized * normalized
            }
        }
        return (sumSquares / Double(int16Count)).squareRoot()
    }

    private static func isHallucination(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
        let lower = trimmed.lowercased()

        let knownExact: Set<String> = [
            "thank you", "thanks", "thank", "you", "bye",
            "uh", "um", "oh", "i'm", "so", "okay", "ok"
        ]
        if knownExact.contains(lower) { return true }

        let knownSubstrings = [
            "thanks for watching", "thank you for watching",
            "please subscribe", "like and subscribe",
            "hit the like", "hit the bell",
            "subtitles by", "translated by",
            "i hope you enjoyed", "see you in the next",
            "don't forget to subscribe", "leave a comment",
            "i'll see you in the next video",
            "so i'm going to go ahead and"
        ]
        for phrase in knownSubstrings {
            if lower.contains(phrase) { return true }
        }

        let words = trimmed.split(separator: " ").map(String.init)
        if words.count <= 2 { return true }
        guard words.count >= 4 else { return false }

        for phraseLen in 2...min(4, words.count / 2) {
            var phraseCounts: [String: Int] = [:]
            for i in 0...(words.count - phraseLen) {
                let phrase = words[i..<(i + phraseLen)].joined(separator: " ").lowercased()
                phraseCounts[phrase, default: 0] += 1
            }
            if let maxCount = phraseCounts.values.max(), maxCount > 3 { return true }
        }

        var wordCounts: [String: Int] = [:]
        for w in words { wordCounts[w.lowercased(), default: 0] += 1 }
        if let (_, count) = wordCounts.max(by: { $0.value < $1.value }) {
            if Double(count) / Double(words.count) > 0.5 && words.count > 4 { return true }
        }

        return false
    }

    private static func qualityFlags(_ decision: AudioTranscriptionDecision) -> String? {
        let flags = decision.qualityFlags
            + ["variant:\(decision.audioVariant.rawValue)", "language_hint:\(decision.languageHint.rawValue)", "attempts:\(decision.attempts)"]
        return flags.isEmpty ? nil : flags.joined(separator: ",")
    }
}
