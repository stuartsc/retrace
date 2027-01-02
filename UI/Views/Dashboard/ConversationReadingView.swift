import AppKit
import Processing
import Shared
import SwiftUI

/// Observe only revisions of a rendered paragraph. SwiftUI owns the prior value
/// until the next update. No history scan, disk copy of words or change to recognition.
struct ConversationRevisionSample: Equatable {
    private let id: String
    private let source: AudioSource
    private let text: String
    private let stage: TranscriptRevisionQuality.Stage?

    init(_ passage: ConversationPassage) {
        id = passage.id
        source = passage.source
        text = passage.text
        if passage.isLive || passage.isRecordingExcerpt { stage = .preview }
        else {
            switch passage.item?.recording?.transcriptionPass {
            case 1: stage = .firstPass
            case 2: stage = .quality
            case 3: stage = .context
            default: stage = nil
            }
        }
    }

    func change(from old: Self) -> String? {
        guard id == old.id, source == old.source, let stage, let previous = old.stage else { return nil }
        if previous == stage && (old.text == text || (stage == .preview && text.hasPrefix(old.text))) { return nil }
        let review = TranscriptRevisionQuality.evaluate(stage: stage, saved: old.text, candidate: text,
            confidence: nil, candidateIsClean: true)
        return "[ConversationRevision] source=\(source.rawValue) from=\(previous.rawValue) \(review.measurement)"
    }
}

private struct ObserveConversationRevision: ViewModifier {
    let sample: ConversationRevisionSample

    func body(content: Content) -> some View {
        if #available(macOS 14, *) {
            content.onChange(of: sample) { previous, current in
                if let event = current.change(from: previous) { Log.info(event, category: .ui) }
            }
        } else { content }
    }
}

/// The same paragraph holds the words as recognition improves. Only this reader
/// subscribes to partial words; a partial cannot invalidate the evidence browser.
struct LiveConversationView<HeaderActions: View, Feedback: View, RowActions: View>: View {
    @ObservedObject var workspace: LiveContextWorkspaceModel
    @ObservedObject var model: LiveConversationModel
    let recording: Bool
    let active: Bool
    let returnToLive: () -> Void
    let openDetails: () -> Void
    @ViewBuilder let headerActions: () -> HeaderActions
    @ViewBuilder let feedback: () -> Feedback
    @ViewBuilder let rowActions: (ConversationPassage) -> RowActions

    @State private var pinnedLiveIDs: Set<LiveConversationLine.ID> = []
    @State private var olderLoad: Task<Void, Never>?

    var body: some View {
        let recent = active && recording && workspace.range != .custom ? LiveConversationLine.conversation(in: model.snapshot) : []
        let live = workspace.followingLive ? recent : recent.filter { pinnedLiveIDs.contains($0.id) }
        let reading = active && workspace.presentationReady ? workspace.conversationReading : ConversationReading()
        let passages = reading.rows(live: live)
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 18) { title; Spacer(minLength: 12); headerActions() }
                VStack(alignment: .leading, spacing: 10) { title; headerActions() }
            }
            .frame(maxWidth: 846, alignment: .leading)
            .padding(.horizontal, 24).padding(.vertical, 17)
            .frame(maxWidth: .infinity, alignment: .center)
            Divider()
            if active {
                feedback().font(.callout).padding(.horizontal, 24)
                if let microphoneNotice {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(microphoneNotice.title, systemImage: "mic.slash")
                            .font(.callout.weight(.medium)).foregroundStyle(Color.retraceWarning)
                        Text(microphoneNotice.detail).font(.callout).foregroundStyle(.secondary)
                        LiveTranscriptButton("live-microphone-settings") {
                            DashboardWindowController.shared.showAudioSettings()
                        } label: { Text("Open Audio Settings") }
                        .buttonStyle(.borderless).font(.callout)
                    }
                    .frame(maxWidth: 846, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 10)
                    .frame(maxWidth: .infinity)
                }
                if recording && workspace.range != .custom && model.snapshot?.enabled == false {
                    HStack(spacing: 9) {
                        Label("Live preview off", systemImage: "waveform.slash")
                        LiveTranscriptButton("live-enable-preview") {
                            Task { await model.setDraftsEnabled(true) }
                        } label: {
                            Text("Show words as I speak")
                        }
                        .disabled(model.changingEnabled)
                    }
                    .font(.callout).foregroundStyle(.secondary).buttonStyle(.borderless)
                    .frame(maxWidth: 846, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 8)
                    .frame(maxWidth: .infinity)
                }
                if let failure = workspace.audioError {
                    HStack(spacing: 9) {
                        Label("Saved conversation could not be refreshed", systemImage: "exclamationmark.circle")
                        LiveTranscriptButton("live-retry-history") { Task { await workspace.refresh(forceAfterJoin: true) } } label: {
                            Text("Retry")
                        }
                    }
                    .help(failure).font(.callout).buttonStyle(.borderless)
                    .frame(maxWidth: 846, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 8)
                    .frame(maxWidth: .infinity)
                }
                if let warning {
                    Button(action: openDetails) {
                        Label(warning, systemImage: "exclamationmark.circle")
                    }
                    .buttonStyle(.borderless).foregroundStyle(Color.retraceWarning)
                    .font(.callout).padding(.horizontal, 24).padding(.top, 8)
                    .help("Open recording and transcription details")
                }
                if !workspace.followingLive {
                    LiveTranscriptButton("live-return-to-live", action: resumeLive) {
                        Label("Return to live", systemImage: "arrow.up.to.line")
                    }
                    .buttonStyle(.borderless).font(.callout.weight(.medium))
                    .frame(maxWidth: 846, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 9)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                if passages.isEmpty {
                    emptyConversation
                } else {
                    transcript(passages, live: recent)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.retraceCard, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.10)) }
        .disabled(!active)
        .accessibilityHidden(!active)
        .onChange(of: active) { if !$0 { pinnedLiveIDs = []; cancelOlderLoad() } }
        .onDisappear { cancelOlderLoad() }
        .onChange(of: model.snapshot?.enabled) { if $0 != true { pinnedLiveIDs = [] } }
        .onChange(of: workspace.followingLive) { following in
            if following { pinnedLiveIDs = []; cancelOlderLoad() }
        }
    }

    private var title: some View {
        Text("Conversation")
            .font(.system(size: 22, weight: .semibold))
            .accessibilityAddTraits(.isHeader).fixedSize()
    }

    private var warning: String? {
        if let health = model.health, let source = [AudioSource.microphone, .system].first(where: health.recordingSaveFailures.contains) {
            return "\(LiveSourcePresentation.name(source)) audio could not be saved"
        }
        if recording, let capture = model.health?.runtime {
            switch capture.systemAudio.state {
            case .permissionDenied: return "Mac audio permission is needed"
            case .failed, .unavailable: return "Mac audio capture is unavailable"
            default: break
            }
        }
        if recording, let health = model.health, !health.uncompressedSources.isEmpty {
            return "Audio saved uncompressed · Using more disk space"
        }
        if model.health?.qualityWorkerNeedsAttention == true { return "Transcription needs attention" }
        return nil
    }

    private var microphoneNotice: (title: String, detail: String)? {
        guard recording, let health = model.health, let microphone = health.runtime?.microphone else { return nil }
        switch microphone.state {
        case .running where health.microphoneInputIsDigitallySilent:
            return ("No microphone signal", "The current input has been sending a flat signal. Check its mute switch or choose another microphone.")
        case .disabled:
            return ("Microphone recording is off", "Turn it on in Audio Settings to record your microphone.")
        case .mutedForMeeting:
            return ("Microphone muted during this meeting", "Check your audio recording settings if you expect microphone audio.")
        case .unavailable:
            return ("Microphone input unavailable", "Reconnect your microphone or choose another input.")
        case .failed:
            return ("Microphone capture could not start", "Check the selected input in Audio Settings.")
        case .permissionDenied:
            return ("Microphone permission is needed", "Allow Retrace to use the microphone in macOS System Settings.")
        default:
            return nil
        }
    }

    @ViewBuilder private var emptyConversation: some View {
        VStack(alignment: .leading, spacing: 9) {
            if workspace.audioError != nil {
                EmptyView()
            } else if !workspace.presentationReady && workspace.isLoading {
                Text("Opening conversation…")
            } else if !recording {
                Text("Recording paused")
            } else if model.snapshot?.enabled == false && workspace.range != .custom {
                Text("Waiting for saved words")
            } else if workspace.range == .custom {
                Text("No words in this interval")
            } else if let source = model.snapshot?.sources[.microphone], source.state != .listening && source.state != .windowedPreview {
                Text(source.notice)
                Button("Recording details", action: openDetails)
            } else if model.snapshot?.enabled == true {
                Text("Listening for words")
            } else {
                Text("No words to show yet")
            }
            if workspace.presentationReady && workspace.canLoadEarlierConversation {
                LiveTranscriptButton("live-find-earlier-words") {
                    Task { await workspace.loadEarlierConversation() }
                } label: {
                    earlierLabel
                }.disabled(workspace.loadingEarlierConversation)
            }
        }
        .buttonStyle(.borderless).font(.callout).foregroundStyle(.secondary)
        .frame(maxWidth: 846, alignment: .leading).padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var earlierLabel: some View {
        HStack(spacing: 7) {
            if workspace.loadingEarlierConversation {
                ProgressView().controlSize(.small)
                Text("Finding earlier words…")
            } else if workspace.earlierConversationFailed {
                Label("Couldn’t load earlier words. Try again", systemImage: "arrow.clockwise")
            } else {
                Label("Show earlier words", systemImage: "arrow.down")
            }
        }
    }

    private func transcript(_ passages: ConversationPassages, live: [LiveConversationLine]) -> some View {
        let closingCheck = workspace.comparingNewEnding(in: passages)
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // The scroll target includes the top margin so returning to
                    // live also restores the document's true leading edge.
                    Color.clear.frame(height: 16).id("reading-top").accessibilityHidden(true)
                    ForEach(IndexedPassages(passages: passages)) { entry in
                        let passage = passages[entry.index]
                        let previous = entry.index == passages.startIndex ? nil : passages[entry.index - 1]
                        VStack(alignment: .leading, spacing: 0) {
                            if previous.map({ !Calendar.current.isDate($0.startedAt, inSameDayAs: passage.startedAt) }) ?? true {
                                HStack(spacing: 14) {
                                    Text(passage.startedAt, format: .dateTime.weekday(.wide).day().month(.wide).year())
                                        .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                        .accessibilityAddTraits(.isHeader)
                                    Rectangle().fill(.primary.opacity(0.12)).frame(height: 1)
                                }
                                .padding(.top, previous == nil ? 2 : 24)
                            }
                            paragraph(passage, continuation: passage.continues(previous),
                                      closingCheck: entry.index == passages.startIndex ? closingCheck : nil)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LiveContextTranscriptRowIdentity(rowID: entry.id))
                        .modifier(ObserveConversationRevision(sample: .init(passage)))
                        .onAppear { workspace.noteVisibleConversationPassage(entry.id, visible: true) }
                        .onDisappear { workspace.noteVisibleConversationPassage(entry.id, visible: false) }
                    }
                    if workspace.presentationReady && (workspace.canLoadEarlierConversation || workspace.loadingEarlierConversation) {
                        LiveTranscriptButton("live-reading-end") {
                            pauseReading(live: live)
                            requestOlder()
                        } label: { earlierLabel }
                        .buttonStyle(.borderless).font(.callout)
                        .disabled(workspace.loadingEarlierConversation)
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                    } else if workspace.presentationReady && workspace.audioError == nil && workspace.speakerError == nil {
                        Text(workspace.range == .history ? "Start of saved conversation" : "Start of this interval")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                    }
                }
                .frame(maxWidth: 846, alignment: .leading)
                .padding(.horizontal, 24).padding(.bottom, 15)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .focusable(active)
            .background(LiveContextScrollInteractionObserver(isActive: { active },
                shouldInitiallyFollow: { active && workspace.followingLive },
                onReturnToNewest: {
                    if !workspace.followingLive && workspace.range != .custom { resumeLive() }
                },
                onReadingPosition: { id in
                    if !workspace.followingLive { workspace.noteReadingPosition(id) }
                },
                olderPageRevision: workspace.olderPageRevision,
                lastPassageID: passages.isEmpty ? nil : passages.id(at: passages.endIndex - 1),
                revealLastPassage: { proxy.scrollTo($0, anchor: .bottom) },
                onApproachOlderEnd: {
                    !workspace.earlierConversationFailed && requestOlder()
                },
                onScroll: { pauseReading(live: live) }))
            .onAppear {
                if !workspace.followingLive, let anchor = workspace.pinnedReadingID {
                    proxy.scrollTo(anchor, anchor: .top)
                }
            }
            .onChange(of: workspace.followingLive) { following in
                if following { proxy.scrollTo("reading-top", anchor: .top) }
            }
            .onChange(of: passages.first?.id) { _ in
                if workspace.followingLive { proxy.scrollTo("reading-top", anchor: .top) }
            }
        }
    }

    // Start directly on user demand. SwiftUI can coalesce a completed request
    // and the next one in a single render, losing a Boolean .task(id:) edge.
    // The reader owns the task independently of lazy footer visibility.
    @discardableResult
    private func requestOlder() -> Bool {
        guard active, olderLoad == nil, !workspace.followingLive, workspace.presentationReady,
              workspace.canLoadEarlierConversation, !workspace.loadingEarlierConversation else { return false }
        olderLoad = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await workspace.loadEarlierConversation()
            if !Task.isCancelled { olderLoad = nil }
        }
        return true
    }

    private func cancelOlderLoad() {
        olderLoad?.cancel()
        olderLoad = nil
    }

    private func pauseReading(live: [LiveConversationLine]) {
        guard workspace.followingLive else { return }
        pinnedLiveIDs = Set(live.map(\.id))
        workspace.pauseFollowing()
    }

    private func resumeLive() {
        cancelOlderLoad()
        pinnedLiveIDs = []
        returnToLive()
    }

    private func paragraph(_ passage: ConversationPassage, continuation: Bool, closingCheck: UUID?) -> some View {
        let speaker = passage.speaker ?? LiveSourcePresentation.name(passage.source)
        return VStack(alignment: .leading, spacing: 4) {
            if !continuation {
                HStack(spacing: 7) {
                    Image(systemName: passage.speaker != nil ? "person.fill" : (passage.source == .microphone ? "mic.fill" : "speaker.wave.2.fill"))
                        .font(.caption.weight(.medium)).accessibilityHidden(true)
                    Text(speaker).font(.callout.weight(.semibold))
                    if passage.isLive {
                        Text("Live").font(.caption.weight(.medium)).foregroundStyle(Color.retraceSuccess)
                    } else if passage.isRecordingExcerpt {
                        Text("Draft excerpt").font(.callout).foregroundStyle(Color.retraceSecondary)
                            .help("These words cover part of the recording. Play the full audio or open Details to check progress.")
                    }
                    if closingCheck != nil {
                        // Both recordings stay fully readable and playable until
                        // the audio itself proves that the words were shared.
                        Text("Checking overlap").font(.callout).foregroundStyle(Color.retraceSecondary)
                            .help("These recordings share a few seconds. Both readings stay visible while Retrace compares the audio.")
                    }
                }
                .foregroundStyle(Color.retraceAccent)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            HStack(alignment: .top, spacing: 12) {
                Text(passage.startedAt, format: .dateTime.hour().minute().second())
                    .monospacedDigit().font(.system(size: 12)).foregroundStyle(Color.retraceSecondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: 82, height: 22, alignment: .leading)
                    .accessibilityLabel(Text("\(speaker), \(passage.startedAt.formatted(date: .omitted, time: .standard))"))
                if passage.isLive {
                    LiveDraftWords(text: passage.text, sourceName: speaker, traceID: passage.traceID, onPaint: model.painted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(passage.text)
                        .font(.system(size: 16)).lineSpacing(3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                }
                HStack(spacing: 5) { rowActions(passage) }
                    .foregroundStyle(.secondary)
            }
            if let original = passage.originalRecordingWording {
                DisclosureGroup {
                    if let fragment = passage.earlierDraftFragment, original.hasSuffix(fragment) {
                        let prefix = String(original.dropLast(fragment.count))
                        Text("\(prefix)\(Text(fragment).bold())")
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(original).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } label: {
                    if passage.compactEarlierDraft {
                        Text("Compare earlier draft")
                            .help("Show the earlier recording’s wording with the revised phrase in bold.")
                    } else if !passage.earlierDraftReadings.isEmpty {
                        let words = passage.earlierDraftReadings.map { "“\($0)”" }.joined(separator: " … ")
                        Text("Earlier draft · \(words)")
                            .fixedSize(horizontal: false, vertical: true)
                            .help("Show the original wording. The part Live revised appears in bold.")
                    } else if let ending = passage.earlierDraftEnding {
                        Text("Earlier ending · “\(ending)”")
                    } else {
                        Text("Original wording")
                    }
                }
                .font(.callout).padding(.top, 3)
            }
            if !passage.alternatives.isEmpty {
                ForEach(passage.alternatives) { alternate in
                    if let wording = alternate.otherEnding {
                        HStack(spacing: 8) {
                            Text("Other ending").foregroundStyle(.secondary)
                            Text(wording).textSelection(.enabled)
                            Spacer(minLength: 4)
                            rowActions(alternate.passage).foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    }
                }
                DisclosureGroup("Overlapping recordings (\(passage.alternatives.count))") {
                    ForEach(passage.alternatives) { alternate in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(alternate.passage.startedAt, format: .dateTime.hour().minute().second())
                                if alternate.passage.isRecordingExcerpt {
                                    Text("Partial transcript").foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                if alternate.otherEnding == nil { rowActions(alternate.passage) }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            Text(alternate.passage.text).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 3)
                    }
                }
                .font(.callout).padding(.top, 3)
            }
        }
        .padding(.top, continuation ? 4 : 16)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
    }
}

/// Preserve each passage's own list identity and consult its neighbour for a
/// dateline without copying or enumerating the complete saved archive on a partial.
private struct IndexedPassages: RandomAccessCollection {
    struct Entry: Identifiable {
        let id: String
        let index: Int
    }
    let passages: ConversationPassages
    var startIndex: Int { passages.startIndex }
    var endIndex: Int { passages.endIndex }
    subscript(index: Int) -> Entry {
        Entry(id: passages.id(at: index), index: index)
    }
}
