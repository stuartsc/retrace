import Foundation
import Shared

public enum AudioTranscriptStatus: String, Sendable, Equatable {
    case pending
    case transcribed
    case probableSilence = "probable_silence"
    case probableJunk = "probable_junk"
    case needsReview = "needs_review"
    case languageUncertain = "language_uncertain"
    case decodeFailed = "decode_failed"
    case refinementFailed = "refinement_failed"
    case refinementSkipped = "refinement_skipped"
}

public enum AudioTranscriptionLanguageHint: String, Sendable, CaseIterable {
    case auto
    case english = "en"
    case japanese = "ja"
    case mongolian = "mn"

    public static let retryOrder: [AudioTranscriptionLanguageHint] = [
        .auto,
        .english,
        .japanese,
        .mongolian
    ]
}

public struct AudioTranscriptQualityAssessment: Sendable {
    public let status: AudioTranscriptStatus
    public let flags: [String]
    public let shouldStoreText: Bool
    public let shouldRetryWithEnhancement: Bool
}

public enum AudioTranscriptQualityPolicy {
    /// Final-state marker: a successful raw first pass returned no text on room-noise-level audio.
    public static let firstPassNoSpeechFlag = "first_pass_no_speech_v1"

    public static func assess(
        text: String,
        language: String?,
        activity: AudioSpeechActivityPolicy.Evaluation
    ) -> AudioTranscriptQualityAssessment {
        let normalizedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var flags: [String] = []

        if normalizedText.isEmpty {
            if activity.isProbablySilence {
                return AudioTranscriptQualityAssessment(
                    status: .probableSilence,
                    flags: ["empty_text", "low_energy"],
                    shouldStoreText: false,
                    shouldRetryWithEnhancement: true
                )
            }
            return AudioTranscriptQualityAssessment(
                status: .needsReview,
                flags: ["empty_text", "speech_energy"],
                shouldStoreText: false,
                shouldRetryWithEnhancement: true
            )
        }

        if isPunctuationOnlyArtifact(normalizedText) {
            flags.append("punctuation_artifact")
            return AudioTranscriptQualityAssessment(
                status: .probableJunk,
                flags: flags,
                shouldStoreText: true,
                shouldRetryWithEnhancement: true
            )
        }

        if isLikelyPhoneticVocalizationArtifact(normalizedText) {
            flags.append("vocalization_artifact")
            return AudioTranscriptQualityAssessment(
                status: .probableJunk,
                flags: flags,
                shouldStoreText: true,
                shouldRetryWithEnhancement: true
            )
        }

        let pattern = whisperPattern(normalizedText)
        if pattern == .junk || (pattern == .mixedStockSpeech &&
            (language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "en" ||
             !activity.shouldTranscribe || activity.isProbablySilence || activity.isBackgroundNoiseLevel)) {
            flags.append("junk_pattern")
            return AudioTranscriptQualityAssessment(
                status: .probableJunk,
                flags: flags,
                shouldStoreText: true,
                shouldRetryWithEnhancement: true
            )
        }

        if isLikelyUnsupportedScriptArtifact(normalizedText, language: language) {
            flags.append("unsupported_script_artifact")
            return AudioTranscriptQualityAssessment(
                status: .probableJunk,
                flags: flags,
                shouldStoreText: true,
                shouldRetryWithEnhancement: true
            )
        }

        if pattern == .speechWithCaption || pattern == .mixedStockSpeech {
            // Treat a suspected inserted stock phrase like an uncertain caption. The
            // existing marker allows a local check and keeps it out of clean Live,
            // prompt and companion inputs.
            return AudioTranscriptQualityAssessment(
                status: .needsReview, flags: [AudioPreparationMetadata.speechWithCaption],
                shouldStoreText: true, shouldRetryWithEnhancement: true
            )
        }

        let words = normalizedText.split(whereSeparator: \.isWhitespace)
        if words.count <= 2 {
            flags.append("short_text")
            return AudioTranscriptQualityAssessment(
                status: .needsReview,
                flags: flags,
                shouldStoreText: true,
                shouldRetryWithEnhancement: true
            )
        }

        if let language, shouldTreatLanguageAsUncertain(language) {
            flags.append("language_uncertain")
            return AudioTranscriptQualityAssessment(
                status: .languageUncertain,
                flags: flags,
                shouldStoreText: true,
                shouldRetryWithEnhancement: true
            )
        }

        return AudioTranscriptQualityAssessment(
            status: .transcribed,
            flags: flags,
            shouldStoreText: true,
            shouldRetryWithEnhancement: false
        )
    }

    private static func shouldTreatLanguageAsUncertain(_ language: String) -> Bool {
        let normalized = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return true }

        let primaryLanguages: Set<String> = ["en", "ja", "mn"]
        if primaryLanguages.contains(normalized) {
            return false
        }

        return normalized == "auto" ||
            normalized == "unknown" ||
            normalized == "und" ||
            normalized == "nn"
    }

    private static func isPunctuationOnlyArtifact(_ text: String) -> Bool {
        let ignoredScalars = CharacterSet.whitespacesAndNewlines
        let punctuationScalars = CharacterSet.punctuationCharacters
            .union(.symbols)
        let signalScalars = text.unicodeScalars.filter { !ignoredScalars.contains($0) }
        guard !signalScalars.isEmpty else { return false }
        return signalScalars.allSatisfy { punctuationScalars.contains($0) }
    }

    /// A kept draft is still readable even when it is a caption. Only
    /// spend a spoken-word review on candidates that passed the decoder's
    /// artifact checks. Older repair records can lack individual flags.
    static func canReviewRetainedFlags(_ flags: [String]) -> Bool {
        !flags.contains {
            ["junk_pattern", "empty_text", "punctuation_artifact", "vocalization_artifact",
             "unsupported_script_artifact"].contains($0)
        }
    }

    static func canReviewRetainedWords(_ words: String, flags: [String]) -> Bool {
        guard canReviewRetainedFlags(flags), !isLikelyPhoneticVocalizationArtifact(words) else { return false }
        switch whisperPattern(words) {
        case .mixedStockSpeech: return flags.contains(AudioPreparationMetadata.speechWithCaption)
        case .junk: return false
        case .ordinary, .speechWithCaption: return true
        }
    }

    /// Lexical check for a bounded earlier reading. The caller still has to
    /// establish the detected language, original recording and local authority.
    package static func isMixedStockSpeech(_ text: String) -> Bool {
        guard text.utf8.count <= mixedStockByteLimit else { return false }
        return whisperPattern(text) == .mixedStockSpeech
    }

    /// Identify older readings that warrant a second listen to the original recording.
    package static func canRecheckOlderCaption(_ text: String) -> Bool {
        olderCaptionSpeech(text) != nil
    }

    static func olderCaptionSpeech(_ text: String) -> RecordedCaption.Speech? {
        guard let speech = RecordedCaption.savedSpeech(text),
              whisperPattern(text) == .speechWithCaption,
              whisperPattern(speech.text) == .ordinary else { return nil }
        let words = speech.text.lowercased().split(whereSeparator: \.isWhitespace).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
        }
        guard words.count >= 3, words.contains(where: isIndependentStockWord),
              !hasRepetition(words, rejectAdjacentLoops: true) else { return nil }
        return speech
    }

    private enum WhisperPattern { case ordinary, speechWithCaption, mixedStockSpeech, junk }

    private static let mixedStockByteLimit = 2048

    // Prefer the longest match at a position and advance over it. In
    // particular, "I'll see you in the next video" contains the short
    // "see you in the next" template and represents only one occurrence.
    private static let stockPhrases: [String: [[String]]] = Dictionary(grouping: [
        "thanks for watching",
        "thank you for watching",
        "please subscribe",
        "like and subscribe",
        "hit the like",
        "hit the bell",
        "subtitles by",
        "translated by",
        "i hope you enjoyed",
        "see you in the next",
        "dont forget to subscribe",
        "leave a comment",
        "ill see you in the next video",
        "so im going to go ahead and"
    ].map { $0.split(separator: " ").map(String.init) }.sorted { $0.count > $1.count }, by: { $0[0] })

    private static let lowInformationWords: Set<String> = [
        "about", "actually", "after", "again", "also", "and", "are", "been", "before", "because", "blah", "but", "can",
        "comment", "could", "did", "does", "dont", "for", "from", "gonna", "good", "got", "had", "has", "have",
        "erm", "haha", "hahaha", "here", "hmm", "how", "huh", "ill", "its", "just", "kinda", "like", "more", "much",
        "next", "nice", "not", "now",
        "okay", "only", "other", "our", "out", "please", "really", "right", "said", "same", "say", "see", "she",
        "should", "some", "something", "sort", "still", "than", "thank", "thanks", "that", "the", "their", "them",
        "then", "there", "these", "they", "thing", "things", "this", "those", "today", "too", "very", "video",
        "want", "was", "watch", "watching", "way", "well", "were", "what", "when", "where", "which", "who", "why",
        "uhh", "umm", "will", "with", "wont", "would", "yeah", "yes", "you", "your", "yours"
    ]

    private static let cueVariants: Set<String> = [
        "beeps", "buzzing", "clicks", "coughs", "humming", "knocking", "laughing", "rustling", "rings", "tapping"
    ]

    private static let speechSubjects: Set<String> = ["i", "we", "you", "he", "she", "they", "it"]
    private static let speechPossessives: Set<String> = ["my", "our", "your", "his", "her", "their"]
    private static let speechVerbs: Set<String> = [
        "am", "are", "brought", "can", "came", "could", "did", "do", "does", "gave", "had", "has", "have",
        "heard", "is", "kept", "made", "met", "might", "must", "said", "saw", "sent", "shall", "should",
        "told", "took", "was", "went", "were", "will", "would", "wrote"
    ]

    private static func whisperPattern(_ text: String) -> WhisperPattern {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
        let lower = trimmed.lowercased()

        if let stock = stockPattern(lower) { return stock }

        let mixed = containsSpeechBesideCaption(lower)
        if !mixed && isLikelyNonSpeechCaption(lower) { return .junk }

        if hasRepetition(lower.split(whereSeparator: \.isWhitespace).map(String.init)) { return .junk }
        return mixed ? .speechWithCaption : .ordinary
    }

    private static func stockPattern(_ lower: String) -> WhisperPattern? {
        // Match complete words within a sentence, including contractions and
        // soft punctuation. Classification never changes the saved reading.
        let apostrophes: Set<Character> = ["'", "’", "‘", "ʼ"]
        let sentences = lower.split { ".!?…。！？\u{2029}".contains($0) }.map { sentence in
            sentence.split { !$0.isLetter && !$0.isNumber && !apostrophes.contains($0) }
                .map { String($0.filter { !apostrophes.contains($0) }) }
                .filter { !$0.isEmpty }
        }

        var match: (sentence: Int, words: Range<Int>)?
        for (sentence, words) in sentences.enumerated() {
            var index = words.startIndex
            while index < words.endIndex {
                let remaining = words[index...]
                if let phrase = stockPhrases[words[index]]?.first(where: { remaining.starts(with: $0) }) {
                    guard match == nil else { return .junk }
                    let end = index + phrase.count
                    match = (sentence, index..<end)
                    index = end
                } else {
                    index += 1
                }
            }
        }

        guard let match else { return nil }
        // Balanced, unmatched and stacked wrappers and decoder sentinels can
        // contribute apparent words. None can qualify through this exception.
        guard lower.utf8.count <= mixedStockByteLimit,
              lower.rangeOfCharacter(from: CharacterSet(charactersIn: "[]()*<>_|{}")) == nil,
              lower.unicodeScalars.allSatisfy(isStockSpeechScalar),
              !hasRepetition(sentences.flatMap { $0 }),
              !hasRepetition(lower.split(whereSeparator: \.isWhitespace).map(String.init)) else { return .junk }

        let prefix = sentences[match.sentence][..<match.words.lowerBound]
        let tail = sentences[match.sentence][match.words.upperBound...]
        var outsideClauses = sentences.map { $0[...] }
        // Removing a template may not manufacture a subject/verb pair from
        // words that were on opposite sides of it.
        outsideClauses[match.sentence] = prefix
        outsideClauses.insert(tail, at: match.sentence + 1)
        let outside = outsideClauses.flatMap { $0 }
        let independent = outside.filter(isIndependentStockWord)
        // A minority template needs substantial independent vocabulary and a
        // sign of a spoken clause. Lists of sound descriptions can contain
        // many distinct words without having either a subject or a predicate.
        guard outside.count > match.words.count, independent.count * 2 >= outside.count,
              Set(independent).count >= 5,
              Set(independent.filter { !$0.hasSuffix("ing") }).count >= 3 else { return .junk }

        if outsideClauses.contains(where: hasIndependentSpeechClause) { return .mixedStockSpeech }

        // A stock template can contain the subject and action of a real
        // sentence. Require a specific possessed topic within that sentence
        // before treating a continuation after "video" as independent speech.
        let templateEndsWithVideo = sentences[match.sentence][match.words.upperBound - 1] == "video"
        if templateEndsWithVideo, let first = tail.first, first == "about" || first == "regarding",
           let possessive = tail.dropFirst().first, speechPossessives.contains(possessive),
           Set(tail.filter(isIndependentStockWord)).count >= 5 { return .mixedStockSpeech }
        return .junk
    }

    private static func isIndependentStockWord(_ word: String) -> Bool {
        word.utf8.count >= 3 && word.utf8.allSatisfy { (97...122).contains($0) } &&
            Set(word).count > 1 && word.contains(where: { "aeiouy".contains($0) }) &&
            !lowInformationWords.contains(word) && !cueVariants.contains(word) &&
            !TranscriptDisplayText.standaloneSoundCues.contains(word)
    }

    private static func hasIndependentSpeechClause(_ words: ArraySlice<String>) -> Bool {
        zip(words, words.dropFirst()).contains { subject, verb in
            (speechSubjects.contains(subject) && isIndependentStockWord(verb) &&
                !verb.hasSuffix("ing") && !verb.hasSuffix("ly")) ||
                ((speechSubjects.contains(subject) || isIndependentStockWord(subject)) && speechVerbs.contains(verb))
        }
    }

    private static func isStockSpeechScalar(_ scalar: Unicode.Scalar) -> Bool {
        (97...122).contains(scalar.value) || (48...57).contains(scalar.value) ||
            CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.punctuationCharacters.contains(scalar) ||
            scalar.value == 0x02BC
    }

    private static func hasRepetition(_ words: [String], rejectAdjacentLoops: Bool = false) -> Bool {
        if rejectAdjacentLoops, words.count >= 3 {
            // Check all adjacent phrase lengths within the older-caption byte limit.
            // The ordinary quality check preserves intentional repetitions.
            for size in 1...words.count / 2 {
                var matchingWords = 0
                for index in 0..<(words.count - size) {
                    matchingWords = words[index] == words[index + size] ? matchingWords + 1 : 0
                    if matchingWords >= max(2, size) { return true }
                }
            }
        }
        guard words.count >= 4 else { return false }

        for phraseLength in 2...min(4, words.count / 2) {
            var phraseCounts: [String: Int] = [:]
            for index in 0...(words.count - phraseLength) {
                let phrase = words[index..<(index + phraseLength)].joined(separator: " ")
                phraseCounts[phrase, default: 0] += 1
            }
            if let maxCount = phraseCounts.values.max(), maxCount > 3 { return true }
        }

        var wordCounts: [String: Int] = [:]
        for word in words {
            wordCounts[word, default: 0] += 1
        }
        return wordCounts.values.contains { $0 > words.count / 2 }
    }

    /// Never strip material from a saved reading. An isolated sound may be
    /// junk, but an entire sentence beside it warrants another local listen.
    /// Misleading detector substrings (ring in bring, bell in Isabelle) can
    /// also occur inside a single quoted sentence.
    private static func containsSpeechBesideCaption(_ lower: String) -> Bool {
        guard lower.utf8.count <= 2048, lower.contains(where: { "([*".contains($0) }) else { return false }
        let pairs: [Character: Character] = ["(": ")", "[": "]", "*": "*"]
        var remaining = lower[...]
        var outside = ""
        var labels = 0
        while let marker = remaining.firstIndex(where: { "()[]*".contains($0) }) {
            guard let end = pairs[remaining[marker]], labels < 4 else { return false }
            outside += remaining[..<marker] + " "
            let body = remaining[remaining.index(after: marker)...]
            guard let close = body.firstIndex(where: { "()[]*".contains($0) }), body[close] == end else { return false }
            let label = body[..<close].trimmingCharacters(in: .whitespacesAndNewlines)
            remaining = body[body.index(after: close)...]
            if labels == 0 && marker == lower.startIndex && remaining.isEmpty {
                guard isLikelyNonSpeechCaption(lower) else { return false }
                return isDirectSpeech(label)
            }
            guard !label.isEmpty, label.utf8.count <= 80, !label.contains("_"),
                  !isDirectSpeech(label), isLikelyNonSpeechCaption("[" + label + "]") else { return false }
            labels += 1
        }
        outside += remaining
        // The speech is outside a balanced cue. A short reply or a string
        // without spaces (e.g. Japanese) can be the whole useful part.
        guard labels > 0, outside.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        if isDirectSpeech(outside) { return true }
        let words = outside.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return !words.contains { TranscriptDisplayText.standaloneSoundCues.contains(String($0)) }
    }

    /// Inside a wrapper, be much stricter. A description like "a firetruck
    /// in the distance" does not establish that anyone spoke.
    private static func isDirectSpeech(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let subjects: Set<Substring> = ["i", "we", "he", "she", "they", "you", "me", "our", "my", "please"]
        return words.count >= 3 && words.contains(where: subjects.contains)
    }

    private static func isLikelyPhoneticVocalizationArtifact(_ text: String) -> Bool {
        let ignoredScalars = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(CharacterSet(charactersIn: "\"'`"))
        let signalScalars = text.unicodeScalars.filter { !ignoredScalars.contains($0) }
        guard signalScalars.count >= 4 else { return false }
        guard !signalScalars.contains(where: isPrimarySpeechScriptScalar) else { return false }
        return signalScalars.allSatisfy(isPhoneticArtifactScalar)
    }

    private static func isLikelyUnsupportedScriptArtifact(_ text: String, language: String?) -> Bool {
        guard shouldTreatLanguageAsUncertain(language ?? "unknown") else { return false }
        if text.contains("\u{FFFD}") { return true }

        let ignoredScalars = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
            .union(CharacterSet(charactersIn: "\"'`"))
        let signalScalars = text.unicodeScalars.filter { !ignoredScalars.contains($0) }
        guard signalScalars.count >= 4 else { return false }

        return signalScalars.contains { !isPrimarySpeechScriptScalar($0) }
    }

    private static func isPrimarySpeechScriptScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0030...0x0039, // ASCII digits
             0x0041...0x005A, // Basic Latin uppercase
             0x0061...0x007A, // Basic Latin lowercase
             0x0400...0x04FF, // Cyrillic, used by modern Mongolian
             0x1800...0x18AF, // Traditional Mongolian
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x4E00...0x9FFF: // CJK unified ideographs
            return true
        default:
            return false
        }
    }

    private static func isPhoneticArtifactScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0250...0x02AF, // IPA Extensions
             0x02B0...0x02FF, // Spacing Modifier Letters
             0x0300...0x036F: // Combining Diacritical Marks
            return true
        default:
            return false
        }
    }

    private static func isLikelyNonSpeechCaption(_ lower: String) -> Bool {
        let captionMarkers = CharacterSet(charactersIn: "*[]()")
        let trimmed = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCaptionWrapper =
            (trimmed.hasPrefix("*") && trimmed.hasSuffix("*")) ||
            (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) ||
            (trimmed.hasPrefix("(") && trimmed.hasSuffix(")"))
        let hasTruncatedCaptionMarker =
            trimmed.hasPrefix("[") != trimmed.hasSuffix("]") ||
            trimmed.hasPrefix("*") != trimmed.hasSuffix("*")
        guard hasCaptionWrapper || hasTruncatedCaptionMarker else { return false }

        let inner = trimmed
            .trimmingCharacters(in: captionMarkers)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let nonSpeechTerms = [
            "applause",
            "alarm",
            "background",
            "beep",
            "bell",
            "breathing",
            "chime",
            "click",
            "clicking",
            "clapping",
            "cough",
            "crackle",
            "crackling",
            "door",
            "doorbell",
            "fire",
            "footstep",
            "footsteps",
            "inaudible",
            "keyboard",
            "knock",
            "laugh",
            "laughter",
            "mouse",
            "music",
            "no audio",
            "no sound",
            "noise",
            "notification",
            "ring",
            "ringing",
            "silence",
            "sigh",
            "sound",
            "sounds",
            "static",
            "typing",
            "waves",
            "wind",
            "笑",
            "笑い"
        ]
        if nonSpeechTerms.contains(where: { inner.contains($0) }) {
            return true
        }

        let words = inner
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { String($0) }
        if hasTruncatedCaptionMarker {
            return words.count <= 4
        }
        let speechPronouns: Set<String> = [
            "i",
            "im",
            "you",
            "we",
            "he",
            "she",
            "they"
        ]

        return words.count <= 4
            && !words.contains(where: speechPronouns.contains)
            && words.contains { $0.hasSuffix("ing") }
    }
}
