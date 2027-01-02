import CryptoKit
import Foundation

/// A local comparison between two immutable saved readings of intersecting
/// audio. Discovery alone gives the reader no authority to omit any words.
public struct ConversationOverlapCandidate: Equatable, Sendable {
    public let storeID: UUID
    public let source: AudioSource
    public let earlierRowID: Int64
    public let laterRowID: Int64
    public let earlierFile: LiveAudioSampleIdentity
    public let laterFile: LiveAudioSampleIdentity
    public let earlierTextSHA256: String
    public let laterTextSHA256: String
    public let samples: Range<Int64>
    /// For mixed readings, the part of the five seconds both readers actually heard.
    /// A full-overlap certificate alone cannot identify a shorter phrase.
    public let verificationWindow: Range<Int64>?
    public let words: [String]
    /// Set only for a long verbatim prefix with a known regional spelling at its end.
    /// The two saved strings, their hashes and their exact word ranges stay distinct.
    public let laterFinalSpelling: String?
    /// All of a short follow-on reading, in its own word coordinates.
    /// This may differ in length from the other file's terminal phrase.
    package let shortReading: [String]?
    private var endingGrant: EndingGrant?
    private let earlierLiteral: String?
    private let laterLiteral: String?
    public let earlierWords: Range<Int>
    public let laterWords: Range<Int>

    public var earlierExclusive: Range<Int64> { earlierFile.startSample..<(verificationWindow ?? samples).lowerBound }
    public var laterExclusive: Range<Int64> { (verificationWindow ?? samples).upperBound..<(laterFile.startSample + laterFile.sampleCount) }

    private struct EndingGrant: Equatable, Sendable {
        let grant: ConversationExcerptGrant

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.grant == rhs.grant && lhs.grant.savedComparison === rhs.grant.savedComparison
        }
    }

    /// Only the reader binds its acoustic request to the current saved grant.
    /// An older verdict cannot apply to an otherwise identical replacement.
    package func bindingEndingGrant(_ grant: ConversationExcerptGrant) -> Self {
        var bound = self
        bound.endingGrant = EndingGrant(grant: grant)
        return bound
    }

    package var allowsCurrentComparison: Bool {
        shortReading == nil || endingGrant?.grant.allowsEndingCheck == true
    }

    package func sharesEndingGrant(with previous: Self) -> Bool { endingGrant == previous.endingGrant }

    /// The fast page receipt checks its own process-local authority separately.
    package func matchesPageEnding(_ checked: Self) -> Bool {
        var unbound = self
        unbound.endingGrant = nil
        return checked.endingGrant == nil ? checked == unbound : checked == self
    }

    public init?(storeID: UUID, source: AudioSource, earlierRowID: Int64, laterRowID: Int64,
                 earlierFile: LiveAudioSampleIdentity, laterFile: LiveAudioSampleIdentity,
                 earlierTextSHA256: String, laterTextSHA256: String, samples: Range<Int64>,
                 words: [String], earlierWords: Range<Int>, laterWords: Range<Int>,
                 laterFinalSpelling: String? = nil, verificationWindow: Range<Int64>? = nil,
                 shortSuffix: (earlier: [Substring], later: [Substring])? = nil) {
        guard source.isNativeCaptureTrack, earlierFile.isValid, laterFile.isValid,
              earlierFile.recordingGeneration == laterFile.recordingGeneration,
              earlierFile.continuityID == laterFile.continuityID, earlierFile.sampleRate == laterFile.sampleRate,
              earlierFile.startSample < laterFile.startSample,
              earlierFile.approximateOrigin == laterFile.approximateOrigin ||
                earlierFile.approximateOrigin.timeIntervalSince1970 == laterFile.approximateOrigin.timeIntervalSince1970,
              samples.lowerBound == laterFile.startSample,
              samples.upperBound == earlierFile.startSample + earlierFile.sampleCount,
              samples.upperBound < laterFile.startSample + laterFile.sampleCount,
              samples.count == 5 * earlierFile.sampleRate,
              earlierRowID > 0, laterRowID > 0, earlierRowID != laterRowID,
              Self.isDigest(earlierTextSHA256), Self.isDigest(laterTextSHA256),
              (2...24).contains(words.count),
              words.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 && Self.normalisedWord($0[...]) == $0 }),
              earlierWords.lowerBound >= 0, earlierWords.upperBound <= 96, earlierWords.count == words.count,
              laterWords.lowerBound == 0 else { return nil }
        if let shortSuffix {
            guard earlierFile.sampleRate == 16_000,
                  (224_000...256_000).contains(earlierFile.sampleCount),
                  (80_001..<224_000).contains(laterFile.sampleCount),
                  verificationWindow == samples, laterFinalSpelling == nil,
                  shortSuffix.earlier.count == words.count, shortSuffix.later.count == laterWords.count,
                  (4...24).contains(words.count), (4...24).contains(laterWords.count),
                  Self.sameTerminalPhrase(shortSuffix.earlier, shortSuffix.later),
                  shortSuffix.earlier.map(Self.normalisedWord) == words,
                  Set(words).count > 1 else { return nil }
            shortReading = shortSuffix.later.map(Self.normalisedWord)
            earlierLiteral = shortSuffix.earlier.joined(separator: " ").lowercased()
            laterLiteral = shortSuffix.later.joined(separator: " ").lowercased()
        } else {
            guard laterWords.count == words.count else { return nil }
            shortReading = nil
            earlierLiteral = nil
            laterLiteral = nil
        }
        if let alternate = laterFinalSpelling {
            guard words.count >= 11, let end = words.last, Self.regionalSpellings(end, alternate) else { return nil }
        }
        if let verificationWindow {
            guard laterFinalSpelling == nil, verificationWindow.lowerBound >= samples.lowerBound,
                  verificationWindow.upperBound <= samples.upperBound,
                  verificationWindow.count >= earlierFile.sampleRate / 2 else { return nil }
        }
        self.verificationWindow = verificationWindow
        self.laterFinalSpelling = laterFinalSpelling
        self.storeID = storeID
        self.source = source
        self.earlierRowID = earlierRowID
        self.laterRowID = laterRowID
        self.earlierFile = earlierFile
        self.laterFile = laterFile
        self.earlierTextSHA256 = earlierTextSHA256
        self.laterTextSHA256 = laterTextSHA256
        self.samples = samples
        self.words = words
        self.earlierWords = earlierWords
        self.laterWords = laterWords
    }

    /// Recheck the supplied fields against the actual saved suffix. Search
    /// normalisation can discard a minus sign, even as a separate token.
    package func matchesShortReading(_ text: String, earlier: Bool) -> Bool {
        guard let literal = earlier ? earlierLiteral : laterLiteral else { return false }
        let start = earlier ? earlierWords.lowerBound : laterWords.lowerBound
        let fields = text.split(whereSeparator: \.isWhitespace)
        var skipped = 0
        var index = fields.startIndex
        while skipped < start && index < fields.endIndex {
            if !Self.normalisedWord(fields[index]).isEmpty { skipped += 1 }
            index += 1
        }
        return skipped == start && fields[index...].joined(separator: " ").lowercased() == literal
    }

    /// Compare literal fields before punctuation normalisation. A decimal
    /// half can expand at a sentence start. Never strip a sign, unit or
    /// differing word to make the readings agree.
    package static func sameTerminalPhrase(_ a: [Substring], _ b: [Substring]) -> Bool {
        guard (a + b).allSatisfy({ $0.utf8.count <= 128 && $0.utf8.allSatisfy { $0 < 128 } }),
              b.allSatisfy({ field in
                  let label = field.last == "." || field.last == "," ? field.dropLast() : field
                  return !label.isEmpty && label.allSatisfy(\.isLetter)
              }) else { return false }
        let original = a.map { $0.lowercased() }
        let later = b.map { $0.lowercased() }
        if original == later { return true }
        guard later.count == original.count + 3,
              let i = original.firstIndex(where: { $0.contains(".5") }),
              (1...5).contains(i), i + 3 < original.count, original[i - 1].hasSuffix("."),
              let digit = (1...9).first(where: { original[i] == "\($0).5" }) else { return false }
        let numbers = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        var expanded = original
        expanded.replaceSubrange(i...i, with: [numbers[digit - 1], "and", "a", "half"])
        return later == expanded
    }

    // Use a closed vocabulary. Arbitrary suffix changes can alter a name, a unit
    // or a number. This comparison must never change short phrases or saved text.
    public static func regionalSpellings(_ a: String, _ b: String) -> Bool {
        regionalPairs[a] == b || regionalPairs[b] == a
    }

    private static let regionalPairs = [
        "colour": "color", "colours": "colors", "coloured": "colored", "colouring": "coloring",
        "favour": "favor", "favours": "favors", "favourite": "favorite", "favourites": "favorites",
        "flavour": "flavor", "flavours": "flavors", "behaviour": "behavior", "behaviours": "behaviors",
        "neighbour": "neighbor", "neighbours": "neighbors", "neighbourhood": "neighborhood",
        "organisation": "organization", "organisations": "organizations", "organise": "organize",
        "organised": "organized", "organising": "organizing", "recognise": "recognize", "recognised": "recognized"
    ]

    public static func textSHA256(_ text: String) -> String {
        var result = [UInt8]()
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(text.utf8)) {
            result.append(hexadecimal[Int(byte >> 4)])
            result.append(hexadecimal[Int(byte & 0x0f)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    public static func normalisedWord(_ token: Substring) -> String {
        let punctuation = CharacterSet.punctuationCharacters
        let hasEdgePunctuation = token.unicodeScalars.first.map(punctuation.contains) == true ||
            token.unicodeScalars.last.map(punctuation.contains) == true
        let word = hasEdgePunctuation ? token.trimmingCharacters(in: punctuation).lowercased() : token.lowercased()
        guard let first = word.utf8.first, (48...57).contains(first) else { return word }
        return digitOrdinals[word] ?? word
    }

    public static func normalisedWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(normalisedWord).filter { !$0.isEmpty }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static let hexadecimal = Array("0123456789abcdef".utf8)

    // A shared spelling is meaningful for an ordinal only when the number is
    // the same. Other numbers, negations and approximate word matches stay exact.
    private static let digitOrdinals = [
        "1st": "first", "2nd": "second", "3rd": "third", "4th": "fourth", "5th": "fifth",
        "6th": "sixth", "7th": "seventh", "8th": "eighth", "9th": "ninth", "10th": "tenth",
        "11th": "eleventh", "12th": "twelfth", "13th": "thirteenth", "14th": "fourteenth",
        "15th": "fifteenth", "16th": "sixteenth", "17th": "seventeenth", "18th": "eighteenth",
        "19th": "nineteenth", "20th": "twentieth"
    ]
}

/// The verifier located the candidate's exact words in the shared audio and
/// checked both exclusive ranges for a separate occurrence. This remains
/// in memory and applies only to the validated saved rows and sample clock.
public struct ConversationOverlapProof: Equatable, Sendable {
    public let candidate: ConversationOverlapCandidate
    public let recognisedSamples: Range<Int64>
    public let checkedEarlierExclusive: Range<Int64>
    public let checkedLaterExclusive: Range<Int64>

    public init?(candidate: ConversationOverlapCandidate, recognisedSamples: Range<Int64>,
                 checkedEarlierExclusive: Range<Int64>, checkedLaterExclusive: Range<Int64>) {
        guard !recognisedSamples.isEmpty, candidate.samples.lowerBound <= recognisedSamples.lowerBound,
              recognisedSamples.upperBound <= candidate.samples.upperBound,
              candidate.verificationWindow.map({ $0 == recognisedSamples }) ?? true,
              checkedEarlierExclusive == candidate.earlierExclusive,
              checkedLaterExclusive == candidate.laterExclusive else { return nil }
        self.candidate = candidate
        self.recognisedSamples = recognisedSamples
        self.checkedEarlierExclusive = checkedEarlierExclusive
        self.checkedLaterExclusive = checkedLaterExclusive
    }
}
