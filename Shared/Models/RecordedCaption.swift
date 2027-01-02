import Foundation

/// Lossless comparison only. This value never supplies the new wording.
/// A promoted transcription must come from the original recording.
package enum RecordedCaption {

    package struct Speech {
        package let text: String
        let fullyWrapped: Bool
    }

    // Exact sound descriptions only. Labels such as “inaudible” or “silence”
    // can stand in for missed words and supply no basis for removing them.
    private static let soundLabels: Set<String> = [
        "alarm ringing", "applause", "background music", "beeping", "breathing", "chime", "clapping",
        "coughing", "door closes", "door opens", "door slams", "doorbell rings", "fire crackling",
        "footsteps", "keyboard typing", "knocking", "laughter", "music", "phone ringing", "sighs",
        "typing", "water running"
    ]
    private static let closingMarkers: [Character: Character] = ["(": ")", "[": "]", "*": "*"]
    private static let markers: Set<Character> = ["(", ")", "[", "]", "*"]
    private static let wordPattern = #"\A(?:[A-Za-z]+(?:['’][A-Za-z]+)*|[0-9]+(?:[.,][0-9]+)*|[A-Za-z]+[0-9]+)[,.!?]?\z"#

    // Called only after the existing caption detector identifies mixed speech.
    // Keep punctuation and words exactly as saved, joining across a known label.
    package static func savedSpeech(_ saved: String) -> Speech? {
        guard saved.utf8.count <= 2048,
              saved.split(whereSeparator: \.isWhitespace).count <= 96 else { return nil }
        let whitespace = CharacterSet.whitespacesAndNewlines
        let trimmed = saved.trimmingCharacters(in: whitespace)
        var remaining = trimmed[...]
        var outside: [String] = []
        var labels = 0
        while let marker = remaining.firstIndex(where: markers.contains) {
            let prefix = remaining[..<marker]
            guard let closing = closingMarkers[remaining[marker]], labels < 4,
                  prefix.last?.isWhitespace != false else { return nil }
            let body = remaining[remaining.index(after: marker)...]
            guard let close = body.firstIndex(where: markers.contains), body[close] == closing else { return nil }
            let contents = body[..<close].trimmingCharacters(in: whitespace)
            remaining = body[body.index(after: close)...]
            guard remaining.first?.isWhitespace != false else { return nil }
            if labels == 0, prefix.isEmpty, remaining.isEmpty {
                // The detector only admits an entirely wrapped caption when
                // its contents have the form of directly spoken words.
                return hasSpeechFields(contents) ? Speech(text: contents, fullyWrapped: true) : nil
            }
            guard soundLabels.contains(contents.lowercased()) else { return nil }
            if !prefix.isEmpty { outside.append(prefix.trimmingCharacters(in: whitespace)) }
            labels += 1
        }
        if !remaining.isEmpty { outside.append(remaining.trimmingCharacters(in: whitespace)) }
        let speech = outside.filter { !$0.isEmpty }.joined(separator: " ")
        guard labels > 0, hasSpeechFields(speech) else { return nil }
        return Speech(text: speech, fullyWrapped: false)
    }

    private static func hasSpeechFields(_ text: String) -> Bool {
        !text.isEmpty && text.split(whereSeparator: \.isWhitespace).allSatisfy {
            $0.range(of: wordPattern, options: .regularExpression) != nil
        }
    }

    package static func confirms(_ reading: DetailedTranscriptionResult, speech: Speech, duration: Double) -> Bool {
        let candidate = reading.text
        guard duration.isFinite, duration > 0, duration <= 16, reading.duration == duration,
              reading.whisperArchitecture == .largeV3Turbo, reading.language == "en",
              reading.wordTimingCoverage == .complete, candidate.utf8.count <= 2048,
              matches(candidate, speech: speech) else { return false }
        let fields = candidate.split(whereSeparator: \.isWhitespace)
        let words = reading.words
        guard !words.isEmpty, words.count <= 96, fields.count == words.count else { return false }
        // Timestamps equal to the first or last sample boundary are valid.
        // Each and every spoken word still needs its own supporting interval.
        var end = 0.0
        for (field, word) in zip(fields, words) {
            guard word.word.utf8.count <= 256, word.start >= end, word.end > word.start, word.end <= duration,
                  field.utf8.elementsEqual(word.word.trimmingCharacters(in: .whitespaces).utf8),
                  let confidence = word.confidence, (0.90...1).contains(confidence) else { return false }
            end = word.end
        }
        return true
    }

    private static func matches(_ candidate: String, speech: Speech) -> Bool {
        if candidate.utf8.elementsEqual(speech.text.utf8) { return true }
        // Removing a full wrapper can expose a bare sentence ending. A
        // terminal period from the new reading is the only tolerated change.
        return speech.fullyWrapped && speech.text.last?.isLetter == true &&
            candidate.utf8.elementsEqual((speech.text + ".").utf8)
    }
}
