import App
import AppKit
import Database
import Shared
import SwiftUI

/// Local saved evidence only. Appearing starts bounded readers, never a model,
/// transcription request, remote client or playback.
struct LiveContextWorkspaceView: View {
    private var privacyCoordinator: AppCoordinator?
    let isActive: Bool
    let isRecording: Bool
    private let validateScreenReference: @Sendable (ScreenEvidenceRef) async -> Bool
    private let openEvidence: @MainActor (EvidenceRef) -> Void
    private let openMarker: @MainActor (TimelineMarker) async throws -> Void
    private let openVoiceMarkerSettings: @MainActor () -> Void
    private let contextService: @Sendable () async throws -> LiveContextSearchService
    @StateObject private var model: LiveContextWorkspaceModel
    @StateObject private var evidence: EvidenceViewModel
    @StateObject private var playback: TranscriptAudioPlayback
    @StateObject private var markers: TimelineMarkersViewModel
    @StateObject private var voice: VoiceMarkerStatusModel
    @StateObject private var search: LiveContextSearchModel
    @StateObject private var companion: CompanionWorkspaceModel
    @State private var presenter = DashboardScreenshotEvidencePresenter()
    @State private var completedScreen: ScreenshotEvidenceSelection?
    @State private var compactPane = "Transcript"
    @State private var screenPane = "Screenshot"
    @State private var splitRatio: CGFloat = 0.6
    @State private var dragStartRatio: CGFloat?
    @State private var visibleTranscriptID: String?
    @State private var expandedWaitingRuns: Set<String> = []
    @State private var requestedOlderRecordings = false
    @State private var selectedRange: LiveContextRange = .history
    @State private var showingSearchDates = false
    @State private var customFrom = Date().addingTimeInterval(-1_800)
    @State private var customTo = Date()
    @State private var searchText = ""
    @State private var copyPreview: String?
    @State private var copyQuestion = ""
    @State private var copyRows: [AudioTranscription] = []
    @State private var copyScreen: ScreenEvidenceSnapshot?
    @State private var copyReferences: [LiveContextReference] = []
    @State private var copyInterval: DateInterval?
    @State private var copyPartial = false
    @State private var copyBudgetNotice: String?
    @State private var searchAudio: AudioTranscription?
    @State private var actionMessage: String?
    @State private var actionTask: Task<Void, Never>?
    @State private var actionID: UUID?
    @State private var showingMarkers = false
    @State private var showingPreparation = false
    @State private var showingDetails = false
    @State private var wantsSearchFocus = false
    @FocusState private var searchFocused: Bool

    init(coordinator: AppCoordinator, isActive: Bool, isRecording: Bool, initialInterval: DateInterval? = nil) {
        self.privacyCoordinator = coordinator
        self.isActive = isActive
        self.isRecording = isRecording
        contextService = { try await coordinator.liveContextSearch() }
        _search = StateObject(wrappedValue: LiveContextSearchModel(service: { try await coordinator.liveContextSearch() },
            rangePresentations: { try await coordinator.contextRanges() }))
        _companion = StateObject(wrappedValue: CompanionWorkspaceModel(service: { try await coordinator.companion() },
            playbackService: { try await coordinator.companionTurnPlayback() },
            privacyFence: { try coordinator.audioPresentationFence() },
            readLocalWording: { try await coordinator.localWordingReview(for: $0) },
            writeLocalWording: { try await coordinator.changeLocalWording($0, editorFence: $1) }))
        validateScreenReference = { reference in
            guard let service = try? await coordinator.progressiveRecall(),
                  let retained = await service.retainedScreen(reference, for: .localUser) else { return false }
            return retained.ref == reference && !Task.isCancelled
        }
        openEvidence = { reference in
            Task { await TimelineWindowController.shared.openEvidence(reference, coordinator: coordinator) }
        }
        openMarker = { marker in
            try await MarkerContextWindowController.shared.open(markerID: marker.id, expectedRevision: marker.revision, coordinator: coordinator)
        }
        openVoiceMarkerSettings = { DashboardWindowController.shared.showVoiceMarkerSettings() }
        let workspace = LiveContextWorkspaceModel(coordinator: coordinator)
        if let initialInterval {
            workspace.configure(range: .custom, from: initialInterval.start, to: initialInterval.end, query: "")
            _showingDetails = State(initialValue: true)
            _selectedRange = State(initialValue: .custom)
            _customFrom = State(initialValue: initialInterval.start)
            _customTo = State(initialValue: initialInterval.end)
        }
        _model = StateObject(wrappedValue: workspace)
        _markers = StateObject(wrappedValue: TimelineMarkersViewModel(service: { try await coordinator.timelineMarkers() }))
        _voice = StateObject(wrappedValue: VoiceMarkerStatusModel(coordinator: coordinator))
        _evidence = StateObject(wrappedValue: EvidenceViewModel(client: .live(service: {
            try await coordinator.progressiveRecall()
        })))
        _playback = StateObject(wrappedValue: TranscriptAudioPlayback(coordinator: coordinator, surface: .live))
    }

    /// Native authored fixtures inject the same production view and owners
    /// without initializing devices or opening the installed recording store.
    init(model: LiveContextWorkspaceModel, evidence: EvidenceViewModel, playback: TranscriptAudioPlayback,
         isActive: Bool, isRecording: Bool,
         validateScreen: @escaping @Sendable (ScreenEvidenceRef) async -> Bool,
         openEvidence: @escaping @MainActor (EvidenceRef) -> Void,
         markers: TimelineMarkersViewModel? = nil, voice: VoiceMarkerStatusModel? = nil,
         companion: CompanionWorkspaceModel? = nil,
         search: LiveContextSearchModel? = nil,
         openVoiceMarkerSettings: @escaping @MainActor () -> Void = { DashboardWindowController.shared.showVoiceMarkerSettings() }) {
        self.isActive = isActive
        self.isRecording = isRecording
        self.validateScreenReference = validateScreen
        self.openEvidence = openEvidence
        self.openMarker = { _ in throw ContextStoreError.notInitialized }
        self.openVoiceMarkerSettings = openVoiceMarkerSettings
        contextService = { throw ContextStoreError.notInitialized }
        _search = StateObject(wrappedValue: search ?? LiveContextSearchModel(service: { throw ContextStoreError.notInitialized },
            rangePresentations: { throw ContextStoreError.notInitialized }))
        _companion = StateObject(wrappedValue: companion ?? CompanionWorkspaceModel(service: { throw ContextStoreError.notInitialized }))
        _model = StateObject(wrappedValue: model)
        _evidence = StateObject(wrappedValue: evidence)
        _playback = StateObject(wrappedValue: playback)
        _markers = StateObject(wrappedValue: markers ?? TimelineMarkersViewModel(service: { throw ContextStoreError.notInitialized }))
        _voice = StateObject(wrappedValue: voice ?? VoiceMarkerStatusModel(readStatus: { VoiceMarkerStatus() }))
    }

    private var canPresentEvidence: Bool { isActive && model.presentationReady }
    private var needsTurnPlaybackStatus: Bool {
        isActive && (companion.playingTurn != nil || companion.loadingTurn != nil)
    }

    private var displayedWorkspace: some View {
        Group {
            if showingDetails {
                VStack(spacing: 8) {
                    HStack {
                        LiveTranscriptButton("live-back-to-conversation") { closeDetails() } label: {
                            Label("Back to conversation", systemImage: "chevron.left")
                        }.buttonStyle(.borderless)
                        Spacer()
                        if isActive && model.range != .custom {
                            LiveConversationSettings(model: model.conversation, recording: isRecording)
                        }
                    }.padding(.horizontal, 12)
                    savedWorkspace
                }
            } else {
                LiveConversationView(workspace: model, model: model.conversation,
                    recording: isRecording, active: isActive,
                    returnToLive: returnToLive, openDetails: { showingPreparation = true; showDetails() },
                    headerActions: { readingToolbar }, feedback: { readingFeedback },
                    rowActions: { readingActions(for: $0) })
            }
        }
    }

    private var observedWorkspace: some View {
        displayedWorkspace
        .onAppear { model.conversation.setActive(isActive && model.range != .custom) }
        .onChange(of: model.range) { range in model.conversation.setActive(isActive && range != .custom) }
        .task(id: "\(isActive):\(model.requestRevision)") {
            model.setIncludesScreens(showingDetails)
            model.setActive(isActive)
            guard isActive else { return }
            while !Task.isCancelled {
                await model.refresh()
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
        .task(id: showingPreparation && isActive) {
            guard showingPreparation && isActive else { return }
            while !Task.isCancelled {
                await model.refreshPreparationStatus()
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .retraceAudioPrivacyChanged)) { _ in
            LiveCaptionsPanel.shared.close()
            stopPresentation()
            model.resetForAudioPrivacy()
        }
        .onReceive(NotificationCenter.default.publisher(for: .retraceAudioTextCommitted)) { _ in model.audioTextCommitted() }
        .task(id: evidenceRequest) { await showSelectedScreen() }
        .task(id: isActive && showingDetails) {
            guard isActive && showingDetails else { return }
            while !Task.isCancelled {
                await companion.refreshStatus()
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
        .task(id: needsTurnPlaybackStatus) {
            guard needsTurnPlaybackStatus else { return }
            while !Task.isCancelled {
                await companion.refreshPlayback()
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            }
        }
        .task(id: isActive) {
            guard isActive else { return }
            while !Task.isCancelled {
                await voice.refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .task(id: playback.state.request) {
            guard let request = playback.state.request else { return }
            // The review may have just published a new row absent from this page.
            // Its original is independently verified by the player's registered read.
            if let review = companion.localWordingReview, TranscriptAudioRequest(transcription: review.recording) == request { return }
            while isActive && !Task.isCancelled {
                guard let row = (model.transcripts + [searchAudio].compactMap { $0 }).first(where: { $0.id == request.id }),
                      await model.validateForAction([row]) else {
                    if !Task.isCancelled { playback.stop(reason: .selectionChanged) }
                    return
                }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
    }

    var body: some View {
        observedWorkspace
        .onChange(of: isActive) { active in
            model.setActive(active)
            model.conversation.setActive(active && model.range != .custom)
            if !active { stopPresentation() }
        }
        .onChange(of: model.presentationReady) { ready in
            if !ready { stopPresentation(resetSearch: false) }
        }
        .onChange(of: search.revision) { _ in
            dismissCopyPreview()
            searchAudio = nil
            playback.stop(reason: .selectionChanged)
            companion.editorSourceChanged()
        }
        .onChange(of: model.transcriptRevision) { _ in
            if !expandedWaitingRuns.isEmpty {
                expandedWaitingRuns.formIntersection(model.transcriptFeed.rows.compactMap { row in
                    if case .waiting(let run) = row { return run.id }
                    return nil
                })
            }
        }
        .onChange(of: model.sourceInvalidationRevision) { _ in
            dismissCopyPreview(); playback.stop(reason: .selectionChanged); companion.editorSourceChanged()
            presenter.close(model: evidence); completedScreen = nil
        }
        .onChange(of: companion.localWordingRevision) { _ in model.audioTextCommitted() }
        .onReceive(NotificationCenter.default.publisher(for: .dataSourceDidChange)) { _ in
            stopPresentation()
            model.sourceChanged()
        }
        .onDisappear {
            model.setActive(false)
            model.conversation.setActive(false)
            stopPresentation()
        }
        .sheet(isPresented: Binding(get: { copyPreview != nil }, set: { if !$0 { dismissCopyPreview() } })) {
            copyPreviewSheet
        }
        .sheet(isPresented: Binding(get: { companion.presentsEditor }, set: { if !$0 { companion.hide() } })) {
            CompanionSpeakerView(model: companion, playback: playback, dismiss: companion.hide)
                .id(companion.editorSessionID)
        }
    }

    private var readingToolbar: some View {
        HStack(spacing: 9) {
            if let privacyCoordinator { AudioPrivacyReviewButton(coordinator: privacyCoordinator) }
            LiveTranscriptButton("live-find") { showDetails(focusSearch: true) } label: {
                Label("Find", systemImage: "magnifyingglass")
            }
            .help("Find words, screens and markers in recorded history")
            LiveTranscriptButton("live-mark") { markers.markNow() } label: {
                Label("Mark", systemImage: "bookmark")
            }
            .disabled(!canPresentEvidence || markers.isSaving)
            .help("Mark this moment on the timeline")
            LiveTranscriptButton("live-details") { showDetails() } label: {
                Label("Details", systemImage: "sidebar.right")
            }
            .help("Open recordings, screens, captions and transcription settings")
        }
        .font(.callout).controlSize(.regular)
    }

    @ViewBuilder private var readingFeedback: some View {
        if canPresentEvidence {
            if let message = actionMessage ?? companion.playbackMessage ?? playback.state.message ??
                (companion.editingScope == nil ? companion.message : nil) {
                Text(message).foregroundStyle(Color.retraceWarning)
            }
            if let savedMarker = voice.acknowledgedMarker, let acknowledgedAt = voice.status?.lastAcknowledgedAt,
               (0..<20).contains(Date().timeIntervalSince(acknowledgedAt)) {
                HStack {
                    Label("Marked · \(savedMarker.title)", systemImage: "bookmark.fill")
                    Button("Undo") { markers.delete(savedMarker) }.disabled(markers.isSaving)
                }
            } else if let message = markers.message {
                HStack {
                    Label(message, systemImage: "bookmark")
                    if markers.undoMarker != nil {
                        Button("Undo") { markers.undo() }.disabled(markers.isSaving)
                    }
                }
            }
        }
    }

    private func showDetails(focusSearch: Bool = false) {
        searchFocused = false
        wantsSearchFocus = focusSearch
        model.setIncludesScreens(true)
        showingDetails = true
    }

    private func closeDetails() {
        searchFocused = false
        wantsSearchFocus = false
        showingPreparation = false
        stopPresentation()
        model.setIncludesScreens(false)
        showingDetails = false
    }

    private func returnToLive() {
        playback.stop(reason: .selectionChanged)
        companion.hide()
        presenter.close(model: evidence)
        selectedRange = .history
        searchText = ""
        requestedOlderRecordings = false
        expandedWaitingRuns.removeAll()
        model.returnToLive()
    }

    @ViewBuilder private func readingActions(for passage: ConversationPassage) -> some View {
        switch passage.actionItem {
        case .recording(let recording):
            recordingPlaybackAction(recording, id: "live-play-\(passage.id)")
            passageAction("live-screens-\(passage.id)", "Show screens at this time", "rectangle.on.rectangle") {
                selectRecording(recording, showScreens: true)
            }
            recordingReviewMenu(recording)
        case .turn(let turn):
            let active = companion.playingTurn == turn.reference || companion.loadingTurn == turn.reference
            passageAction("live-play-\(passage.id)", active ? "Stop playback" : "Play this speaker",
                          active ? "stop.fill" : "play.fill") { togglePlayback(turn) }
            if let recording = passage.retainedExcerpt {
                recordingPlaybackAction(recording, id: "live-play-original-\(passage.id)")
            }
            Menu {
                Button("Show screens at this time") { selectTurn(turn, showScreen: true) }
                Button("Edit words or speaker") { editSpeaker(turn.presentation) }
                if let recording = passage.retainedExcerpt, CompanionWorkspaceModel.canReviewWording(recording) {
                    recordingReviewAction(recording)
                }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions for this speaker turn")
        case .original(let original):
            if let recording = passage.retainedExcerpt {
                recordingPlaybackAction(recording, id: "live-play-original-\(passage.id)")
                recordingReviewMenu(recording)
            }
            passageAction("live-speaker-\(passage.id)", "Review speakers in this recording", "person.crop.circle") {
                editSpeaker(original.presentation)
            }
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder private func recordingPlaybackAction(_ recording: AudioTranscription, id: String) -> some View {
        let request = TranscriptAudioRequest(transcription: recording)
        let active = playback.state.request == request && [.playing, .loading].contains(playback.state.phase)
        if request.hasAudioPath {
            let playTitle = request.requiresVerifiedExcerpt ? "Play full recording" : "Play recording"
            passageAction(id, active ? "Pause recording" : playTitle,
                          active ? "pause.fill" : "play.fill") { togglePlayback(recording) }
        }
    }

    private func recordingReviewAction(_ recording: AudioTranscription) -> some View {
        Button("Review wording") { openSpeakerEditor(.recording(recording)) }
    }

    @ViewBuilder private func recordingReviewMenu(_ recording: AudioTranscription) -> some View {
        if CompanionWorkspaceModel.canReviewWording(recording) {
            Menu {
                recordingReviewAction(recording)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions for this recording")
                .help("Review wordings for the saved draft")
                .accessibilityIdentifier("live-recording-actions-\(recording.id)")
        }
    }

    private func passageAction(_ id: String, _ title: String, _ symbol: String,
                               action: @escaping () -> Void) -> some View {
        LiveTranscriptButton(id, action: action) {
            Image(systemName: symbol).font(.caption)
                .frame(width: 25, height: 23).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).help(title)
    }

    private var savedWorkspace: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 12) {
                controls
                statusStrip
                if let marker = voice.acknowledgedMarker {
                    HStack(spacing: 8) {
                        Image(systemName: "bookmark.fill").foregroundStyle(Color.retraceAccent)
                        Text("Voice marker saved: \(marker.title)")
                        Text(marker.spokenObservation?.status == .provisional ? "Provisional phrase" : "Confirmed phrase")
                            .foregroundStyle(.secondary)
                        if let date = voice.status?.lastAcknowledgedAt {
                            Text(date.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button("Undo") { markers.delete(marker) }.controlSize(.small).disabled(markers.isSaving)
                    }.font(.caption)
                }
                if let message = actionMessage ?? (companion.editingScope == nil ? companion.message : nil) {
                    Text(message).font(.caption).foregroundStyle(Color.retraceWarning)
                }
                if let message = markers.message {
                    HStack {
                        Label(message, systemImage: "bookmark").font(.caption).foregroundStyle(.secondary)
                        if markers.undoMarker != nil { Button("Undo") { markers.undo() }.controlSize(.small).disabled(markers.isSaving) }
                        Spacer(minLength: 0)
                    }
                }
                GeometryReader { geometry in
                    let split = DashboardLiveLayoutPolicy.contentMode(forWidth: geometry.size.width) == .split
                    let columns = DashboardLiveLayoutPolicy.columnWidths(forWidth: geometry.size.width, transcriptRatio: splitRatio)
                    let transcriptVisible = split || compactPane == "Transcript"
                    let screenVisible = split || compactPane == "Screen"
                    let layout = split ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(ZStackLayout(alignment: .topLeading))
                    VStack(spacing: 10) {
                        if !split {
                            Picker("Live pane", selection: $compactPane) {
                                Text("Transcript").tag("Transcript")
                                Text("Screen").tag("Screen")
                            }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Live pane")
                        }
                        // Preserve the transcript's structural identity while its
                        // layout and visibility change. Replacing this parent
                        // recreates its native scroll view at the first row.
                        layout {
                            leadingPane(isVisible: transcriptVisible)
                                .frame(width: split ? columns.transcript : geometry.size.width)
                                .opacity(transcriptVisible ? 1 : 0)
                                .allowsHitTesting(transcriptVisible)
                                .disabled(!transcriptVisible)
                                .accessibilityElement(children: transcriptVisible ? .contain : .ignore)
                                .accessibilityHidden(!transcriptVisible)
                            divider(availableWidth: geometry.size.width)
                                .frame(width: split ? DashboardLiveLayoutPolicy.columnSpacing : 0)
                                .opacity(split ? 1 : 0)
                                .allowsHitTesting(split)
                                .disabled(!split)
                                .accessibilityHidden(!split)
                            ZStack {
                                // Text expansion owns appearance-scoped work;
                                // hiding Screen must continue to cancel it.
                                if screenVisible { screenContextPane }
                            }
                            .frame(width: split ? columns.context : geometry.size.width)
                            .frame(maxHeight: .infinity)
                            .allowsHitTesting(screenVisible)
                            .disabled(!screenVisible)
                            .accessibilityElement(children: screenVisible ? .contain : .ignore)
                            .accessibilityHidden(!screenVisible)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.07), lineWidth: 1))
            // Retain the native scroll view and its viewport while an inactive destination
            // or a resumed source check temporarily makes this evidence unavailable.
            .opacity(canPresentEvidence ? 1 : 0)
            .animation(nil, value: canPresentEvidence)
            .allowsHitTesting(canPresentEvidence)
            .disabled(!canPresentEvidence)
            // Native List children can remain exported by AppKit while a
            // transparent SwiftUI container is hidden. Withhold its children
            // as well until the retained records pass canonical validation.
            .accessibilityElement(children: canPresentEvidence ? .contain : .ignore)
            .accessibilityHidden(!canPresentEvidence)

            if isActive && !model.presentationReady {
                VStack(spacing: 10) {
                    if model.isLoading { ProgressView().controlSize(.small) }
                    Text("Checking retained context…").font(.callout)
                    if let message = model.audioError {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Retry") { Task { await model.refresh() } }
                        .disabled(model.isLoading)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search recorded context", text: $searchText)
                        .textFieldStyle(.plain).focused($searchFocused).onSubmit { applyScope() }
                        .onAppear {
                            if wantsSearchFocus { searchFocused = true; wantsSearchFocus = false }
                        }
                    if !searchText.isEmpty {
                        Button { searchText = ""; applyScope() } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help("Clear search")
                    }
                }
                .padding(.horizontal, 9).frame(height: 29)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                .help("Press Return to search saved transcripts, OCR, apps, windows, notes, markers and available speaker labels.")
                Button { showingSearchDates.toggle() } label: { Image(systemName: "calendar") }
                    .help("Filter search by date").accessibilityLabel("Filter search by date")
                Button(action: prepareCopyPreview) { Label("Copy context", systemImage: "doc.on.doc") }
                    .disabled(!hasCopyEvidence || model.interval == nil || actionTask != nil)
                Button { markers.markNow() } label: { Label("Mark now", systemImage: "bookmark.fill") }
                    .disabled(markers.isSaving).help("Save a marker at the current time")
                Button { showingMarkers.toggle() } label: { Image(systemName: "list.bullet") }
                    .help("Marked moments").accessibilityLabel("Marked moments")
                    .popover(isPresented: $showingMarkers) { TimelineMarkersPanel(model: markers, openMarker: openMarker) }
            }
            if showingSearchDates {
                HStack {
                    Text("Search dates").font(.caption).foregroundStyle(.secondary)
                    Picker("Search dates", selection: $selectedRange) {
                        ForEach(LiveContextRange.allCases) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().frame(width: 158)
                    if selectedRange == .custom {
                        DatePicker("From", selection: $customFrom, displayedComponents: [.date, .hourAndMinute])
                        DatePicker("To", selection: $customTo, displayedComponents: [.date, .hourAndMinute])
                    }
                    Button("Search", action: applyScope).disabled(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.controlSize(.small)
            }
        }
    }

    private var hasCopyEvidence: Bool {
        if search.isSearching { return !search.selectedIDs.isEmpty }
        if !model.transcripts.isEmpty || !model.speakers.isEmpty || model.selectedTurn != nil { return true }
        if model.selectedScreen != nil, completedScreen == model.selectedScreenID,
           case .screen = evidence.resolution { return true }
        return false
    }

    private var statusStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                recordingStatus
                speakerStatus
                Spacer(minLength: 0)
                Label(companion.title, systemImage: "network")
                voiceSettingsAction
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) { recordingStatus; Spacer(minLength: 0); speakerStatus }
                voiceSettingsAction
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .help("Saved first-pass transcripts stay local and remain readable when companion enrichment is unavailable.")
    }

    private var voiceSettingsAction: some View {
        Button(action: openVoiceMarkerSettings) {
            Label("Voice markers · \(voice.title)", systemImage: "waveform")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voice markers settings")
        .help("Open voice marker rules in Settings → Audio. " + voice.detail)
    }

    private var speakerStatus: some View {
        Button {
            if let interval = model.interval { openSpeakerEditor(.history(interval)) }
        } label: {
            Label("Edit transcript or speakers", systemImage: "pencil")
        }.buttonStyle(.plain).disabled(!canPresentEvidence || model.interval == nil)
            .help("Review suggested wording and correct words or names for a specific recording")
    }

    private var recordingStatus: some View {
        Label(isRecording ? "Recording" : "Recording paused", systemImage: isRecording ? "record.circle" : "pause.circle")
            .foregroundStyle(isRecording ? Color.retraceDanger : Color.secondary)
    }

    private func divider(availableWidth: CGFloat) -> some View {
        Rectangle().fill(Color.clear)
            .overlay(Capsule().fill(Color.secondary.opacity(0.35)).frame(width: 3, height: 34))
            .frame(width: DashboardLiveLayoutPolicy.columnSpacing)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                if dragStartRatio == nil { dragStartRatio = splitRatio }
                let usable = max(availableWidth - DashboardLiveLayoutPolicy.columnSpacing, 1)
                splitRatio = DashboardLiveLayoutPolicy.boundedRatio((dragStartRatio ?? 0.6) + value.translation.width / usable)
            }.onEnded { _ in dragStartRatio = nil })
            .accessibilityLabel("Resize transcript and screen panes")
            .accessibilityAdjustableAction { direction in
                splitRatio = DashboardLiveLayoutPolicy.boundedRatio(splitRatio + (direction == .increment ? 0.05 : -0.05))
            }
    }

    @ViewBuilder private func leadingPane(isVisible: Bool) -> some View {
        if search.isSearching { searchPane } else { transcriptPane(isVisible: isVisible) }
    }

    private var searchPane: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Interval results", systemImage: "magnifyingglass").font(.headline)
                if search.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Return to live") { closeDetails(); returnToLive() }
                    .controlSize(.small)
            }
            Text("Select evidence to include in Copy context. Results load in bounded pages from each source.")
                .font(.caption).foregroundStyle(.secondary)
            if let message = search.message { Text(message).font(.caption).foregroundStyle(Color.retraceWarning) }
            DisclosureGroup("Search coverage") {
                ForEach(Array(search.coverage.enumerated()), id: \.offset) { _, status in
                    Text("\(status.source): \(status.hasMore ? "more pages available" : "page complete")\(status.notice.map { " · " + $0 } ?? "")")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }.font(.caption)
            List {
                if let searchAudio { transcriptRow(searchAudio).listRowSeparator(.hidden) }
                ForEach(search.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top) {
                            Toggle("Include \(item.title)", isOn: Binding(get: { search.selectedIDs.contains(item.id) }, set: {
                                if $0 { search.selectedIDs.insert(item.id) } else { search.selectedIDs.remove(item.id) }
                            })).labelsHidden().toggleStyle(.checkbox)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.callout.weight(.medium))
                                Text("\(item.kind) · \(item.timestamp.formatted(date: .abbreviated, time: .standard))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if searchResultCanOpen(item) {
                                Button("Open") { openSearchResult(item) }.controlSize(.small).disabled(actionTask != nil)
                            }
                        }
                        Text(item.text).font(.callout).lineLimit(7).textSelection(.enabled)
                    }.padding(.vertical, 6).listRowBackground(Color.clear)
                }
                if search.canLoadMore { Button("Load more results") { search.loadMore() }.disabled(search.isLoading) }
                if search.items.isEmpty && !search.isLoading {
                    Text("No matches in the completed sources. Check Search coverage for unavailable or incomplete sources.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
        }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
    }

    private func searchResultCanOpen(_ item: LiveContextSearchItem) -> Bool {
        switch item.reference { case .transcript, .screen, .metadata, .marker, .range, .speaker: true; default: false }
    }

    private func openSearchResult(_ item: LiveContextSearchItem) {
        let token = search.revision
        performAction {
            do {
                let service = try await contextService()
                try await service.validate(item.reference)
                guard !Task.isCancelled, token == search.revision else { return }
                switch item.reference {
                case .transcript(let reference):
                    let row = try await service.resolveTranscript(reference)
                    guard !Task.isCancelled, token == search.revision else { return }
                    playback.stop(reason: .selectionChanged)
                    companion.hide()
                    searchAudio = row; model.selectAudio(row)
                case .screen(let reference): openEvidence(.screen(reference))
                case .metadata(let record):
                    let reference = try await service.screenReference(for: record)
                    guard !Task.isCancelled, token == search.revision else { return }
                    openEvidence(.screen(reference))
                case .marker(let marker), .range(let marker, _): try await openMarker(marker)
                case .speaker(let presentation):
                    openSpeakerEditor(.job(presentation.jobID, search.interval))
                default: break
                }
            } catch { if !Task.isCancelled { actionMessage = "This result changed or its exact evidence is unavailable. Run the search again." } }
        }
    }

    private func transcriptPane(isVisible: Bool) -> some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Transcript", systemImage: "text.alignleft").font(.headline)
                    Spacer()
                    if model.followingLive {
                        Label("Following live", systemImage: "arrow.up.to.line")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        LiveTranscriptButton("live-return-to-live") {
                            returnToLive()
                        } label: {
                            Label(model.hasNewerContent ? "New content · Return to live" : "Return to live", systemImage: "arrow.up")
                        }.controlSize(.small).accessibilityIdentifier("live-return-to-live")
                    }
                }
                if let target = model.transcriptFeed.latestSavedWords {
                    let stage = target.isProvisional ? "Draft" : target.stage == .resolved ? "Reviewed" : "Refined"
                    LiveTranscriptButton("live-latest-saved-words") {
                        guard isVisible, canPresentEvidence else { return }
                        model.pauseFollowing()
                        proxy.scrollTo(target.id, anchor: .top)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Label("Latest saved words", systemImage: "arrow.down.to.line")
                                .fontWeight(.semibold)
                            Text("\(Self.recordingDate(target.recordingTime)) · \(stage)")
                        }.font(.caption)
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.retraceAccent)
                    .accessibilityIdentifier("live-latest-saved-words")
                    .accessibilityHint("Jumps to the newest recording with saved words in this list. Earlier recordings can still be waiting.")
                    .help("Jump to the newest saved words in the loaded recordings. The time is when they were recorded.")
                } else if !model.transcriptItems.isEmpty || model.canLoadOlder {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(model.canLoadOlder || transcriptCoverageIncomplete
                             ? "No saved words in the recordings checked"
                             : "No saved words in this interval")
                            .foregroundStyle(.secondary)
                        if model.canFindEarlierSavedWords || model.isFindingEarlierSavedWords {
                            Button {
                                guard isVisible, canPresentEvidence else { return }
                                model.pauseFollowing()
                                performAction {
                                    guard let target = await model.findEarlierSavedWords(), !Task.isCancelled,
                                          canPresentEvidence, model.transcriptFeed.latestSavedWords?.id == target.id else { return }
                                    // The newly loaded rows must participate in layout before scrolling.
                                    await Task.yield()
                                    if !Task.isCancelled && canPresentEvidence { proxy.scrollTo(target.id, anchor: .top) }
                                }
                            } label: {
                                Label(model.isFindingEarlierSavedWords ? "Checking earlier recordings…" : "Find earlier words", systemImage: "arrow.down")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("live-find-earlier-words")
                            .disabled(model.isFindingEarlierSavedWords)
                            .help("Check the next few pages of older recordings for saved words")
                        }
                    }
                    .font(.caption)
                }
                preparationDetails(isVisible: isVisible)
                if let message = model.audioError {
                    HStack { Text(message); Button("Retry") { Task { await model.refresh() } } }
                        .font(.caption).foregroundStyle(Color.retraceWarning)
                }
                if let notice = model.audioScanNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                if let message = model.speakerError { Text(message).font(.caption).foregroundStyle(Color.retraceWarning) }
                if let message = companion.playbackMessage { Text(message).font(.caption).foregroundStyle(Color.retraceWarning) }
                transcriptList(isVisible: isVisible)
                    .onChange(of: model.followingLive) { following in
                        if following && isVisible && canPresentEvidence { proxy.scrollTo("transcript-top", anchor: .top) }
                    }
                    .onChange(of: isVisible) { visible in
                        if !visible { requestedOlderRecordings = false }
                        if visible && canPresentEvidence && model.followingLive { proxy.scrollTo("transcript-top", anchor: .top) }
                    }
                    .onChange(of: model.presentationReady) { ready in
                        if isVisible && isActive && ready && model.followingLive { proxy.scrollTo("transcript-top", anchor: .top) }
                    }
                    .onChange(of: model.transcriptRevision) { _ in
                        if isVisible && canPresentEvidence && model.followingLive { proxy.scrollTo("transcript-top", anchor: .top) }
                    }
                    .overlay {
                        if model.transcriptItems.isEmpty && !model.isLoading && !model.canLoadOlder {
                            Text(transcriptCoverageIncomplete ? "Recorded history could only be checked in part" : "No saved audio in this interval")
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                        }
                    }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
    }

    private func preparationDetails(isVisible: Bool) -> some View {
        DisclosureGroup("Preparation details", isExpanded: $showingPreparation) {
            VStack(alignment: .leading, spacing: 3) {
                if showingPreparation {
                    LiveConversationHealth(model: model.conversation)
                        .padding(.bottom, 6)
                    if isVisible && canPresentEvidence {
                        LocalCheckCounts(rows: model.transcripts, revision: model.transcriptRevision)
                            .padding(.bottom, 4)
                    }
                }
                if let refined = model.transcriptFeed.latestCompleted {
                    Text("Latest refined words in this view · \(Self.recordingDate(refined.recordingTime))")
                }
                if let preparation = model.preparationStatus {
                    Text("Whole library · \(preparation.pendingCountLowerBound)\(preparation.hasMorePending ? "+" : "") waiting for text · \(preparation.repairCountLowerBound)\(preparation.hasMoreRepair ? "+" : "") for further review")
                    if let oldest = preparation.oldestPendingAt {
                        Text("Oldest waiting · \(Self.recordingDate(oldest))")
                    }
                    Text("Queue checked \(preparation.observedAt.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                } else {
                    Text("Saved-text queue unavailable")
                }
                if let progress = companion.processing {
                    Text(progress.message)
                    if let notice = progress.repairNotice { Text(notice) }
                    Text(progress.worker == .thisMac ? "Quality worker on this Mac" : "Quality worker on the other Mac")
                    if let oldest = progress.oldestQueuedAt {
                        Text("Oldest quality job · \(Self.recordingDate(oldest))")
                    }
                }
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.font(.caption)
    }

    private var transcriptCoverageIncomplete: Bool {
        model.audioError != nil || model.speakerError != nil || model.audioScanIncomplete ||
            model.speakerCoverageIncomplete || model.turnsTruncated
    }

    private func transcriptList(isVisible: Bool) -> some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text("Newest first · scroll down for older recordings")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.bottom, 6).id("transcript-top")
                ForEach(model.transcriptFeed.rows) { row in
                    switch row {
                    case .item(let item):
                        VStack(alignment: .leading, spacing: 4) {
                            if item.id == model.transcriptFeed.latestSavedWords?.id {
                                Label("Latest saved words", systemImage: "arrow.right")
                                    .font(.caption2.weight(.semibold)).foregroundStyle(Color.retraceAccent)
                                    .accessibilityIdentifier("live-latest-saved-words-row")
                            }
                            switch item {
                            case .recording(let recording): transcriptRow(recording)
                            case .turn(let turn): speakerTurnRow(turn)
                            case .original(let original): originalTranscriptRow(original)
                            }
                        }
                        .modifier(TranscriptListEntry(id: item.id))
                    case .waiting(let run):
                        waitingRunHeader(run)
                            .modifier(TranscriptListEntry(id: run.id))
                        if expandedWaitingRuns.contains(run.id) {
                            ForEach(run.recordings, id: \.id) { recording in
                                transcriptRow(recording)
                                    .padding(.leading, 16)
                                    .modifier(TranscriptListEntry(id: LiveTranscriptItem.recording(recording).id))
                            }
                        }
                    }
                }
                if model.canLoadOlder {
                    HStack(spacing: 8) {
                        if model.isLoading { ProgressView().controlSize(.small) }
                        Button("Load older recordings") { requestedOlderRecordings = true }
                            .buttonStyle(.borderless).font(.caption)
                    }
                    .frame(maxWidth: .infinity).padding(8)
                    .task(id: requestedOlderRecordings && isVisible && canPresentEvidence) {
                        guard requestedOlderRecordings, isVisible, canPresentEvidence else { return }
                        // A collapsed run can leave this footer in view across many
                        // pages. Read one bounded page per user scroll or click.
                        await model.loadOlderIfNeeded(near: model.transcriptFeed.rows.last?.lastItemID)
                        if !Task.isCancelled { requestedOlderRecordings = false }
                    }
                }
                if model.speakerCoverageIncomplete {
                    Text("Speaker labels were checked for part of this history.")
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
                }
                Color.clear.frame(height: 1).id("transcript-bottom")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(LiveTranscriptScrollTargets())
        }
        .modifier(LiveTranscriptScrollPosition(position: $visibleTranscriptID))
        .focusable(isVisible && canPresentEvidence)
        .background(LiveContextScrollInteractionObserver(
            isActive: { isVisible && canPresentEvidence },
            shouldInitiallyFollow: { isVisible && canPresentEvidence && model.followingLive && !model.transcriptItems.isEmpty },
            onScroll: {
                model.pauseFollowing()
                if model.canLoadOlder { requestedOlderRecordings = true }
            }))
    }

    private func waitingRunHeader(_ run: LiveTranscriptFeed.WaitingRun) -> some View {
        let count = run.recordings.count
        let expanded = expandedWaitingRuns.contains(run.id)
        let counts = run.isLikelySilent ? "Likely silence" : [
            run.waitingCount > 0 ? "\(run.waitingCount) waiting for words" : nil,
            run.reviewCount > 0 ? "\(run.reviewCount) for review" : nil
        ].compactMap { $0 }.joined(separator: " · ")
        let start = Self.recordingDate(run.startTime)
        let sameDay = Calendar.current.isDate(run.startTime, inSameDayAs: run.endTime)
        let end = run.endTime.formatted(date: sameDay ? .omitted : .abbreviated, time: .standard)
        let label = "\(count) saved \(count == 1 ? "recording" : "recordings")"
        return LiveTranscriptButton(run.id) {
            model.pauseFollowing()
            if expanded { expandedWaitingRuns.remove(run.id) }
            else { expandedWaitingRuns.insert(run.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold)).frame(width: 10)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(label) · \(counts)").font(.caption.weight(.medium))
                    Text("\(start) – \(end)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label), \(counts), \(start) to \(end)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier(run.isLikelySilent ? "live-likely-silence-recordings" : "live-waiting-recordings")
        .help(expanded ? "Collapse these recordings" : "Show each recording, its preparation state, audio and screens")
    }

    private static func recordingDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .standard)
    }

    private func transcriptRow(_ row: AudioTranscription) -> some View {
        let request = TranscriptAudioRequest(transcription: row)
        let selected = model.selectedAudioID == row.id
        let selectedAudio = playback.state.request == request
        let playing = selectedAudio && playback.state.phase == .playing
        let loading = selectedAudio && playback.state.phase == .loading
        let words = LiveTranscriptFeed.readableWords(row.text)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    selectRecording(row, showScreens: false)
                } label: {
                    Text(Self.recordingDate(row.startTime)).font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? Color.retraceAccent : Color.secondary)
                .help("Show recorded screens during this audio entry")
                Text(LiveSourcePresentation.name(row.source)).font(.caption.weight(.medium))
                Spacer(minLength: 0)
                if request.hasAudioPath {
                    Button { togglePlayback(row) } label: {
                        if loading { ProgressView().controlSize(.mini) }
                        else { Image(systemName: playing ? "pause.fill" : "play.fill") }
                    }
                    .buttonStyle(.borderless).frame(width: 22, height: 20)
                    .help(playing ? "Pause this recording" : "Play this exact saved recording")
                    .accessibilityLabel(playing ? "Pause recording" : "Play recording from \(Self.recordingDate(row.startTime))")
                }
                recordingReviewMenu(row)
                Button { selectRecording(row, showScreens: true) } label: { Image(systemName: "rectangle.on.rectangle") }
                    .buttonStyle(.borderless).frame(width: 22, height: 20)
                    .help("Show screens from this recording")
                    .accessibilityLabel("Screens for recording from \(Self.recordingDate(row.startTime))")
            }
            if let words {
                Text(words).font(.body).lineSpacing(2).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(Self.recordingState(row, hasWords: words != nil))
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            if selectedAudio, let message = playback.state.message {
                Text(message).font(.caption).foregroundStyle(Color.retraceWarning)
            }
        }
        .background(selected ? Color.retraceAccent.opacity(0.07) : Color.clear)
    }

    private static func recordingState(_ row: AudioTranscription, hasWords: Bool) -> String {
        if row.qualityFlags == AudioPreparationMetadata.verifiedBlank { return "Verified blank" }
        switch row.transcriptStatus {
        case "probable_silence": return "Likely silence"
        case "probable_junk": return "Recognition uncertain"
        case "language_uncertain": return "Language uncertain"
        case "decode_failed": return "Audio decoding failed"
        case "refinement_failed": return "Refinement failed"
        case "refinement_skipped": return "Further review skipped"
        default:
            if hasWords { return TranscriptPreparation.label(row) }
            switch LiveTranscriptFeed.WaitingReason.forRecording(row) {
            case .waiting: return "Waiting for words"
            case .review: return "Queued for review"
            case .likelySilent: return "Likely silence"
            case nil: return "No readable words"
            }
        }
    }

    private func selectRecording(_ row: AudioTranscription, showScreens: Bool) {
        guard canPresentEvidence else { return }
        actionTask?.cancel()
        playback.stop(reason: .selectionChanged)
        companion.hide()
        presenter.close(model: evidence)
        model.selectAudio(row)
        if showScreens { compactPane = "Screen"; showDetails() }
    }

    private func togglePlayback(_ row: AudioTranscription) {
        guard canPresentEvidence else { return }
        let request = TranscriptAudioRequest(transcription: row)
        model.pauseFollowing()
        let turnStop = companion.stopPlayback()
        if playback.state.request == request && [.playing, .loading].contains(playback.state.phase) {
            playback.toggle(request)
            return
        }
        performAction {
            await turnStop?.value
            guard !Task.isCancelled else { return }
            guard await model.validateForAction([row]) else {
                if !Task.isCancelled { actionMessage = "This recording changed or is no longer available. Refresh the interval." }
                return
            }
            guard canPresentEvidence, !Task.isCancelled else { return }
            playback.toggle(request)
        }
    }

    private func speakerTurnRow(_ item: LiveTranscriptTurn) -> some View {
        let selected = model.selectedTurn?.reference == item.reference
        let playing = companion.playingTurn == item.reference
        let loading = companion.loadingTurn == item.reference
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button { selectTurn(item, showScreen: false) } label: {
                    Text(Self.recordingDate(item.interval.start)).font(.caption)
                }.buttonStyle(.plain).foregroundStyle(selected ? Color.retraceAccent : Color.secondary)
                Text(item.displayLabel).font(.callout.weight(.semibold))
                    .help("Speaker label from this recording")
                Spacer(minLength: 0)
                Button("Edit transcript") { editSpeaker(item.presentation) }.buttonStyle(.borderless).font(.caption)
                    .help("Review this speaker’s name")
                Button { togglePlayback(item) } label: {
                    if loading { ProgressView().controlSize(.mini) }
                    else { Image(systemName: playing ? "stop.fill" : "play.fill") }
                }.buttonStyle(.borderless).frame(width: 22, height: 20)
                    .accessibilityLabel(playing ? "Stop turn playback" : "Play saved turn by \(item.displayLabel)")
                    .help("Play the saved audio for this speaker turn")
                Button { selectTurn(item, showScreen: true) } label: { Image(systemName: "rectangle.on.rectangle") }
                    .buttonStyle(.borderless).frame(width: 22, height: 20)
                    .accessibilityLabel("Screens for \(item.displayLabel) at \(Self.recordingDate(item.interval.start))")
                    .help("Show screens from this speaker turn")
            }
            Text(item.turn.text).font(.body).lineSpacing(2).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(LiveSourcePresentation.name(item.presentation.enhancement.captureTrack)) · \(item.statusText)")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .background(selected ? Color.retraceAccent.opacity(0.07) : Color.clear)
    }

    private func originalTranscriptRow(_ original: LiveTranscriptOriginal) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if original.hasDisplayedTurns {
                DisclosureGroup("Refined transcript · recording-level timing") {
                    Text(original.presentation.enhancement.enhancedText).textSelection(.enabled).font(.body)
                }
            } else {
                Text("Refined transcript · recording-level timing").font(.caption).foregroundStyle(.secondary)
                Text(original.presentation.enhancement.enhancedText).textSelection(.enabled).font(.body)
            }
            DisclosureGroup("Original first pass · \(Self.recordingDate(original.startedAt))") {
                Text(original.presentation.firstPassText).textSelection(.enabled).font(.body)
                Text("Saved wording from the first transcription pass.")
                    .font(.caption2).foregroundStyle(.secondary)
                if let recording = original.retainedExcerpt {
                    HStack(spacing: 5) {
                        recordingPlaybackAction(recording, id: "details-play-original-\(original.id)")
                        recordingReviewMenu(recording)
                    }
                }
            }
        }.font(.caption)
    }

    private func selectTurn(_ item: LiveTranscriptTurn, showScreen: Bool) {
        guard canPresentEvidence else { return }
        playback.stop(reason: .selectionChanged); companion.hide(); presenter.close(model: evidence)
        performAction {
            do {
                try await model.selectTurn(item.reference)
                guard !Task.isCancelled else { return }
                if showScreen { compactPane = "Screen"; showDetails() }
            } catch { if !Task.isCancelled { actionMessage = "This saved turn changed or is unavailable. Refresh the interval." } }
        }
    }

    private func togglePlayback(_ item: LiveTranscriptTurn) {
        guard canPresentEvidence else { return }
        if companion.playingTurn == item.reference || companion.loadingTurn == item.reference {
            companion.stopPlayback()
            return
        }
        model.pauseFollowing()
        playback.stop(reason: .selectionChanged)
        performAction {
            do {
                try await model.selectTurn(item.reference)
                guard canPresentEvidence, !Task.isCancelled else { return }
                companion.playTurn(item.reference)
            } catch {
                if !Task.isCancelled { actionMessage = "This saved turn changed or is unavailable. Refresh the interval." }
            }
        }
    }

    private func editSpeaker(_ presentation: CompanionSpeakerPresentation) {
        openSpeakerEditor(.job(presentation.jobID, model.interval))
    }

    private func openSpeakerEditor(_ scope: CompanionWorkspaceModel.EditScope) {
        guard canPresentEvidence else { return }
        model.pauseFollowing()
        actionTask?.cancel()
        actionMessage = nil
        playback.stop(reason: .selectionChanged)
        companion.open(scope)
    }

    private var screenContextPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Screen context", systemImage: "macwindow").font(.headline)
                Spacer()
                Picker("Screen details", selection: $screenPane) {
                    Text("Screenshot").tag("Screenshot")
                    Text("Text").tag("Text")
                }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Screen details").frame(width: 160)
            }
            if let interval = model.selectedInterval {
                Text("During \(interval.start.formatted(date: .abbreviated, time: .standard)) – \(interval.end.formatted(date: .omitted, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary)
                if model.selectedTurn != nil {
                    Text("Screen association uses the recording's approximate wall clock. Turn audio retains exact source-sample offsets.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Text("\(model.screens.count) recorded screens in this interval\(model.screensHaveMore ? " · more omitted" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.screenError {
                Text(error).font(.caption).foregroundStyle(Color.retraceWarning)
            }
            if !model.screens.isEmpty {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 6) {
                        ForEach(model.screens) { row in
                            Button {
                                guard model.selectedScreenID != row.id else { return }
                                actionTask?.cancel()
                                playback.stop(reason: .selectionChanged)
                                companion.hide()
                                presenter.close(model: evidence)
                                model.selectScreen(row)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.frame.timestamp, style: .time).font(.caption2)
                                    Text(row.frame.metadata.appName ?? row.frame.metadata.appBundleID ?? "Recorded screen")
                                        .font(.caption.weight(.medium)).lineLimit(1)
                                }
                                .frame(width: 112, alignment: .leading).padding(8)
                                .background(model.selectedScreenID == row.id ? Color.retraceAccent.opacity(0.13) : Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain)
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if model.screens.isEmpty && !model.isLoading {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.dashed").font(.title2)
                    Text("No recorded screen in this interval")
                    Text("No nearby screen has been substituted.").font(.caption)
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if screenPane == "Text" {
                if model.selectedScreen != nil && completedScreen == model.selectedScreenID {
                    ExactEvidenceView(model: evidence, showsImage: false, showsClose: false)
                } else {
                    Text("Select a retained screen to inspect its text.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScreenshotEvidencePreview(model: evidence, selection: model.selectedScreenID,
                    selectionAvailable: model.selectedScreen != nil, completedSelection: completedScreen,
                    retrySelection: { Task { await showSelectedScreen() } }, openTimeline: openEvidence)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
    }

    private var evidenceRequest: DashboardScreenshotEvidenceRequest {
        DashboardScreenshotEvidenceRequest(selection: showingDetails && canPresentEvidence ? model.selectedScreenID : nil,
            available: model.selectedScreen != nil, epoch: model.screenReadRevision)
    }

    private func showSelectedScreen() async {
        let request = evidenceRequest
        guard showingDetails, canPresentEvidence, let row = model.selectedScreen else {
            presenter.close(model: evidence); completedScreen = nil; return
        }
        await presenter.show(row, model: evidence)
        guard !Task.isCancelled, request == evidenceRequest else { return }
        completedScreen = row.id
    }

    private func applyScope() {
        guard canPresentEvidence else { return }
        stopPresentation()
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let interval = selectedRange.interval(now: Date(), from: customFrom, to: customTo) {
            model.pauseFollowing()
            search.submit(interval: interval, query: searchText)
        } else {
            actionMessage = "Choose a search start time before the end time."
        }
    }

    private func stopPresentation(resetSearch: Bool = true) {
        requestedOlderRecordings = false
        expandedWaitingRuns.removeAll()
        actionTask?.cancel()
        playback.stop(reason: .closed)
        presenter.close(model: evidence)
        completedScreen = nil
        copyPreview = nil
        copyRows = []
        copyScreen = nil
        copyReferences = []; copyInterval = nil
        copyBudgetNotice = nil
        if resetSearch { search.reset() }
        searchAudio = nil
        companion.hide()
        actionMessage = nil
        showingMarkers = false
        markers.hide()
    }

    private func prepareCopyPreview() {
        guard canPresentEvidence, let loadedInterval = model.interval else { return }
        model.pauseFollowing()
        let loadedStart = model.transcriptItems.map(\.startedAt).min() ?? model.screens.last?.frame.timestamp ?? loadedInterval.end.addingTimeInterval(-1_800)
        let loadedSelection = DateInterval(start: loadedStart, end: max(loadedStart.addingTimeInterval(0.001), loadedInterval.end))
        let interval = search.interval ?? model.selectedInterval ?? loadedSelection
        let snapshot: ScreenEvidenceSnapshot?
        if completedScreen == model.selectedScreenID, model.selectedScreen != nil,
           case .screen(let retained, _) = evidence.resolution { snapshot = retained }
        else { snapshot = nil }
        let rows = model.selectedAudio.map { [$0] } ?? Array(model.transcripts.prefix(LiveContextWorkspaceModel.maximumActionRecordings))
        let omittedRows = model.selectedAudio == nil ? model.transcripts.count - rows.count : 0
        let selection = model.selectedScreenID
        let revision = model.requestRevision
        let searchRevision = search.revision
        let selectedIDs = search.selectedIDs
        let selectedReferences = search.selectedReferences
        let selectedTurn = model.selectedTurn?.reference
        let speakers = model.speakers
        let partial = search.isSearching ? search.isPartial : model.selectedAudio == nil && selectedTurn == nil &&
            (omittedRows > 0 || model.nextCursor != nil || model.audioScanIncomplete || model.speakerCursor != nil || model.speakerCoverageIncomplete || model.turnsTruncated)
        let coverageNotices: [String]
        if search.isSearching {
            coverageNotices = search.coverage.compactMap { status in status.notice.map { "\(status.source): \($0)" } }
        } else {
            coverageNotices = model.selectedAudio == nil && selectedTurn == nil ?
                [model.audioScanNotice, omittedRows > 0 ? "\(omittedRows) older loaded recordings omitted from this bounded copy. Select a recording to include it." : nil].compactMap { $0 } : []
        }
        performAction {
            do {
                let service = try await contextService()
                var references = selectedReferences
                if !search.isSearching {
                    if let selectedTurn { references = [.speakerTurn(selectedTurn)] }
                    else {
                        let transcriptReferences = try await service.transcriptReferences(rows)
                        references = model.selectedAudio == nil ? speakers.map(LiveContextReference.speaker) + transcriptReferences : transcriptReferences
                    }
                    if let snapshot { references.insert(.screen(snapshot.ref), at: 0) }
                }
                let budget = LiveContextCopyBudget(references: references)
                let isPartial = partial || budget.omittedCount > 0
                let material = try await service.copy(references: budget.references, interval: interval, partial: isPartial)
                guard revision == model.requestRevision, selection == model.selectedScreenID,
                      searchRevision == search.revision, selectedIDs == search.selectedIDs, !Task.isCancelled else { return }
                copyRows = rows; copyScreen = snapshot; copyReferences = budget.references
                let notices = [budget.notice].compactMap { $0 } + coverageNotices
                copyBudgetNotice = notices.isEmpty ? nil : notices.joined(separator: "\n")
                copyInterval = interval; copyPartial = isPartial; copyQuestion = ""; copyPreview = material.text
            } catch {
                if !Task.isCancelled { actionMessage = "The selected context changed or became unavailable. Refresh it before copying." }
            }
        }
    }

    private func validateScreen(_ snapshot: ScreenEvidenceSnapshot?) async -> Bool {
        guard let snapshot else { return !Task.isCancelled }
        return await validateScreenReference(snapshot.ref) && !Task.isCancelled
    }

    private func performAction(_ operation: @escaping @MainActor () async -> Void) {
        guard canPresentEvidence else { return }
        let prior = actionTask
        prior?.cancel()
        let id = UUID()
        let revision = model.requestRevision
        actionID = id
        actionMessage = nil
        actionTask = Task { @MainActor in
            defer { if actionID == id { actionTask = nil; actionID = nil } }
            await prior?.value
            guard !Task.isCancelled, canPresentEvidence, revision == model.requestRevision else { return }
            await operation()
        }
    }

    private func dismissCopyPreview() {
        actionTask?.cancel()
        copyPreview = nil
        copyRows = []
        copyScreen = nil
        copyReferences = []; copyInterval = nil
        copyBudgetNotice = nil
    }

    private var copyPreviewSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Copy recorded context").font(.title2.weight(.semibold))
            Text("Review the exact text before copying it to the clipboard.")
                .font(.callout).foregroundStyle(.secondary)
            if let copyBudgetNotice {
                Text(copyBudgetNotice).font(.callout).foregroundStyle(Color.retraceWarning)
            }
            TextField("Question to include (optional)", text: $copyQuestion, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...3)
                .disabled(actionTask != nil)
            ScrollView {
                Text(copyPreview ?? "").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Spacer()
                Button("Cancel") { dismissCopyPreview() }.keyboardShortcut(.cancelAction)
                Button("Copy") {
                    guard let preview = copyPreview, let interval = copyInterval else { return }
                    let references = copyReferences
                    let question = copyQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
                    let notice = copyBudgetNotice
                    let revision = model.requestRevision
                    performAction {
                        do {
                            let service = try await contextService()
                            let material = try await service.copy(references: references, interval: interval, partial: copyPartial)
                            guard material.text == preview, revision == model.requestRevision,
                                  copyPreview == preview, !Task.isCancelled else { throw CompanionError.staleEvidence }
                            let final = question.isEmpty ? material : try await service.copy(references: references,
                                interval: interval, question: question, partial: copyPartial)
                            guard revision == model.requestRevision, copyPreview == preview, !Task.isCancelled else { throw CompanionError.staleEvidence }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(LiveContextCopyBudget.text(final.text, notice: notice), forType: .string)
                            dismissCopyPreview()
                        } catch {
                            if !Task.isCancelled {
                                self.copyPreview = nil
                                actionMessage = "Context changed while the preview was open. Review a fresh preview before copying."
                            }
                        }
                    }
                }.keyboardShortcut(.defaultAction).disabled(actionTask != nil)
            }
        }.padding(22).frame(width: 680, height: 520)
    }
}

/// Only Details needs comparison counts. Opening it uses the rows already
/// authorised for this view and leaves live updates and scrolling alone.
private struct LocalCheckCounts: View {
    let rows: [AudioTranscription]
    let revision: UInt64
    @State private var snapshot: (revision: UInt64, counts: TranscriptPreparation.LoadedChecks)?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let snapshot, snapshot.revision == revision, snapshot.counts.withWords > 0 {
                let checks = snapshot.counts
                Text("Local checks on loaded recordings with words")
                    .fontWeight(.medium)
                Text("\(checks.checked) of \(checks.withWords) checked again · \(checks.withContext) with context")
                    .accessibilityIdentifier("live-loaded-recording-checks")
                if checks.keptDraft > 0 {
                    Text("Original draft kept after checking · \(checks.keptDraft)")
                }
                if checks.awaitingContext > 0 {
                    Text("Context check requested · \(checks.awaitingContext)")
                }
            }
        }
        .task(id: revision) {
            let counts = await withTaskGroup(of: TranscriptPreparation.LoadedChecks.self) { group in
                group.addTask(priority: .utility) { [rows] in TranscriptPreparation.loadedChecks(rows) }
                return await group.next()
            }
            guard !Task.isCancelled, let counts else { return }
            snapshot = (revision, counts)
        }
    }
}

/// Keep the native scroll identity on the same bounds as its destination.
private struct TranscriptListEntry: ViewModifier {
    let id: String

    func body(content: Content) -> some View {
        content
            .padding(.vertical, 7)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .overlay(alignment: .bottom) { Divider() }
            .background(LiveContextTranscriptRowIdentity(rowID: id))
            .id(id)
    }
}
