import CryptoKit
import Foundation
import Shared

enum CompanionWire {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(value)
    }
    static func decode<T: Decodable>(_ type: T.Type, data: Data, limit: Int) throws -> T {
        guard data.count <= limit else { throw CompanionError.invalidPayload }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }
    /// Compare exact canonical wire dates, never a tolerance around unrelated evidence.
    /// Foundation's reference-epoch conversion can move a raw Date by one ULP on decoding.
    static func sameWireDate(_ lhs: Date, _ rhs: Date) -> Bool {
        guard lhs.timeIntervalSince1970.isFinite, rhs.timeIntervalSince1970.isFinite,
              let a = try? decode(Date.self, data: encode(lhs), limit: 128),
              let b = try? decode(Date.self, data: encode(rhs), limit: 128) else { return false }
        return a == b
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // These crop checks match restore_tail in scripts/retrace_companion/repair.py.
    // Agreement on overlapping crops does not establish independent recognition.
    private static let tailWordPattern = try? NSRegularExpression(pattern: #"[\p{L}\p{N}_]+(?:'[\p{L}\p{N}_]+)*"#)
    private static let tailCriticalPattern = try? NSRegularExpression(pattern: #"""
        [$£€¥%]|\d+(?:[.,]\d+)*|\b(?:no|not|never|neither|nor|without|cannot|\w+n't|
        (?:dis)?approv(?:e[ds]?|ing|al)|zero|oh|nought|one|two|three|four|five|six|seven|eight|nine|ten|
        eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|
        forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion|trillion|
        half|quarter|minus|plus|point|per\s+cent|percent|dollars?|cents?|pounds?|euros?|AUD|USD|GBP|EUR)\b
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    /// Check the bounded proof at import and when considering automatic use.
    /// The recorder's saved wording is checked only when selecting a reading.
    static func tailRecoveryWords(_ proof: CompanionTailRecovery,
                                  in enrichment: CompanionSpeakerEnrichment) throws -> [CompanionTimedWord] {
        let duration = Double(enrichment.sourceIdentity.sampleCount) / 16_000
        guard proof.version == 1, (4...32).contains(proof.prefixWordCount),
              (3...32).contains(proof.alternate.count), enrichment.sourceIdentity.isValid,
              enrichment.enhancedText.utf8.count <= 128 * 1024,
              let tailWordPattern, let tailCriticalPattern,
              proof.start.isFinite, proof.end.isFinite, proof.start >= 0, proof.end <= duration,
              (1.25...8).contains(proof.end - proof.start) else { throw CompanionError.invalidPayload }
        let count = proof.prefixWordCount + proof.alternate.count
        guard !enrichment.turns.isEmpty, enrichment.turns.count <= count else { throw CompanionError.invalidPayload }
        var words: [CompanionTimedWord] = []
        var previous = 0.0
        for turn in enrichment.turns {
            guard let timed = turn.words, !timed.isEmpty, timed.count <= count - words.count,
                  previous <= turn.start, turn.end <= duration else { throw CompanionError.invalidPayload }
            try turn.validateWords()
            guard timed.allSatisfy({ word in
                word.asrProbability.map { (0...1).contains($0) } == true
            }) else { throw CompanionError.invalidPayload }
            words.append(contentsOf: timed)
            previous = turn.end
        }
        guard words.count == count, words[proof.prefixWordCount - 1].end <= proof.start - 0.25 else {
            throw CompanionError.invalidPayload
        }

        func lexicalTokens(_ text: String) -> [String] {
            let normal = text.precomposedStringWithCompatibilityMapping
                .replacingOccurrences(of: "’", with: "'")
            let characters = normal as NSString
            return tailWordPattern.matches(in: normal, range: NSRange(location: 0, length: characters.length))
                .map { characters.substring(with: $0.range) }
        }
        func caseFold(_ text: String) -> String {
            text.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        func reading(_ words: [CompanionTimedWord]) throws -> [(token: String, probability: Double)] {
            let text = words.map(\.text).joined(separator: " ")
            guard text.utf8.count <= 512 else { throw CompanionError.invalidPayload }
            let canonical = caseFold(text.precomposedStringWithCompatibilityMapping)
                .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "ʼ", with: "'")
            guard !text.unicodeScalars.contains(where: { $0.value < 32 || "[](){}*<>".unicodeScalars.contains($0) }),
                  tailCriticalPattern.firstMatch(in: canonical, range: NSRange(canonical.startIndex..., in: canonical)) == nil else {
                throw CompanionError.invalidPayload
            }
            var end = max(0, proof.start - 0.251)
            var total = 0.0
            let tokens = try words.map { word -> (String, Double) in
                guard word.text == word.text.trimmingCharacters(in: .whitespacesAndNewlines),
                      let score = word.asrProbability, (0.55...1).contains(score),
                      end <= word.start, word.start < word.end, word.end <= min(duration, proof.end + 0.251),
                      word.end > proof.start, word.start < proof.end else { throw CompanionError.invalidPayload }
                // A recognizer word can carry adjacent punctuation. It still
                // has to describe exactly one lexical word in either crop.
                let recognised = lexicalTokens(word.text)
                guard recognised.count == 1 else { throw CompanionError.invalidPayload }
                end = word.end
                total += score
                return (recognised[0], score)
            }
            guard total >= 0.75 * Double(words.count), Set(tokens.map { caseFold($0.0) }).count >= 3 else {
                throw CompanionError.invalidPayload
            }
            return tokens
        }

        let near = Array(words.dropFirst(proof.prefixWordCount))
        let nearReading = try reading(near), wideReading = try reading(proof.alternate)
        let prefix = lexicalTokens(caseFold(words.prefix(proof.prefixWordCount).map(\.text).joined(separator: " ")))
        let suffix = nearReading.map(\.token)
        let combined = lexicalTokens(enrichment.enhancedText)
        // Re-tokenise after folding, just as the worker does. A single
        // letter can expand into multiple scalars and change a boundary.
        let combinedPrefix = lexicalTokens(caseFold(combined.dropLast(suffix.count).joined(separator: " ")))
        guard !prefix.isEmpty, combined.suffix(suffix.count).elementsEqual(suffix),
              combinedPrefix == prefix else {
            throw CompanionError.invalidPayload
        }
        let foldedSuffix = lexicalTokens(caseFold(suffix.joined(separator: " ")))
        let sharedLength = min(prefix.count, foldedSuffix.count)
        if sharedLength >= 2 {
            guard !(2...sharedLength).contains(where: {
                prefix.suffix($0).elementsEqual(foldedSuffix.prefix($0))
            }) else { throw CompanionError.invalidPayload }
        }
        for i in near.indices {
            let a = near[i], b = proof.alternate[i]
            guard nearReading[i].token == wideReading[i].token,
                  max(nearReading[i].probability, wideReading[i].probability) >= 0.65,
                  abs(a.start - b.start) <= 0.25, abs(a.end - b.end) <= 0.25,
                  max(a.start, b.start) < min(a.end, b.end) else { throw CompanionError.invalidPayload }
        }
        return words
    }

    static func validate(_ result: CompanionResult, request: CompanionJobRequest, id: String) throws {
        guard result.version == 1, result.jobID == id, result.sourceStoreID == request.sourceStoreID,
              result.kind == request.kind else { throw CompanionError.invalidPayload }
        if let source = request.context {
            guard let proposal = result.contextProposal, result.speakerEnrichment == nil,
                  proposal.markerID == source.markerID, proposal.markerRevision == source.markerRevision,
                  proposal.snapshotID == source.snapshotID, proposal.verbatimExplanation == source.verbatimExplanation,
                  proposal.developing == source.developing, proposal.incomplete == source.incomplete,
                  proposal.ranges.count <= 16, Set(proposal.ranges.map(\.id)).count == proposal.ranges.count else { throw CompanionError.invalidPayload }
            try CompanionBounds.text(proposal.method, max: 256)
            let evidence = Dictionary(uniqueKeysWithValues: source.evidence.map { ($0.id, $0) })
            var used = Set<String>()
            for range in proposal.ranges {
                guard range.supportIDs.count == 1, let supportID = range.supportIDs.first,
                      let support = evidence[supportID], used.insert(supportID).inserted,
                      range.start == support.start, range.end == support.end,
                      range.explanation == CompanionProposedRange.supportedExplanation(support),
                      range.score.isFinite, (0...1).contains(range.score) else { throw CompanionError.invalidPayload }
                try CompanionBounds.text(range.explanation, max: 4096)
            }
        } else if let source = request.speaker {
            guard let enhanced = result.speakerEnrichment, result.contextProposal == nil,
                  enhanced.captureTrack == source.captureTrack, source.captureTrack.isNativeCaptureTrack,
                  enhanced.sourceIdentity == source.sourceIdentity,
                  enhanced.firstPassSHA256 == digest(Data(source.firstPassText.utf8)),
                  !enhanced.automaticNamesCalibrated, enhanced.turns.count <= 4096 else { throw CompanionError.invalidPayload }
            if let proof = enhanced.qualityEvidenceSHA256 { try CompanionBounds.digest(proof) }
            let reasons = enhanced.reviewReasons ?? []
            guard reasons.count <= CompanionReviewReason.allCases.count, Set(reasons).count == reasons.count,
                  enhanced.repairDisposition == nil || request.processingStage == .repair,
                  enhanced.repairDisposition != .accepted || enhanced.publishedStage(for: request) == .repair else { throw CompanionError.invalidPayload }
            if let recovery = enhanced.tailRecovery {
                guard request.processingStage != .repair, enhanced.qualityEvidenceSHA256 != nil else {
                    throw CompanionError.invalidPayload
                }
                _ = try tailRecoveryWords(recovery, in: enhanced)
            }
            try CompanionBounds.text(enhanced.enhancedText, max: 128 * 1024, empty: true)
            try CompanionBounds.digest(enhanced.modelFingerprint)
            var previous = -1.0, textBytes = 0
            var inferenceID: String?
            for turn in enhanced.turns {
                guard turn.start.isFinite, turn.end.isFinite, turn.start >= previous, turn.start >= 0,
                      turn.start < turn.end, turn.end <= Double(source.sourceIdentity.sampleCount) / 16_000 else { throw CompanionError.invalidPayload }
                previous = turn.start; textBytes += turn.text.utf8.count
                try CompanionBounds.text(turn.text, max: 128 * 1024)
                try turn.validateWords()
                guard textBytes <= 128 * 1024 else { throw CompanionError.invalidPayload }
                let components = turn.speakerID.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard components.count == 3 else { throw CompanionError.invalidPayload }
                try CompanionBounds.digest(components[0])
                if turn.continuitySpeakerID != nil || turn.continuitySpeakerLabel != nil {
                    guard components[1] == "cluster", let id = turn.continuitySpeakerID,
                          let label = turn.continuitySpeakerLabel, label.hasPrefix("Speaker ") else { throw CompanionError.invalidPayload }
                    try CompanionBounds.digest(id)
                    let letters = label.utf8.dropFirst("Speaker ".utf8.count)
                    guard (1...2).contains(letters.count), letters.allSatisfy({ (65...90).contains($0) }) else {
                        throw CompanionError.invalidPayload
                    }
                }
                if let inferenceID, inferenceID != components[0] { throw CompanionError.invalidPayload }
                inferenceID = components[0]
                if components[1] == "cluster" {
                    let cluster = components[2]
                    guard (1...64).contains(cluster.utf8.count), cluster.utf8.allSatisfy({
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
                    }), turn.speakerLabel == "Speaker " + cluster, turn.speakerStatus != .overlap else { throw CompanionError.invalidPayload }
                } else {
                    guard components[1] == "state", turn.similarity == nil,
                          (components[2] == "unknown" && turn.speakerLabel == "Unknown speaker" && turn.speakerStatus == .unknown) ||
                          (components[2] == "overlap" && turn.speakerLabel == "Overlapping voices" && turn.speakerStatus == .overlap) else { throw CompanionError.invalidPayload }
                }
                if let similarity = turn.similarity {
                    guard similarity.isFinite, (-1...1).contains(similarity) else { throw CompanionError.invalidPayload }
                }
                if turn.speakerStatus == .suggested {
                    guard components[1] == "cluster", turn.similarity != nil,
                          let name = turn.candidateName, let person = turn.personID else { throw CompanionError.invalidPayload }
                    try CompanionBounds.text(name, max: 256); try CompanionBounds.text(person, max: 128)
                } else if turn.candidateName != nil || turn.personID != nil { throw CompanionError.invalidPayload }
            }
        } else { throw CompanionError.invalidPayload }
    }
}
