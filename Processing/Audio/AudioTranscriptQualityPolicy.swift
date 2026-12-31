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
        if pattern == .junk {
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

        if pattern == .speechWithCaption {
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
        canReviewRetainedFlags(flags) && whisperPattern(words) != .junk && !isLikelyPhoneticVocalizationArtifact(words)
    }

    private enum WhisperPattern { case ordinary, speechWithCaption, junk }

    private static func whisperPattern(_ text: String) -> WhisperPattern {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
        let lower = trimmed.lowercased()

        let knownSubstrings = [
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
            "don't forget to subscribe",
            "leave a comment",
            "i'll see you in the next video",
            "so i'm going to go ahead and"
        ]
        if knownSubstrings.contains(where: { lower.contains($0) }) {
            return .junk
        }

        let mixed = containsSpeechBesideCaption(lower)
        if !mixed && isLikelyNonSpeechCaption(lower) {
            return .junk
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 4 else { return mixed ? .speechWithCaption : .ordinary }

        for phraseLength in 2...min(4, words.count / 2) {
            var phraseCounts: [String: Int] = [:]
            for index in 0...(words.count - phraseLength) {
                let phrase = words[index..<(index + phraseLength)].joined(separator: " ").lowercased()
                phraseCounts[phrase, default: 0] += 1
            }
            if let maxCount = phraseCounts.values.max(), maxCount > 3 {
                return .junk
            }
        }

        var wordCounts: [String: Int] = [:]
        for word in words {
            wordCounts[word.lowercased(), default: 0] += 1
        }
        if let maxCount = wordCounts.values.max(), Double(maxCount) / Double(words.count) > 0.5 {
            return .junk
        }

        return mixed ? .speechWithCaption : .ordinary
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
