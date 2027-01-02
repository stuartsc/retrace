import Foundation

// Import AudioSource from TextRegion
// Note: AudioSource is defined in TextRegion.swift

// MARK: - Audio Models

/// Result of one explicit Timeline request. No case authorises media removal.
public enum SelectedTranscriptionResult: Sendable, Equatable {
    case saved, reviewQueued, noSpeechDetected, changed, verificationUnavailable, modelUnavailable, busy, failed, cancelled
}

/// Presentation rules only. These never classify audio or authorise removal.
public enum TranscriptDisplayText {
    /// Detailed history can show labelled sounds, but never decoder sentinels.
    public static func readableWords(_ text: String) -> String? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        guard words.first == "[", words.last == "]" else { return words }
        let token = words.lowercased()
        switch token {
        case "[silence]", "[hallucination]", "[decode_error]", "[blank_audio]", "[no audio]", "[_beg_]":
            return nil
        default:
            if token.hasPrefix("[_tt_"), token.count > 6, token.dropFirst(5).dropLast().allSatisfy(\.isNumber) {
                return nil
            }
            return words
        }
    }

    /// A wider preview can revise spoken words. A standalone sound label
    /// cannot replace them. Keep mixed speech and deliberate repetitions intact.
    public static func spokenWords(_ text: String) -> String? {
        guard let words = readableWords(text) else { return nil }
        guard (words.first == "(" && words.last == ")") ||
              (words.first == "[" && words.last == "]") ||
              (words.first == "*" && words.last == "*") else { return words }
        let cue = words.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return standaloneSoundCues.contains(cue) ? nil : words
    }

    // Also used by local review to avoid treating a caption as a short reply.
    package static let standaloneSoundCues: Set<String> = [
        "silence", "silent", "blank audio", "blank_audio", "no audio", "no sound", "no speech",
        "background noise", "fire crackling", "water running", "clicking", "door closes", "sighs", "music", "applause",
        "alarm", "background", "beep", "bell", "breathing", "chime", "click", "clapping", "cough", "coughing",
        "crackle", "crackling", "door", "doorbell", "fire", "footstep", "footsteps", "inaudible", "keyboard",
        "knock", "laugh", "laughter", "mouse", "noise", "notification", "ring", "ringing", "sigh", "sound",
        "sounds", "static", "typing", "waves", "wind", "笑", "笑い"
    ]
}

/// Versioned queue metadata in the existing audio quality_flags column. These
/// flags never authorize recording deletion or claim a successful transcript.
public enum AudioPreparationMetadata {
    /// Native first-pass text has not yet had its raw CPU comparison.
    public static let nativeFirstPassPending = "native_first_pass_pending_v1"
    /// A few local Whisper windows, with a complete raw pass still outstanding.
    public static let windowedExcerpt = "windowed_recording_excerpt_v1"
    /// A completed quality attempt found no readable replacement for the excerpt.
    public static let reviewedWindowedExcerpt = "windowed_excerpt_without_full_text_v1"
    /// A complete first reading replaced a live excerpt without supplying word
    /// positions. It opens the whole recording. This is not an incomplete draft.
    public static let untimedLiveOrigin = "untimed_live_origin_v1"
    public static func isReviewedWindowedExcerpt(_ flags: String?) -> Bool {
        // A completed recheck can append a review receipt. The retained
        // excerpt is still untimed and still needs verified whole-file playback.
        flags?.split(separator: ",").contains(Substring(reviewedWindowedExcerpt)) == true
    }
    public static func isWindowedExcerpt(_ flags: String?) -> Bool {
        flags == windowedExcerpt || isReviewedWindowedExcerpt(flags) ||
            flags?.split(separator: ",").contains(Substring(spellingRevisionToken)) == true
    }
    public static let verifiedBlank = "verified_original_blank_v1"
    public static let lowEnergyPending = "pending_low_energy_v1"
    public static let firstPassRepairPending = "first_pass_repair_pending_v1"
    /// Only this exact single-attempt receipt permits a late Live excerpt
    /// to replace empty text while leaving its separate repair queued.
    package static let faintVoiceFlag = "faint_voice"
    package static let faintBlankPending =
        "empty_text," + faintVoiceFlag + ",variant:raw,language_hint:en,attempts:1," + firstPassRepairPending
    /// Both the original and its gentle recheck were blank. This exact
    /// receipt still admits delayed Live words, without scheduling a replay.
    package static let faintBlankChecked = "empty_text,faint_voice,variant:raw,language_hint:en,attempts:1,faint_blank_checked_v1"
    /// The original contains a caption alongside possible speech. It can
    /// be rechecked locally but cannot authorise a name, prompt or command.
    package static let speechWithCaption = "speech_with_caption"
    package static func hasMixedCaption(_ flags: String?) -> Bool {
        flags?.split(separator: ",").contains(Substring(speechWithCaption)) == true
    }
    /// The decoder produced words and a completed repair kept that recording's
    /// original wording. This does not say a quality comparison has occurred.
    public static let retainedLocalDraft = "retained_local_draft_v1"
    public static let wordReview = "word_review_v2"
    public static let contextReview = "context_review_v1"
    /// One spelling changed after two unprompted readings and a contextual
    /// check. The saved conversation is still an incomplete, untimed preview.
    public static let spellingRevisionToken = "local_spelling_v1"
    public static let spellingRevision = reviewedWindowedExcerpt + "," + contextReview + "," + spellingRevisionToken
    /// A reader chose this exact local reading after comparing it with the saved draft.
    /// The edit applies to the entire recording. It has no inferred speaker or word positions.
    public static let localConfirmedWording = "local_confirmed_wording_v1"
    /// Shape only. The database must verify the original and receipt before it can be used.
    public static func isLocalConfirmedWording(_ flags: String?) -> Bool {
        localConfirmedWordingOriginalID(flags) != nil
    }

    package static func localConfirmedWordingOriginalID(_ flags: String?) -> Int64? {
        guard let flags, flags.utf8.count <= 128, flags.hasPrefix(localConfirmedWording + ",") else { return nil }
        let parts = flags.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, let id = Int64(parts[1]), id > 0, parts[1] == String(id),
              parts[2].utf8.count == 64,
              parts[2].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return id
    }

    public static let contextRequested = "context_requested_v1"
    /// Quiet-at-capture recording that waited over 48 hours and was filed as
    /// no speech without Whisper. Kept so a later sound pass can find and undo it.
    public static let backlogQuiet = "backlog_quiet_v1"
}

/// Database selection, commit validation and inference must agree on which
/// earlier words are independent of the current overlapping recording.
public enum AudioRefinementHint {
    public static func comparableText(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    /// A repeated older row may be followed by a useful newer sentence, or
    /// just by the last few words of that same repeat. Any four-word match
    /// spanning the join lies within three words on either side of it.
    public static func canUseNewerRow(older: String, newer: String, saved: String) -> Bool {
        // Never leave behind an unfinished clause or any unique qualification
        // after the repeated text. It can contain e.g. “but do not” or a price.
        guard older.utf8.count <= 4096, !independentContext(newer, saved: saved).isEmpty,
              let end = older.last(where: { !$0.isWhitespace }), ".!?。！？".contains(end) else { return false }
        let previous = comparableText(older)
        let previousWords = previous.split(separator: " ")
        let current = " " + comparableText(saved) + " "
        guard previousWords.count >= 4, current.contains(" " + previous + " ") else { return false }
        let next = comparableText(newer)
        let words = next.split(separator: " ")
        guard !words.isEmpty else { return false }
        if words.count < 4, current.contains(" " + next + " ") {
            return false
        }
        let boundary = (previousWords.suffix(3) + words.prefix(3)).joined(separator: " ")
        return !independentContext(boundary, saved: saved).isEmpty
    }

    /// Remove repeated context only from the hint. Never trim words from either
    /// transcript. A fully repeated hint cannot support an independent read.
    public static func independentContext(_ prior: String, saved: String) -> String {
        guard prior.utf8.count <= 4096, saved.utf8.count <= 4096 else { return "" }
        func phrases(_ text: String) -> Set<[Substring]> {
            let words = comparableText(text).split(separator: " ")
            return Set(words.indices.dropLast(3).map { Array(words[$0..<($0 + 4)]) })
        }
        let current = phrases(saved)
        guard !current.isEmpty, !current.isDisjoint(with: phrases(prior)) else { return prior }
        // Keep only complete preceding sentences. Removing the middle of a
        // sentence can reverse a negative or change a number.
        var end = prior.startIndex
        for index in prior.indices where ".!?。！？\n".contains(prior[index]) {
            let next = prior.index(after: index)
            guard next == prior.endIndex || prior[next].isWhitespace else { continue }
            if !current.isDisjoint(with: phrases(String(prior[..<next]))) { break }
            end = next
        }
        return String(prior[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Captured audio data
public struct CapturedAudio: Sendable {
    /// Unique identifier for this audio sample
    public let id: UUID

    /// Timestamp when audio was captured
    public let timestamp: Date

    /// Audio data in PCM Int16 format, 16kHz mono
    public let audioData: Data

    /// Duration of the audio sample in seconds
    public let duration: TimeInterval

    /// Audio source type
    public let source: AudioSource

    /// Sample rate (should always be 16000 for AI transcription)
    public let sampleRate: Int

    /// Number of channels (should always be 1 for mono)
    public let channels: Int

    /// Optional native PCM lineage. Older/imported packets do not invent one.
    public let sampleIdentity: LiveAudioSampleIdentity?
    public let clockAnchor: AudioCaptureClockAnchor?
    /// Ephemeral native Mac-audio admission; never persisted or minted for imported PCM.
    public let systemAudioAdmission: NativeMutationFence?
    /// Ephemeral native live-draft admission for the exact microphone route that captured this PCM.
    public let microphoneRouteAdmission: NativeMutationFence?
    /// Captured before queue delivery; playback transitions invalidate already queued PCM for triggers.
    public let voiceMarkerPlaybackAdmission: VoiceMarkerPlaybackAdmission?
    /// Set only on recognition PCM when it was attributed to permitted Mac playback.
    public let confirmedPlaybackEcho: Bool
    public let originalZeroFormat: OriginalZeroPCMFormat?
    public var continuityID: UUID? { sampleIdentity?.continuityID }

    public init(
        id: UUID = UUID(),
        timestamp: Date,
        audioData: Data,
        duration: TimeInterval,
        source: AudioSource,
        sampleRate: Int = 16000,
        channels: Int = 1,
        sampleIdentity: LiveAudioSampleIdentity? = nil,
        voiceMarkerPlaybackAdmission: VoiceMarkerPlaybackAdmission? = nil,
        clockAnchor: AudioCaptureClockAnchor? = nil,
        systemAudioAdmission: NativeMutationFence? = nil,
        microphoneRouteAdmission: NativeMutationFence? = nil,
        confirmedPlaybackEcho: Bool = false, originalZeroFormat: OriginalZeroPCMFormat? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.audioData = audioData
        self.duration = duration
        self.source = source
        self.sampleRate = sampleRate
        self.channels = channels
        self.systemAudioAdmission = systemAudioAdmission
        self.microphoneRouteAdmission = microphoneRouteAdmission
        self.clockAnchor = clockAnchor
        self.sampleIdentity = sampleIdentity
        self.voiceMarkerPlaybackAdmission = voiceMarkerPlaybackAdmission
        self.confirmedPlaybackEcho = confirmedPlaybackEcho
        self.originalZeroFormat = originalZeroFormat
    }
}

/// Audio capture statistics
public struct AudioCaptureStatistics: Sendable {
    public let microphoneSamplesRecorded: Int
    public let systemAudioSamplesRecorded: Int
    public let microphoneDurationSeconds: TimeInterval
    public let systemAudioDurationSeconds: TimeInterval
    public let captureStartTime: Date?
    public let lastSampleTime: Date?
    public let meetingDetectedCount: Int
    public let autoMuteCount: Int
    public let droppedPackets: Int
    public let recentDroppedRanges: [AudioCaptureDroppedRange]

    public init(
        microphoneSamplesRecorded: Int,
        systemAudioSamplesRecorded: Int,
        microphoneDurationSeconds: TimeInterval,
        systemAudioDurationSeconds: TimeInterval,
        captureStartTime: Date?,
        lastSampleTime: Date?,
        meetingDetectedCount: Int,
        autoMuteCount: Int,
        droppedPackets: Int = 0, recentDroppedRanges: [AudioCaptureDroppedRange] = []
    ) {
        self.microphoneSamplesRecorded = microphoneSamplesRecorded
        self.systemAudioSamplesRecorded = systemAudioSamplesRecorded
        self.microphoneDurationSeconds = microphoneDurationSeconds
        self.systemAudioDurationSeconds = systemAudioDurationSeconds
        self.captureStartTime = captureStartTime
        self.lastSampleTime = lastSampleTime
        self.meetingDetectedCount = meetingDetectedCount
        self.droppedPackets = droppedPackets
        self.recentDroppedRanges = recentDroppedRanges
        self.autoMuteCount = autoMuteCount
    }
}

/// Meeting detection state
public struct MeetingState: Sendable {
    public let isInMeeting: Bool
    public let detectedApp: String?
    public let detectedAt: Date?

    public init(isInMeeting: Bool, detectedApp: String? = nil, detectedAt: Date? = nil) {
        self.isInMeeting = isInMeeting
        self.detectedApp = detectedApp
        self.detectedAt = detectedAt
    }

    public static let notInMeeting = MeetingState(isInMeeting: false)
}

/// Transcription word timing information
public struct TranscriptionWord: Sendable {
    public let word: String
    public let start: Double  // Seconds from start of audio
    public let end: Double
    public let confidence: Double?

    public init(word: String, start: Double, end: Double, confidence: Double? = nil) {
        self.word = word
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

/// Audio sentence with transcription and file reference
/// Used for timeline playback and search results
public struct AudioSentence: Sendable, Identifiable {
    public let id: String
    public let sessionID: String?
    public let text: String
    public let startTime: Date
    public let endTime: Date
    public let duration: TimeInterval
    public let source: AudioSource
    public let confidence: Double
    public let wordCount: Int
    public let filePath: String
    public let fileSize: Int64
    public let createdAt: Date

    public init(
        id: String,
        sessionID: String?,
        text: String,
        startTime: Date,
        endTime: Date,
        duration: TimeInterval,
        source: AudioSource,
        confidence: Double,
        wordCount: Int,
        filePath: String,
        fileSize: Int64,
        createdAt: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.duration = duration
        self.source = source
        self.confidence = confidence
        self.wordCount = wordCount
        self.filePath = filePath
        self.fileSize = fileSize
        self.createdAt = createdAt
    }
}
