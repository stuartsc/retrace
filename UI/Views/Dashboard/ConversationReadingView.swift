import AppKit
import Shared
import SwiftUI

/// The same paragraph holds the words as recognition improves. Only this reader
/// subscribes to partial words; a partial cannot invalidate the evidence browser.
struct LiveConversationView<HeaderActions: View, Feedback: View, RowActions: View>: View {
    @ObservedObject var workspace: LiveContextWorkspaceModel
    @ObservedObject var model: LiveConversationModel
    let recording: Bool
    let active: Bool
    @Binding var position: String?
    let returnToLive: () -> Void
    let openDetails: () -> Void
    @ViewBuilder let headerActions: () -> HeaderActions
    @ViewBuilder let feedback: () -> Feedback
    @ViewBuilder let rowActions: (ConversationPassage) -> RowActions

    @State private var pinnedLiveIDs: Set<LiveConversationLine.ID> = []
    @State private var requestedOlder = false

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
            .frame(maxWidth: 780, alignment: .leading)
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
                    .frame(maxWidth: 780, alignment: .leading)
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
                    .frame(maxWidth: 780, alignment: .leading)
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
                    .frame(maxWidth: 780, alignment: .leading)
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
                    .frame(maxWidth: 780, alignment: .leading)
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
        .onChange(of: active) { if !$0 { pinnedLiveIDs = []; requestedOlder = false } }
        .onChange(of: model.snapshot?.enabled) { if $0 != true { pinnedLiveIDs = [] } }
        .onChange(of: workspace.followingLive) { following in
            if following { pinnedLiveIDs = [] }
        }
    }

    private var title: some View {
        Text("Conversation")
            .font(.system(size: 29, weight: .medium, design: .serif))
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
            if workspace.presentationReady && (workspace.canFindEarlierSavedWords || workspace.isFindingEarlierSavedWords) {
                LiveTranscriptButton("live-find-earlier-words") {
                    Task { _ = await workspace.findEarlierSavedWords() }
                } label: {
                    Label(workspace.isFindingEarlierSavedWords ? "Looking earlier…" : "Find earlier words", systemImage: "clock.arrow.circlepath")
                }.disabled(workspace.isFindingEarlierSavedWords)
            }
        }
        .buttonStyle(.borderless).font(.callout).foregroundStyle(.secondary)
        .frame(maxWidth: 780, alignment: .leading).padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func transcript(_ passages: ConversationPassages, live: [LiveConversationLine]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // The scroll target includes the top margin so returning to
                    // live also restores the document's true leading edge.
                    Color.clear.frame(height: 16).id("reading-top").accessibilityHidden(true)
                    ForEach(IndexedPassages(passages: passages), id: \.passage.id) { entry in
                        VStack(alignment: .leading, spacing: 0) {
                            if entry.previous.map({ !Calendar.current.isDate($0, inSameDayAs: entry.passage.startedAt) }) ?? true {
                                Text(entry.passage.startedAt, format: .dateTime.weekday(.wide).day().month(.wide).year())
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(Color.retraceSecondary)
                                    .accessibilityAddTraits(.isHeader)
                                    .padding(.top, entry.previous == nil ? 5 : 19).padding(.bottom, 7)
                            }
                            paragraph(entry.passage)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LiveContextTranscriptRowIdentity(rowID: entry.passage.id))
                        .id(entry.passage.id)
                        .onAppear { workspace.noteVisibleConversationPassage(entry.passage.id, visible: true) }
                        .onDisappear { workspace.noteVisibleConversationPassage(entry.passage.id, visible: false) }
                    }
                    if workspace.canLoadOlder && workspace.presentationReady {
                        LiveTranscriptButton("live-reading-end") {
                            pauseReading(live: live)
                            requestedOlder = true
                        } label: {
                            Text(workspace.isLoading ? "Loading earlier conversation…" : "Load earlier conversation")
                        }
                        .buttonStyle(.borderless).font(.callout).padding(.vertical, 14)
                        .task(id: requestedOlder) {
                            guard requestedOlder, active, !workspace.followingLive else { return }
                            await workspace.loadOlderIfNeeded()
                            if !Task.isCancelled { requestedOlder = false }
                        }
                    }
                }
                .modifier(LiveTranscriptScrollTargets())
                .frame(maxWidth: 780, alignment: .leading)
                .padding(.horizontal, 24).padding(.bottom, 15)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .modifier(LiveTranscriptScrollPosition(position: $position))
            .focusable(active)
            .background(LiveContextScrollInteractionObserver(isActive: { active },
                shouldInitiallyFollow: { active && workspace.followingLive },
                onReturnToNewest: {
                    if !workspace.followingLive && workspace.range != .custom { resumeLive() }
                },
                onScroll: {
                    pauseReading(live: live)
                    if workspace.canLoadOlder { requestedOlder = true }
                }))
            .onAppear {
                if !workspace.followingLive, let anchor = position ?? workspace.pinnedReadingID {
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

    private func pauseReading(live: [LiveConversationLine]) {
        guard workspace.followingLive else { return }
        pinnedLiveIDs = Set(live.map(\.id))
        workspace.pauseFollowing()
    }

    private func resumeLive() {
        requestedOlder = false
        pinnedLiveIDs = []
        position = nil
        returnToLive()
    }

    private func paragraph(_ passage: ConversationPassage) -> some View {
        let source = LiveSourcePresentation.name(passage.source)
        let speaker = passage.speaker ?? source
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 9) {
                Text(speaker).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(passage.startedAt, format: .dateTime.hour().minute())
                    .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                if passage.isRecordingExcerpt {
                    Text("Partial transcript")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("These words cover part of the saved recording.")
                }
                Spacer(minLength: 4)
                rowActions(passage).foregroundStyle(.secondary)
            }
            .frame(minHeight: 23)
            if passage.isLive {
                LiveDraftWords(text: passage.text, sourceName: speaker, traceID: passage.traceID, onPaint: model.painted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(passage.text)
                    .font(.system(size: 16)).lineSpacing(3).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let original = passage.originalRecordingWording {
                DisclosureGroup("Original wording") {
                    Text(original).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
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
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
    }
}

/// Preserve each passage's own list identity and consult its neighbour for a
/// dateline without copying or enumerating the complete saved archive on a partial.
private struct IndexedPassages: RandomAccessCollection {
    struct Entry {
        let passage: ConversationPassage
        let previous: Date?
    }
    let passages: ConversationPassages
    var startIndex: Int { passages.startIndex }
    var endIndex: Int { passages.endIndex }
    subscript(index: Int) -> Entry {
        Entry(passage: passages[index], previous: index == startIndex ? nil : passages[index - 1].startedAt)
    }
}
