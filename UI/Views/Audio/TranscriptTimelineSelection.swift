import App
import Database
import Foundation
import Shared

struct TranscriptTimeRange: Equatable {
    let source: AudioSource
    let start: Date
    let end: Date
    let isApproximate: Bool

    init(source: AudioSource, start: Date, end: Date, isApproximate: Bool = false) {
        self.source = source
        self.start = start
        self.end = end
        self.isApproximate = isApproximate
    }

    init(_ recording: AudioTranscription) {
        self.init(source: recording.source, start: recording.startTime, end: recording.endTime)
    }

    func contains(_ instant: Date) -> Bool { start <= instant && instant < end }
}

enum TranscriptPanelItem: Identifiable {
    case recording(TranscriptPresentationRow)
    case turn(PreparedTranscriptTurn)
    case original(PreparedTranscriptOriginal)

    var id: String {
        switch self {
        case .recording(let row): return PreparedTranscriptItem.recording(row.transcription).id
        case .turn(let turn): return turn.id
        case .original(let original): return original.id
        }
    }

    var startedAt: Date {
        switch self {
        case .recording(let row): return row.transcription.startTime
        case .turn(let turn): return turn.interval.start
        case .original(let original): return original.startedAt
        }
    }

    func range(at instant: Date) -> TranscriptTimeRange? {
        let range: TranscriptTimeRange
        switch self {
        case .recording(let row):
            // Merged ambient rows can have gaps. The aggregate display span
            // never establishes coverage between the individual entries.
            return row.intervals.last { $0.contains(instant) }
        case .turn(let turn):
            range = TranscriptTimeRange(source: turn.presentation.enhancement.captureTrack,
                start: turn.interval.start, end: turn.interval.end, isApproximate: true)
        case .original(let original):
            let identity = original.presentation.firstPassSourceIdentity
            guard identity.isValid else { return nil }
            let end = original.startedAt.addingTimeInterval(Double(identity.sampleCount) / Double(identity.sampleRate))
            range = TranscriptTimeRange(source: original.presentation.enhancement.captureTrack,
                start: original.startedAt, end: end, isApproximate: true)
        }
        return range.contains(instant) ? range : nil
    }

    static func make(recordings: [AudioTranscription], speakers: [CompanionSpeakerPresentation], timestamp: Date,
                     recordingReferences: [V23TranscriptReference] = []) -> [Self] {
        if speakers.isEmpty {
            // Form consecutive groups chronologically. Only this panel's
            // outer display reverses the order of the groups.
            return TranscriptPresentationPolicy.presentationRows(from: recordings)
                .map(Self.recording).sorted(by: newestFirst)
        }
        let window = TranscriptRecordingLoader.windowSeconds
        let interval = DateInterval(start: timestamp.addingTimeInterval(-window), end: timestamp.addingTimeInterval(window))
        // This projection is already sorted newest first by its checked evidence.
        return PreparedTranscriptProjection.make(recordings: recordings, speakers: speakers,
            interval: interval, recordingReferences: recordingReferences).items.flatMap { item in
            switch item {
            case .recording(let row): return TranscriptPresentationPolicy.presentationRows(from: [row]).map(Self.recording)
            case .turn(let turn): return [.turn(turn)]
            case .original(let original): return [.original(original)]
            }
        }
    }

    private static func newestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.startedAt != rhs.startedAt { return lhs.startedAt > rhs.startedAt }
        if case .recording(let left) = lhs, case .recording(let right) = rhs {
            if left.endedAt != right.endedAt { return left.endedAt > right.endedAt }
            return left.id > right.id
        }
        return lhs.id > rhs.id
    }
}

struct TranscriptTimelineSelection {
    let insertionIndex: Int
    let matchingIDs: Set<TranscriptPanelItem.ID>
    let ranges: [TranscriptTimeRange]

    init(items: [TranscriptPanelItem], at instant: Date) {
        var firstMatch: Int?
        var matches = Set<TranscriptPanelItem.ID>()
        var rangesBySource: [AudioSource: TranscriptTimeRange] = [:]
        for (index, item) in items.enumerated() {
            guard let range = item.range(at: instant) else { continue }
            if firstMatch == nil { firstMatch = index }
            matches.insert(item.id)
            // Prefer the saved row's wall-clock range over a speaker projection
            // with approximate wall-clock timing. Keep independent tracks visible.
            if let existing = rangesBySource[range.source], !existing.isApproximate || range.isApproximate { continue }
            rangesBySource[range.source] = range
        }
        insertionIndex = firstMatch ?? items.firstIndex { $0.startedAt <= instant } ?? items.endIndex
        matchingIDs = matches
        ranges = rangesBySource.values.sorted { $0.source.rawValue < $1.source.rawValue }
    }
}
