import Shared

enum OlderCaptionReview {
    /// The caller verifies the original media, its registration and the
    /// unprompted request. Accept only words the independent reading supplied.
    static func accepts(saved: String, candidate: String, decision: AudioTranscriptionDecision, duration: Double) -> Bool {
        let reading = decision.transcription
        guard decision.status == .transcribed, decision.qualityFlags.isEmpty, decision.audioVariant == .raw,
              decision.languageHint == .auto, decision.attempts == 1,
              candidate.utf8.elementsEqual(reading.text.utf8),
              let speech = AudioTranscriptQualityPolicy.olderCaptionSpeech(saved) else { return false }
        return RecordedCaption.confirms(reading, speech: speech, duration: duration)
    }
}
