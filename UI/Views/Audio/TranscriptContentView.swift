import App
import SwiftUI
import AppKit
import Database
import Shared

@MainActor
final class SelectedRecordingTranscription: ObservableObject {
    enum Phase: Equatable {
        case idle
        case transcribing(AudioSource)
        case cancelling
        case finished(SelectedTranscriptionResult)
    }

    @Published var phase = Phase.idle
    @Published var canStart = false

    var status: String? {
        switch phase {
        case .idle: return nil
        case .transcribing(let source):
            let recording = source == .system ? "Mac audio" : "microphone recording"
            return "Transcribing \(recording)…"
        case .cancelling: return "Cancelling transcription…"
        case .finished(.saved): return "Transcript saved."
        case .finished(.reviewQueued): return "This recording is queued for another pass."
        case .finished(.noSpeechDetected): return "No words were detected in this recording."
        case .finished(.changed): return "This recording changed. Check the updated entry."
        case .finished(.verificationUnavailable): return "The original recording couldn’t be verified."
        case .finished(.modelUnavailable): return "The local transcription model is unavailable."
        case .finished(.busy): return "Audio processing is busy. Try again shortly."
        case .finished(.failed): return "Transcription couldn’t finish. Try again shortly."
        case .finished(.cancelled): return "Transcription cancelled."
        }
    }
}

private struct SelectedRecordingTranscriptionButton: View {
    @ObservedObject var transcription: SelectedRecordingTranscription
    let action: () -> Void

    var body: some View {
        Button("Transcribe", action: action)
            .buttonStyle(.link)
            .font(.caption)
            .disabled(!transcription.canStart)
    }
}

private struct SelectedRecordingTranscriptionStatus: View {
    @ObservedObject var transcription: SelectedRecordingTranscription
    let onCancel: () -> Void

    var body: some View {
        if let status = transcription.status {
            HStack(spacing: 8) {
                switch transcription.phase {
                case .transcribing, .cancelling:
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                case .idle, .finished:
                    EmptyView()
                }
                Text(status)
                if case .transcribing = transcription.phase {
                    Button("Cancel", action: onCancel)
                        .buttonStyle(.link)
                        .accessibilityLabel("Cancel transcription")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// SwiftUI view displaying audio transcriptions in the transcript window
struct TranscriptContentView: View {
    let transcriptions: [AudioTranscription]
    let timestamp: Date
    let isTruncated: Bool
    @ObservedObject var playback: TranscriptAudioPlayback
    let onReveal: (TranscriptAudioRequest) -> Void
    let onClose: () -> Void
    var speakers: [CompanionSpeakerPresentation] = []
    var recordingReferences: [V23TranscriptReference] = []
    var enrichmentNotice: String? = nil
    let recordingSummary: String?
    let timelineScrollRequest: UUID?
    var recordingsAreUpdating = false
    var selectedTranscription: SelectedRecordingTranscription? = nil
    var onTranscribe: ((AudioTranscription) -> Void)? = nil
    var onCancelTranscription: (() -> Void)? = nil
    @State private var positionedRequest: UUID? = nil
    // Keep only the document's size during a revoked read, never the old rows.
    // This cache is deliberately not observed while the user scrolls.
    @State private var lastLayout = DocumentSize()

    private final class DocumentSize {
        var height: CGFloat = 0
        var headerHeight: CGFloat = 0
    }

    private struct HeaderHeight: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    /// Strip whisper.cpp control tokens for display (handles legacy DB records)
    static func stripControlTokens(_ text: String) -> String {
        let stripped = text.replacingOccurrences(
            of: "\\[.*?\\]",
            with: "",
            options: .regularExpression
        )
        let collapsed = stripped.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let headerFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static let selectedTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private struct DocumentLayout: Equatable {
        let request: UUID
        let height: CGFloat
    }

    private struct LaidOutRequest: PreferenceKey {
        static let defaultValue: DocumentLayout? = nil
        static func reduce(value: inout DocumentLayout?, nextValue: () -> DocumentLayout?) {
            value = nextValue() ?? value
        }
    }

    private enum ListEntry: Identifiable {
        enum ID: Hashable { case item(TranscriptPanelItem.ID), selectedTime }

        case item(TranscriptPanelItem)
        case selectedTime(TranscriptTimelineSelection)

        var id: ID {
            switch self {
            case .item(let item): return .item(item.id)
            case .selectedTime: return .selectedTime
            }
        }
    }

    var panelItems: [TranscriptPanelItem] {
        TranscriptPanelItem.make(recordings: transcriptions, speakers: speakers, timestamp: timestamp,
                                 recordingReferences: recordingReferences)
    }

    func transcriptionCandidate(for item: TranscriptPanelItem) -> AudioTranscription? {
        guard timelineScrollRequest != nil, !recordingsAreUpdating, onTranscribe != nil,
              case .recording(let row) = item, row.repeatedCount == 1,
              item.range(at: timestamp) != nil,
              AppCoordinator.canRequestTranscription(for: row.transcription) else { return nil }
        return row.transcription
    }

    var body: some View {
        let items = panelItems
        let selection = timelineScrollRequest.map { _ in TranscriptTimelineSelection(items: items, at: timestamp) }
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    header {
                        proxy.scrollTo(ListEntry.ID.selectedTime, anchor: .center)
                    }
                    Divider().background(Color.white.opacity(0.1))

                    if isTruncated {
                        Text("Showing the latest \(TranscriptRecordingLoader.maximumRows) audio entries in this one-hour window. Move the timeline to see earlier audio.")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.6))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }

                    if let enrichmentNotice {
                        Text(enrichmentNotice).font(.caption).foregroundStyle(.secondary).padding(8)
                    }
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: HeaderHeight.self, value: geometry.size.height)
                    }
                }
                .onPreferenceChange(HeaderHeight.self) { height in
                    if !recordingsAreUpdating && height > 0 { lastLayout.headerHeight = height }
                }
                .frame(minHeight: recordingsAreUpdating ? lastLayout.headerHeight : nil, alignment: .top)

                if items.isEmpty && selection == nil {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "waveform.slash")
                            .font(.system(size: 32))
                            .foregroundColor(.white.opacity(0.3))
                        Text("No audio recordings for this time range")
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.4))
                    }
                    Spacer()
                } else {
                    recordings(items, selection: selection)
                        .onPreferenceChange(LaidOutRequest.self) { layout in
                            guard let layout, layout.request == timelineScrollRequest else { return }
                            lastLayout.height = layout.height
                            guard layout.request != positionedRequest else { return }
                            proxy.scrollTo(ListEntry.ID.selectedTime, anchor: .center)
                            positionedRequest = layout.request
                        }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func header(jumpToSelectedTime: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Audio Recordings")
                    .font(.headline)
                    .foregroundColor(.white)
                Text(Self.headerFormatter.string(from: timestamp))
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.6))
                if let recordingSummary {
                    Text(recordingSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if timelineScrollRequest != nil {
                Button(action: jumpToSelectedTime) {
                    Label("Jump to selected time", systemImage: "scope")
                }
                .controlSize(.small)
                .disabled(recordingsAreUpdating)
            }

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundColor(.white.opacity(0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close audio recordings")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func recordings(_ items: [TranscriptPanelItem], selection: TranscriptTimelineSelection?) -> some View {
        var entries = items.map(ListEntry.item)
        if let selection, !recordingsAreUpdating {
            entries.insert(.selectedTime(selection), at: selection.insertionIndex)
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                // Keep the cue and rows in one identity space as their order changes.
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 0) {
                        switch entry {
                        case .item(let item):
                            recordingRow(item, isAtSelectedTime: selection?.matchingIDs.contains(item.id) == true)
                        case .selectedTime(let selection):
                            selectedTimeCue(selection, isEmpty: items.isEmpty)
                        }
                    }
                }
            }
            .padding(16)
            // A cold NSHostingView can start its task before the lazy stack
            // has a document to scroll. Wait for the actual content layout.
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: LaidOutRequest.self,
                        value: !recordingsAreUpdating && geometry.size.height > 0 && geometry.size.width > 0
                            ? timelineScrollRequest.map { DocumentLayout(request: $0, height: geometry.size.height) } : nil)
                }
            }
            .frame(minHeight: recordingsAreUpdating ? lastLayout.height : nil, alignment: .topLeading)
        }
        .scrollDisabled(recordingsAreUpdating)
        .overlay {
            if recordingsAreUpdating {
                VStack(spacing: 6) {
                    Text("Updating recordings…").foregroundStyle(.secondary)
                    transcriptionStatus
                }
            }
        }
    }

    private func selectedTimeCue(_ selection: TranscriptTimelineSelection, isEmpty: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Selected time \(Self.selectedTimeFormatter.string(from: timestamp))", systemImage: "scope")
                    .font(.subheadline.weight(.semibold))
                if selection.ranges.isEmpty {
                    Text(isEmpty ? "No audio recordings in the loaded time range." :
                         "No recording entry covers this time in the loaded page.")
                } else {
                    ForEach(selection.ranges, id: \.source) { range in
                        let start = Self.selectedTimeFormatter.string(from: range.start)
                        let end = Self.selectedTimeFormatter.string(from: range.end)
                        let source = range.source == .system ? "Mac audio" : range.source.displayName
                        let interval = range.isApproximate ? "about \(start)–\(end)" : "\(start)–\(end)"
                        Text("\(source) · \(interval)")
                    }
                }
            }
            .accessibilityElement(children: .combine)
            transcriptionStatus
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var transcriptionStatus: some View {
        if let selectedTranscription, let onCancelTranscription {
            SelectedRecordingTranscriptionStatus(transcription: selectedTranscription, onCancel: onCancelTranscription)
        }
    }

    private func recordingRow(_ item: TranscriptPanelItem, isAtSelectedTime: Bool) -> some View {
        rowContents(item)
            .background((isAtSelectedTime ? Color.accentColor.opacity(0.06) : .clear),
                        in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func rowContents(_ item: TranscriptPanelItem) -> some View {
        switch item {
        case .recording(let row):
            TranscriptionRow(row: row, playback: playback, onReveal: onReveal,
                selectedTranscription: transcriptionCandidate(for: item).flatMap { _ in selectedTranscription },
                onTranscribe: onTranscribe)
        case .turn(let turn):
            VStack(alignment: .leading, spacing: 4) {
                Text(turn.displayLabel + " · " + turn.presentation.enhancement.captureTrack.displayName + " · " + turn.statusText)
                    .font(.caption).foregroundStyle(.secondary)
                Text(turn.turn.text).textSelection(.enabled)
            }.padding(.vertical, 6)
        case .original(let original):
            VStack(alignment: .leading, spacing: 4) {
                if !original.presentation.enhancement.enhancedText.isEmpty {
                    DisclosureGroup("Full refined transcript · recording-level timing") {
                        Text(original.presentation.enhancement.enhancedText).textSelection(.enabled)
                    }
                }
                DisclosureGroup("Original draft and recordings") {
                    Text(original.presentation.firstPassText).textSelection(.enabled)
                    ForEach(transcriptions.filter { record in original.presentation.firstPassReferences.contains { $0.rowID == record.id } }, id: \.id) { record in
                        ForEach(TranscriptPresentationPolicy.presentationRows(from: [record])) { row in
                            TranscriptionRow(row: row, playback: playback, onReveal: onReveal)
                        }
                    }
                }
            }.padding(.vertical, 6)
        }
    }
}

// MARK: - Presentation Policy

struct TranscriptPresentationRow: Identifiable {
    let transcription: AudioTranscription
    private(set) var repeatedCount: Int = 1
    let captionLabel: String?
    let captionSignature: String?
    private(set) var endedAt: Date
    private(set) var intervals: [TranscriptTimeRange]

    var id: Int64 { transcription.id }

    var textPreparationLabel: String? {
        TranscriptPreparation.recordingWindowLabel(transcription)
    }

    var displayText: String {
        if repeatedCount > 1, let captionLabel {
            return "Ambient audio: \(captionLabel) (\(repeatedCount) entries)"
        }
        return TranscriptContentView.stripControlTokens(transcription.text)
    }

    var isCollapsedAmbientCaption: Bool {
        repeatedCount > 1 && captionLabel != nil
    }

    init(transcription: AudioTranscription, captionLabel: String?, captionSignature: String?) {
        self.transcription = transcription
        self.captionLabel = captionLabel
        self.captionSignature = captionSignature
        endedAt = transcription.endTime
        intervals = [TranscriptTimeRange(transcription)]
    }

    mutating func merge(with next: AudioTranscription) {
        repeatedCount += 1
        endedAt = max(endedAt, next.endTime)
        intervals.append(TranscriptTimeRange(next))
    }
}

enum TranscriptPresentationPolicy {
    static func enrichmentNotice(hasCursor: Bool, isIncomplete: Bool) -> String? {
        if hasCursor { return "More speaker and quality entries are available to check." }
        if isIncomplete { return "Speaker and quality coverage is unconfirmed." }
        return nil
    }

    static func recordingSummary(_ counts: RecordingCounts) -> String? {
        var parts = ["\(counts.withWords.formatted()) with words"]
        if counts.awaiting > 0 { parts.append("\(counts.awaiting.formatted()) awaiting first text") }
        if counts.likelyQuiet > 0 { parts.append("\(counts.likelyQuiet.formatted()) likely quiet") }
        if counts.noWords > 0 { parts.append("\(counts.noWords.formatted()) with no words saved") }
        if counts.blank > 0 { parts.append("\(counts.blank.formatted()) verified blank") }
        guard parts.count > 1 || counts.withWords > 0 else { return nil }
        return parts.joined(separator: " · ")
    }

    private static let captionTerms: Set<String> = [
        "alarm",
        "applause",
        "background",
        "beep",
        "bell",
        "breathing",
        "camera",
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
        "wind"
    ]

    static func presentationRows(from transcriptions: [AudioTranscription]) -> [TranscriptPresentationRow] {
        let sorted = transcriptions.sorted {
            $0.startTime == $1.startTime ? $0.id < $1.id : $0.startTime < $1.startTime
        }
        var rows: [TranscriptPresentationRow] = []

        for transcription in sorted {
            let caption = ambientCaption(for: transcription)
            if let caption, let last = rows.last, last.captionSignature == caption.signature,
               last.transcription.source == transcription.source,
               !TranscriptAudioRequest(transcription: transcription).hasAudioPath,
               !TranscriptAudioRequest(transcription: last.transcription).hasAudioPath {
                rows[rows.count - 1].merge(with: transcription)
                continue
            }

            rows.append(TranscriptPresentationRow(transcription: transcription,
                captionLabel: caption?.label, captionSignature: caption?.signature))
        }

        return rows
    }

    private static func ambientCaption(for transcription: AudioTranscription) -> (signature: String, label: String)? {
        ambientCaptionSignature(for: transcription.text, transcriptStatus: transcription.transcriptStatus)
    }

    static func ambientCaptionSignature(for text: String, transcriptStatus: String) -> (signature: String, label: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        let hasCaptionMarker = lower.contains("*")
            || (lower.hasPrefix("(") && lower.hasSuffix(")"))
            || (lower.hasPrefix("[") && lower.hasSuffix("]"))
        let isStatusRow = transcriptStatus.lowercased() != "transcribed"
        guard hasCaptionMarker || isStatusRow else { return nil }

        let tokens = normalizedTokens(from: lower)
        guard !tokens.isEmpty else { return nil }

        let canonicalTokens = repeatedPhraseCollapsed(tokens)
        guard canonicalTokens.contains(where: captionTerms.contains) else { return nil }

        let label = canonicalTokens.joined(separator: " ")
        return ("ambient:\(label)", label)
    }

    private static func normalizedTokens(from text: String) -> [String] {
        let separators = CharacterSet.alphanumerics.inverted
        return text
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func repeatedPhraseCollapsed(_ tokens: [String]) -> [String] {
        guard tokens.count > 1 else { return tokens }

        for phraseLength in 1...max(1, tokens.count / 2) {
            guard tokens.count % phraseLength == 0 else { continue }

            let phrase = Array(tokens[0..<phraseLength])
            var isRepeatedPhrase = true
            var index = phraseLength
            while index < tokens.count {
                let nextPhrase = Array(tokens[index..<(index + phraseLength)])
                if nextPhrase != phrase {
                    isRepeatedPhrase = false
                    break
                }
                index += phraseLength
            }

            if isRepeatedPhrase {
                return phrase
            }
        }

        return tokens
    }
}

// MARK: - Cursor Policy

enum TranscriptCursorPolicy {
    enum Action: Equatable {
        case pushPointingHand
        case pop
    }

    static func action(hovering: Bool, hasAudioFile: Bool, cursorIsPushed: Bool) -> Action? {
        if hovering && hasAudioFile {
            return cursorIsPushed ? nil : .pushPointingHand
        }

        return cursorIsPushed ? .pop : nil
    }
}

// MARK: - Transcription Row

private struct TranscriptionRow: View {
    let row: TranscriptPresentationRow
    @ObservedObject var playback: TranscriptAudioPlayback
    let onReveal: (TranscriptAudioRequest) -> Void
    var selectedTranscription: SelectedRecordingTranscription? = nil
    var onTranscribe: ((AudioTranscription) -> Void)? = nil
    @State private var isHovering = false
    @State private var didPushCursor = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var transcription: AudioTranscription {
        row.transcription
    }

    private var duration: TimeInterval {
        row.endedAt.timeIntervalSince(transcription.startTime)
    }

    private var formattedDuration: String {
        let seconds = Int(duration)
        if seconds < 60 {
            return "\(seconds)s"
        }
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    private var request: TranscriptAudioRequest { TranscriptAudioRequest(transcription: transcription) }
    private var isSelected: Bool { playback.state.request == request }
    private var isPlaying: Bool { isSelected && playback.state.phase == .playing }
    private var isLoading: Bool { isSelected && playback.state.phase == .loading }
    private var playLabel: String {
        if isLoading { return "Cancel audio loading" }
        if isPlaying { return "Pause audio" }
        if isSelected && playback.state.phase == .paused { return "Resume audio" }
        if request.requiresVerifiedExcerpt { return "Play the verified original recording in Retrace" }
        return request.hasAudioPath ? "Play audio" : "Audio file unavailable"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Time
            Text(Self.timeFormatter.string(from: transcription.startTime))
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.white.opacity(0.5))
                .frame(width: 60, alignment: .leading)

            // Source badge
            sourceBadge
                .frame(width: 36)

            VStack(alignment: .leading, spacing: 3) {
                // Content: transcript text or raw audio indicator
                if row.displayText.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.35))
                        Text("Audio recorded (\(formattedDuration))")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.4))
                            .italic()
                    }
                } else {
                    Text(row.displayText)
                        .font(.system(size: 13))
                        .foregroundColor(row.isCollapsedAmbientCaption ? .white.opacity(0.58) : .white.opacity(0.85))
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let label = row.textPreparationLabel {
                    Text(label)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.6))
                }
                if let selectedTranscription, let onTranscribe {
                    let recording = transcription.source == .system ? "Mac audio" : "microphone recording"
                    SelectedRecordingTranscriptionButton(transcription: selectedTranscription) { onTranscribe(transcription) }
                        .accessibilityLabel("Transcribe \(recording) at \(Self.timeFormatter.string(from: transcription.startTime))")
                }
                if isSelected, let message = playback.state.message {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            Spacer()

            HStack(spacing: 4) {
                Button { playback.toggle(request) } label: {
                    Group {
                        if isLoading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 12))
                        }
                    }
                    .frame(width: 24, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundColor(isSelected ? .blue : .white.opacity(0.65))
                .disabled(!request.hasAudioPath)
                .help(playLabel)
                .accessibilityLabel("\(playLabel) at \(Self.timeFormatter.string(from: transcription.startTime))")

                if request.hasAudioPath {
                    Button { onReveal(request) } label: {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 13))
                            .foregroundColor(isHovering ? .blue : .white.opacity(0.4))
                            .frame(width: 20, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help("Reveal audio file in Finder")
                    .accessibilityLabel("Reveal audio file in Finder")
                }
            }
            .onHover { applyCursorAction(hovering: $0) }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isPlaying ? Color.blue.opacity(0.1) : (isHovering ? Color.white.opacity(0.05) : Color.clear))
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .onDisappear {
            releaseCursorIfNeeded()
        }
    }

    private func applyCursorAction(hovering: Bool) {
        guard let action = TranscriptCursorPolicy.action(
            hovering: hovering,
            hasAudioFile: request.hasAudioPath,
            cursorIsPushed: didPushCursor
        ) else {
            return
        }

        switch action {
        case .pushPointingHand:
            NSCursor.pointingHand.push()
            didPushCursor = true
        case .pop:
            NSCursor.pop()
            didPushCursor = false
        }
    }

    private func releaseCursorIfNeeded() {
        guard didPushCursor else { return }
        NSCursor.pop()
        didPushCursor = false
    }

    @ViewBuilder
    private var sourceBadge: some View {
        let (icon, label) = sourceInfo
        HStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 9))
            Text(label)
                .font(.system(size: 9, weight: .medium))
        }
        .foregroundColor(sourceColor.opacity(0.8))
    }

    private var sourceInfo: (String, String) {
        switch transcription.source {
        case .microphone:
            return ("mic.fill", "Mic")
        case .system:
            return ("speaker.wave.2.fill", "Sys")
        case .zoom:
            return ("video.fill", "Zm")
        default:
            return ("waveform", "?")
        }
    }

    private var sourceColor: Color {
        switch transcription.source {
        case .microphone: return .blue
        case .system: return .green
        case .zoom: return .orange
        default: return .gray
        }
    }
}
