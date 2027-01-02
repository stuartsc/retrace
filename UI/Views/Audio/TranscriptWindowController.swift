import AppKit
import Combine
import SwiftUI
import App
import Database
import Shared

/// Created only for an explicit Reveal click. Keep the privacy observation and
/// native reference alive through the synchronous Finder selection.
enum TranscriptFinderSelection {
    case legacy(URL, NativeMutationFence)
    case excerpt(VerifiedAudioFileReference, TranscriptPublicationGuard)

    static func resolve(_ request: TranscriptAudioRequest, coordinator: AppCoordinator) async throws -> Self {
        let privacyFence = try coordinator.audioPresentationFence()
        guard request.requiresVerifiedExcerpt else {
            guard let queries = await coordinator.getAudioTranscriptionQueries(),
                  let row = try await queries.getContextEntry(id: request.id),
                  TranscriptAudioRequest(transcription: row) == request else { throw TranscriptAudioError.unavailable }
            let url = try await TranscriptAudioFileResolver.resolveURL(request: request, storageRoot: coordinator.getAudioStorageDirectory())
            return try privacyFence.withAdmission { .legacy(url, privacyFence) }
        }
        guard let selection = request.excerpt else { throw TranscriptAudioError.unverifiedExcerpt }
        let publication = try await TranscriptPublicationGuard(owner: coordinator.companion(), privacyFence: privacyFence)
        guard let queries = await coordinator.getAudioTranscriptionQueries(), let row = try await queries.getContextEntry(id: request.id),
              WindowedExcerptAudioSelection(row) == selection else { throw TranscriptAudioError.unverifiedExcerpt }
        publication.narrow(recordings: [row], speakers: [])
        let file = try await coordinator.verifiedWindowedExcerptFileReference(selection)
        return try publication.withAdmission { .excerpt(file, publication) }
    }

    @MainActor func select(using open: (NSURL) -> Void) throws {
        try Task.checkCancellation()
        switch self {
        case .legacy(let url, let fence): try fence.withJoinedAdmission { open(url as NSURL) }
        case .excerpt(let file, let publication):
            try publication.withAdmission { try file.withCurrentReference(open) }
        }
    }

    /// Capture can change an unpublished observation during a click. Retry the
    /// complete checked read once, keeping the visible request and cancellation.
    @MainActor static func reveal(while current: () -> Bool, resolve: () async throws -> Self, using open: (NSURL) -> Void) async throws {
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard current() else { return }
            do {
                let selection = try await resolve()
                guard current() else { return }
                try selection.select(using: open)
                return
            } catch CompanionError.staleEvidence where attempt == 0 { continue }
        }
    }

    @MainActor static func openFinder(_ item: NSURL) {
        if item.isFileReferenceURL() {
            // The Swift [URL] overlay resolves a native file reference to its
            // current path. Pass the original NSURL to AppKit without bridging it.
            sendNativeReference(item, to: NSWorkspace.shared)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([item as URL])
        }
    }

    @MainActor static func sendNativeReference(_ item: NSURL, to receiver: NSObject) {
        _ = receiver.perform(#selector(NSWorkspace.activateFileViewerSelecting(_:)), with: NSArray(object: item))
    }
}

/// Floating panel that can become key window above the timeline
private final class TranscriptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum TranscriptRefreshPolicy {
    static let minimumTimestampDelta: TimeInterval = 5.0
    static let stationaryRefreshInterval: TimeInterval = 15.0

    static func shouldStartRefresh(
        isVisible: Bool,
        isRefreshInFlight: Bool,
        currentTimestamp: Date?,
        lastRefreshedTimestamp: Date?,
        lastRefreshAttemptAt: Date? = nil,
        now: Date = Date()
    ) -> Bool {
        guard isVisible, !isRefreshInFlight, let currentTimestamp else {
            return false
        }
        guard let lastRefreshedTimestamp else {
            return true
        }
        return abs(currentTimestamp.timeIntervalSince(lastRefreshedTimestamp)) >= minimumTimestampDelta
            || lastRefreshAttemptAt.map { now.timeIntervalSince($0) >= stationaryRefreshInterval } == true
    }
}

/// Manages the audio transcript window as an on-demand floating panel
/// Follows the DashboardWindowController singleton pattern
@MainActor
public class TranscriptWindowController: NSObject {

    // MARK: - Singleton

    public static let shared = TranscriptWindowController()

    // MARK: - Properties

    private enum SourceRefreshRecovery: Equatable {
        case firstRead(Date)
        case retry(Date)
    }

    private(set) var window: NSPanel?
    private var coordinator: AppCoordinator?
    private var hostingView: FirstMouseHostingView<TranscriptContentView>?
    private var playback: TranscriptAudioPlayback?
    private var revealTask: Task<Void, Never>?
    private var openTask: Task<Void, Never>? {
        didSet { updateTranscriptionAvailability() }
    }
    private var openingTimestamp: Date?
    private var timelineScrollRequest: UUID?
    private var openGeneration = UUID()
    private var exactCommandGeneration: UUID?
    private var refreshGeneration = UUID()
    private let presentWindow: (NSPanel) -> Void
    private let activateApplication: () -> Void
    private let selectedTranscription = SelectedRecordingTranscription()
    private var transcribeRecording: (@MainActor (AudioTranscription) async -> SelectedTranscriptionResult)?
    private var transcriptionTask: Task<Void, Never>? {
        didSet { updateTranscriptionAvailability() }
    }
    private var transcriptionRequest: UUID?
    private var transcriptionTimestamp: Date?
    private var transcribablePage: UUID?
    private var transcriptionRefreshTimestamp: Date?
    private var timelineAllowsTranscription: (() -> Bool)?
    private var timelineSelectionObservation: AnyCancellable?

    /// Whether the transcript window is currently visible
    public private(set) var isVisible = false

    /// Provides the current timeline timestamp for auto-refresh
    public var currentTimestampProvider: (() -> Date?)? {
        didSet {
            timelineSelectionObservation = nil
            timelineAllowsTranscription = nil
            invalidateSelectedTranscription()
            transcribablePage = nil
            cancelOpen()
            speakerTask?.cancel()
            // Keep the old task owned until it returns; a replacement provider must
            // neither publish its result nor create overlapping refresh reads.
            refreshTask?.cancel()
            lastRefreshedTimestamp = nil
            lastRefreshAttemptAt = nil
            sourceRefreshRecovery = nil
        }
    }

    /// Timer for periodic refresh while the window is visible
    private var privacyObserver: NSObjectProtocol?
    private var refreshTimer: Timer?
    private var usesRefreshTimer = true
    var isRefreshingRecordings: Bool { refreshTask != nil }
    private var refreshTask: Task<Void, Never>? {
        didSet { updateTranscriptionAvailability() }
    }
    private var loadRecordings: (@Sendable (Date) async throws -> TranscriptRecordingPage)?
    private var loadExactCommand: (@Sendable (V23TranscriptReference) async throws -> (AudioTranscription, CompanionController, TranscriptPublicationGuard))?
    private var lastRefreshAttemptAt: Date?
    private var sourceRefreshRecovery: SourceRefreshRecovery?
    private var enrichmentPublication: TranscriptPublicationGuard?
    private var speakerTask: Task<Void, Never>?
    private var preparedTimestamp: Date?
    private var preparedIsExact = false
    private var exactCommandObserver: (owner: CompanionController, id: UUID, generation: UUID)?

    /// Last timestamp used for refresh (to avoid redundant queries)
    private var lastRefreshedTimestamp: Date?

    // MARK: - Initialization

    private override init() {
        presentWindow = { $0.makeKeyAndOrderFront(nil) }
        activateApplication = { NSApp.activate(ignoringOtherApps: true) }
        super.init()
        observeAudioPrivacy()
    }

    /// Keeps lifecycle tests on real panels without putting a window on the shared desktop.
    init(playback: TranscriptAudioPlayback, presentWindow: @escaping (NSPanel) -> Void,
         usesRefreshTimer: Bool = true,
         loadRecordings: (@Sendable (Date) async throws -> TranscriptRecordingPage)? = nil,
         commandCoordinator: AppCoordinator? = nil,
         loadExactCommand: (@Sendable (V23TranscriptReference) async throws -> (AudioTranscription, CompanionController, TranscriptPublicationGuard))? = nil,
         transcribeRecording: (@MainActor (AudioTranscription) async -> SelectedTranscriptionResult)? = nil) {
        self.playback = playback
        self.presentWindow = presentWindow
        self.usesRefreshTimer = usesRefreshTimer
        activateApplication = {}
        self.loadRecordings = loadRecordings
        self.transcribeRecording = transcribeRecording
        self.coordinator = commandCoordinator; self.loadExactCommand = loadExactCommand
        super.init()
        observeAudioPrivacy()
    }

    private func observeAudioPrivacy() {
        privacyObserver = NotificationCenter.default.addObserver(forName: .retraceAudioPrivacyChanged,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearPrivatePresentation() }
        }
    }

    private func clearPrivatePresentation() {
        refreshGeneration = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        stopRefreshTimer()
        hide()
        // Discard the old text as well as ordering the panel out. Finder/reopen cannot resurrect it.
        window?.contentView = nil
        hostingView = nil
        window = nil
        lastRefreshAttemptAt = nil
        lastRefreshedTimestamp = nil
    }

    deinit {
        speakerTask?.cancel()
        transcriptionTask?.cancel()
        if let privacyObserver { NotificationCenter.default.removeObserver(privacyObserver) }
    }

    // MARK: - Configuration

    /// Configure with the app coordinator (call once during app launch)
    public func configure(coordinator: AppCoordinator) {
        if self.coordinator === coordinator { return }
        // A different recording source invalidates rows and reads from the old owner.
        hide()
        stopRefreshTimer()
        playback?.stop(reason: .closed)
        revealTask?.cancel()
        self.coordinator = coordinator
        transcribeRecording = { row in await coordinator.transcribeSelectedRecording(row) }
        loadExactCommand = { reference in
            let privacyFence = try coordinator.audioPresentationFence()
            let reader = try await coordinator.liveContextSearch()
            let owner = try await coordinator.companion()
            let publication = TranscriptPublicationGuard(owner: owner, privacyFence: privacyFence)
            let row = try await reader.resolveTranscript(reference)
            publication.narrow(recordings: [row], speakers: [])
            return (row, owner, publication)
        }
        loadRecordings = { timestamp in
            let privacyFence = try coordinator.audioPresentationFence()
            guard let reader = try? await coordinator.getLiveAudioContextReader() else {
                throw TranscriptRecordingLoadError.unavailable
            }
            let owner = try await coordinator.companion()
            // The plain and improved pages have independent observers. Publishing
            // the plain one must not narrow the scope of the in-flight speaker read.
            let initial = TranscriptPublicationGuard(owner: owner, privacyFence: privacyFence)
            let publication = TranscriptPublicationGuard(owner: owner, privacyFence: privacyFence)
            let base = try await TranscriptRecordingLoader.load(reader: reader, at: timestamp)
            initial.narrow(recordings: base.transcriptions, speakers: [])
            try initial.withAdmission { }
            var visible = base
            visible.publication = initial
            visible.enriched = {
                try Task.checkCancellation()
                var page = base
                page.publication = publication
                do {
                    let enrichment = try await owner.speakerPresentations(
                        from: timestamp.addingTimeInterval(-TranscriptRecordingLoader.windowSeconds),
                        to: timestamp.addingTimeInterval(TranscriptRecordingLoader.windowSeconds), before: nil, limit: 50)
                    try Task.checkCancellation()
                    let candidates = TranscriptRecordingLoader.firstPassRows(in: page.transcriptions,
                        matching: TranscriptRecordingLoader.replacementReferences(enrichment.items, at: timestamp))
                    if !candidates.isEmpty {
                        let search = try await coordinator.liveContextSearch()
                        let references = try await search.transcriptReferences(candidates)
                        page.references = references.compactMap { if case .transcript(let value) = $0 { return value }; return nil }
                    }
                    page.speakers = enrichment.items
                    page.enrichmentNotice = TranscriptPresentationPolicy.enrichmentNotice(
                        hasCursor: enrichment.nextCursor != nil, isIncomplete: enrichment.incomplete)
                } catch is CancellationError { throw CancellationError() }
                catch { page.enrichmentNotice = "Improved text and speaker labels are unavailable. Original recordings remain available." }
                publication.narrow(recordings: page.transcriptions, speakers: page.speakers)
                try publication.withAdmission { }
                return page
            }
            return visible
        }
        playback = TranscriptAudioPlayback(coordinator: coordinator, surface: .timeline)
    }

    func configureTimelineSelection(viewModel: SimpleTimelineViewModel) {
        currentTimestampProvider = { [weak viewModel] in viewModel?.currentTimestamp }
        timelineAllowsTranscription = { [weak viewModel] in
            guard let viewModel else { return false }
            return viewModel.foregroundImagesActive && !viewModel.evidence.isPresentingEvidence
                && !viewModel.isActivelyScrolling && !viewModel.isLoading
        }
        // Cancel within the selection or lifecycle change, including moves that
        // return to the same timestamp before the next panel poll.
        let selectionChanges = viewModel.$currentIndex.removeDuplicates().dropFirst().map { _ in true }
            .merge(with: viewModel.selectedFrameReplacements.map { _ in true })
        let presentationChanges = viewModel.$foregroundImagesActive.removeDuplicates().dropFirst().map { !$0 }
            .merge(with: viewModel.evidence.$isPresentingEvidence.removeDuplicates().dropFirst())
        let scrolling = viewModel.$isActivelyScrolling.removeDuplicates().dropFirst()
        let loading = viewModel.$isLoading.removeDuplicates().dropFirst()
        timelineSelectionObservation = Publishers.Merge4(selectionChanges, presentationChanges, scrolling, loading).sink { [weak self] invalidated in
            if invalidated { self?.invalidateSelectedTranscription() }
            else { Task { @MainActor [weak self] in self?.updateTranscriptionAvailability() } }
        }
    }

    // MARK: - Show/Hide

    /// Keep an exact selected transcript pinned. A timeline poll must not replace
    /// it with a neighbouring time range; playback remains an explicit action.
    func showExactSearchResult(_ record: AudioTranscription) {
        clearExactCommandObserver()
        cancelOpen()
        refreshGeneration = UUID()
        refreshTask?.cancel()
        stopRefreshTimer()
        render(transcriptions: [record], timestamp: record.startTime, exact: true)
        stopRefreshTimer()
    }

    func showExactPreparedSearchResult(_ records: [AudioTranscription], enrichment: CompanionSpeakerPresentation?,
                                      publication: TranscriptPublicationGuard) throws {
        guard let first = records.first else { return }
        clearExactCommandObserver()
        cancelOpen(); refreshGeneration = UUID(); refreshTask?.cancel(); stopRefreshTimer()
        var page = TranscriptRecordingPage(transcriptions: records, isTruncated: false)
        page.publication = publication
        page.speakers = enrichment.map { [$0] } ?? []
        page.references = enrichment?.firstPassReferences ?? []
        try publish(page, timestamp: first.startTime, exact: true)
        stopRefreshTimer()
    }

    func showExactFromCommand(_ reference: V23TranscriptReference, coordinator: AppCoordinator,
                              authorization: RetraceForegroundAuthorization) async throws {
        guard self.coordinator === coordinator, let loadExactCommand else { throw RetraceCommandError.unavailable }
        let token = try authorization.effect {
            invalidateSelectedTranscription()
            transcribablePage = nil
            cancelOpen()
            refreshGeneration = UUID()
            refreshTask?.cancel()
            refreshTask = nil
            speakerTask?.cancel()
            speakerTask = nil
            exactCommandGeneration = openGeneration
            return openGeneration
        }
        defer { if exactCommandGeneration == token { cancelOpen(ifGeneration: token) } }
        let (record, owner, publication) = try await loadExactCommand(reference)
        guard openGeneration == token, self.coordinator === coordinator else { throw CancellationError() }
        var dependencies: Set<NativeSourceTarget> = [.audioRow(reference.rowID)]
        if let path = record.batchAudioPath { dependencies.insert(.audioBatch(path)) }
        let retained = NativeSourceDependencies(targets: dependencies), admission = NativeMutationFence()
        let id = try owner.addSpeakerChangeObserver(invalidate: { [weak self] change in
            let affected: Bool
            switch change { case .all: affected = true; case .source(let value): affected = value.affects(retained); case .correction: affected = false }
            guard affected else { return }
            admission.invalidate()
            Task { @MainActor [weak self] in
                guard self?.exactCommandObserver?.generation == token else { return }
                self?.hide()
            }
        })
        do {
            try await authorization.validate()
            try authorization.effect {
                try publication.withAdmission {
                try admission.withAdmission {
                    guard openGeneration == token, exactCommandGeneration == token,
                          self.coordinator === coordinator else { throw CancellationError() }
                    showExactSearchResult(record)
                    guard isVisible else { throw RetraceCommandError.unavailable }
                    exactCommandObserver = (owner, id, token)
                    enrichmentPublication = publication
                    activateApplication()
                }
                }
            }
        } catch { owner.removeSpeakerChangeObserver(id); throw error }
    }

    private func clearEnrichmentObserver() {
        speakerTask?.cancel()
        speakerTask = nil
        enrichmentPublication = nil
        preparedTimestamp = nil
    }

    /// No observer installation occurs here: the page already owns its pre-read observer.
    private func publish(_ page: TranscriptRecordingPage, timestamp: Date, exact: Bool = false, bringToFront: Bool = true) throws {
        guard let publication = page.publication else {
            guard page.speakers.isEmpty else { throw CompanionError.staleEvidence }
            render(transcriptions: page.transcriptions, timestamp: timestamp, isTruncated: page.isTruncated, recordingSummary: page.recordingSummary,
                 enrichmentNotice: page.enrichmentNotice, bringToFront: bringToFront, exact: exact)
            return
        }
        try publication.withAdmission {
            render(transcriptions: page.transcriptions, timestamp: timestamp, isTruncated: page.isTruncated, recordingSummary: page.recordingSummary,
                 speakers: page.speakers, recordingReferences: page.references,
                 enrichmentNotice: page.enrichmentNotice, bringToFront: bringToFront, exact: exact,
                 transcriptionPage: publication.id)
            enrichmentPublication = publication
            preparedTimestamp = timestamp; preparedIsExact = exact
            let id = publication.id
            publication.observeVisibleInvalidation { [weak self] change in
                Task { @MainActor [weak self] in
                    guard self?.enrichmentPublication?.id == id else { return }
                    self?.invalidatePreparedPage(change)
                }
            }
        }
        guard !exact, let enriched = page.enriched else { return }
        let visibleID = publication.id
        speakerTask = Task { [weak self] in
            defer {
                if self?.enrichmentPublication?.id == visibleID { self?.speakerTask = nil }
            }
            do {
                let updated = try await enriched()
                guard !Task.isCancelled, self?.isVisible == true,
                      self?.exactCommandGeneration == nil,
                      self?.enrichmentPublication?.id == visibleID,
                      self?.currentTimestampProvider?() == timestamp,
                      updated.publication != nil, updated.enriched == nil,
                      !updated.speakers.isEmpty || updated.enrichmentNotice != nil else { return }
                try self?.publish(updated, timestamp: timestamp, bringToFront: false)
            } catch {
                // Leave the already validated audio available. Normal refresh retries.
                if !Task.isCancelled { Log.debug("[TranscriptWindowController] Speaker details deferred", category: .ui) }
            }
        }
    }

    private func invalidatePreparedPage(_ change: CompanionSpeakerChange) {
        guard isVisible, let timestamp = preparedTimestamp else { hide(); return }
        let wasExact = preparedIsExact
        let notice: String?
        let recovery: SourceRefreshRecovery?
        switch change {
        case .all:
            clearPrivatePresentation()
            return
        case .source:
            // Completing a pending batch inserts its sentences and deletes
            // the old row. Revoke the old content before reading anything
            // else. An exact result can never become a neighbouring page.
            guard !wasExact, exactCommandGeneration == nil, let selection = currentTimestampProvider?(),
                  loadRecordings != nil else { clearPrivatePresentation(); return }
            playback?.stop(reason: .closed)
            revealTask?.cancel()
            revealTask = nil
            notice = nil
            recovery = .firstRead(selection)
        case .correction:
            notice = wasExact ? "Speaker labels changed. Open this search result again to refresh it." : "Updating speaker labels…"
            recovery = nil
        }
        render(transcriptions: [], timestamp: timestamp, enrichmentNotice: notice,
               bringToFront: false, exact: wasExact, recordingsAreUpdating: !wasExact)
        if wasExact { stopRefreshTimer() }
        else {
            sourceRefreshRecovery = recovery
            lastRefreshedTimestamp = nil; lastRefreshAttemptAt = nil
            _ = refreshIfNeeded()
        }
    }

    private func clearExactCommandObserver() {
        if let value = exactCommandObserver { value.owner.removeSpeakerChangeObserver(value.id) }
        exactCommandObserver = nil
    }

    /// Load the same bounded recording page used by refresh before an explicit open.
    func open(at timestamp: Date) async {
        guard !Task.isCancelled, let loadRecordings else { return }
        if let openTask, openingTimestamp == timestamp {
            // A duplicate caller joins; only the original caller owns cancellation.
            await openTask.value
            return
        }
        invalidateSelectedTranscription()
        transcribablePage = nil
        cancelOpen()
        refreshTask?.cancel()
        let generation = openGeneration
        let task = Task { [weak self] in
            defer {
                if self?.openGeneration == generation {
                    self?.openTask = nil
                    self?.openingTimestamp = nil
                }
            }
            let start = CFAbsoluteTimeGetCurrent()
            do {
                let page = try await loadRecordings(timestamp)
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                Log.recordLatency("transcript.open.query_ms", valueMs: elapsedMs, category: .ui,
                    summaryEvery: 10, warningThresholdMs: 100, criticalThresholdMs: 500)
                guard !Task.isCancelled, self?.openGeneration == generation,
                      self?.currentTimestampProvider?() == timestamp else { return }
                try self?.publish(page, timestamp: timestamp)
            } catch {
                if !Task.isCancelled { Log.warning("[TranscriptWindowController] Open failed: \(error)", category: .ui) }
            }
        }
        openingTimestamp = timestamp
        openTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in self?.cancelOpen(ifGeneration: generation) }
        }
    }

    private func cancelOpen(ifGeneration generation: UUID? = nil) {
        if let generation, generation != openGeneration { return }
        openTask?.cancel()
        openTask = nil
        openingTimestamp = nil
        openGeneration = UUID()
        exactCommandGeneration = nil
    }

    /// Show the transcript window with transcription data
    public func show(transcriptions: [AudioTranscription], timestamp: Date,
                     isTruncated: Bool = false, bringToFront: Bool = true) {
        invalidateSelectedTranscription()
        render(transcriptions: transcriptions, timestamp: timestamp, isTruncated: isTruncated, bringToFront: bringToFront)
    }

    private func render(transcriptions: [AudioTranscription], timestamp: Date,
                     isTruncated: Bool = false, recordingSummary: String? = nil, speakers: [CompanionSpeakerPresentation] = [],
                     recordingReferences: [V23TranscriptReference] = [], enrichmentNotice: String? = nil,
                     bringToFront: Bool = true, exact: Bool = false, recordingsAreUpdating: Bool = false,
                     transcriptionPage: UUID? = nil) {
        if exact || (transcriptionTimestamp != nil && transcriptionTimestamp != timestamp) {
            invalidateSelectedTranscription()
        }
        if exactCommandGeneration != nil { cancelOpen() }
        Log.info("[TranscriptWindowController] show requested timestamp=\(Log.timestamp(from: timestamp)) count=\(transcriptions.count) existingWindow=\(window != nil) visible=\(isVisible)", category: .ui)
        let wasVisible = isVisible
        guard let playback else { return }
        clearEnrichmentObserver()
        playback.retainSelection(in: transcriptions.map(TranscriptAudioRequest.init))
        if exact { timelineScrollRequest = nil }
        else if timelineScrollRequest == nil || bringToFront || !wasVisible { timelineScrollRequest = UUID() }
        let page = !exact && transcribeRecording != nil ? transcriptionPage : nil
        transcribablePage = page
        let transcribe = page.map { id in
            { [weak self] (row: AudioTranscription) -> Void in self?.startSelectedTranscription(row, onPage: id) }
        }

        let contentView = TranscriptContentView(
            transcriptions: transcriptions,
            timestamp: timestamp,
            isTruncated: isTruncated,
            playback: playback,
            onReveal: { [weak self] request in self?.reveal(request) },
            onClose: { [weak self] in
                self?.hide()
            },
            speakers: speakers, recordingReferences: recordingReferences, enrichmentNotice: enrichmentNotice,
            recordingSummary: recordingSummary,
            timelineScrollRequest: timelineScrollRequest,
            recordingsAreUpdating: recordingsAreUpdating,
            selectedTranscription: !exact && transcribeRecording != nil ? selectedTranscription : nil,
            onTranscribe: transcribe,
            onCancelTranscription: { [weak self] in self?.cancelSelectedTranscription() }
        )

        lastRefreshedTimestamp = timestamp
        lastRefreshAttemptAt = Date()
        sourceRefreshRecovery = nil

        if let hostingView = hostingView, let window = window {
            // Update existing window content
            hostingView.rootView = contentView
            if bringToFront { presentWindow(window) }
            Log.info("[TranscriptWindowController] updated existing transcript panel count=\(transcriptions.count)", category: .ui)
        } else {
            // Create new panel with custom hosting view for scroll support
            let hosting = FirstMouseHostingView(rootView: contentView)
            self.hostingView = hosting

            let panel = TranscriptPanel(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 600),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.contentView = hosting
            panel.title = "Audio Recordings"
            panel.minSize = NSSize(width: 350, height: 300)
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = false
            panel.level = .screenSaver + 1
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .participatesInCycle]
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.titlebarAppearsTransparent = true
            panel.titleVisibility = .hidden
            panel.backgroundColor = NSColor.windowBackgroundColor
            panel.delegate = self

            // Position to the right side of screen
            if let screen = NSScreen.main {
                let screenFrame = screen.visibleFrame
                let x = screenFrame.maxX - 520
                let y = screenFrame.midY - 300
                panel.setFrameOrigin(NSPoint(x: x, y: y))
            }

            self.window = panel
            if bringToFront { presentWindow(panel) }
            Log.info("[TranscriptWindowController] created transcript panel count=\(transcriptions.count)", category: .ui)
        }

        isVisible = true
        if !wasVisible, usesRefreshTimer {
            startRefreshTimer()
        }
        updateTranscriptionAvailability()
    }

    /// Hide the transcript window
    public func hide() {
        invalidateSelectedTranscription()
        transcribablePage = nil
        timelineSelectionObservation = nil
        clearEnrichmentObserver()
        clearExactCommandObserver()
        cancelOpen()
        playback?.stop(reason: .closed)
        revealTask?.cancel()
        revealTask = nil
        guard let window = window, isVisible else { return }
        Log.info("[TranscriptWindowController] hide requested", category: .ui)
        window.orderOut(nil)
        isVisible = false
        stopRefreshTimer()
    }

    /// Toggle transcript window visibility
    public func toggle(transcriptions: [AudioTranscription], timestamp: Date) {
        if isVisible {
            hide()
        } else {
            show(transcriptions: transcriptions, timestamp: timestamp)
        }
    }

    /// Bring transcript window to front if visible
    public func bringToFront() {
        guard isVisible, let window else { return }
        presentWindow(window)
    }

    private func isCurrentTranscriptionSelection(at timestamp: Date) -> Bool {
        isVisible && timelineScrollRequest != nil && openTask == nil && exactCommandGeneration == nil
            && currentTimestampProvider?() == timestamp && timelineAllowsTranscription?() != false
    }

    private func updateTranscriptionAvailability() {
        let canStart = transcribablePage != nil && transcriptionTask == nil && refreshTask == nil
            && hostingView.map { isCurrentTranscriptionSelection(at: $0.rootView.timestamp) } == true
        if selectedTranscription.canStart != canStart { selectedTranscription.canStart = canStart }
    }

    private func startSelectedTranscription(_ row: AudioTranscription, onPage page: UUID) {
        guard transcribablePage == page, let publication = enrichmentPublication, publication.id == page,
              let view = hostingView?.rootView, let transcribeRecording,
              transcriptionTask == nil, refreshTask == nil, isCurrentTranscriptionSelection(at: view.timestamp),
              view.panelItems.contains(where: { view.transcriptionCandidate(for: $0) == row }) else { return }
        let timestamp = view.timestamp
        do {
            try publication.withAdmission {
                transcriptionTimestamp = timestamp
                let request = UUID()
                transcriptionRequest = request
                selectedTranscription.phase = .transcribing(row.source)
                transcriptionTask = Task { [weak self] in
                    let result: SelectedTranscriptionResult
                    if !Task.isCancelled, self?.transcribablePage == page, self?.refreshTask == nil,
                       self?.isCurrentTranscriptionSelection(at: timestamp) == true {
                        result = await transcribeRecording(row)
                    } else {
                        result = .cancelled
                    }
                    self?.finishSelectedTranscription(request, at: timestamp, result: result)
                }
            }
        } catch {
            transcriptionTimestamp = timestamp
            selectedTranscription.phase = .finished(.changed)
        }
    }

    private func cancelSelectedTranscription() {
        guard case .transcribing = selectedTranscription.phase else { return }
        selectedTranscription.phase = .cancelling
        transcriptionTask?.cancel()
    }

    private func invalidateSelectedTranscription() {
        transcriptionTask?.cancel()
        transcriptionRequest = nil
        transcriptionTimestamp = nil
        transcriptionRefreshTimestamp = nil
        if selectedTranscription.phase != .idle { selectedTranscription.phase = .idle }
        if selectedTranscription.canStart { selectedTranscription.canStart = false }
    }

    private func finishSelectedTranscription(_ request: UUID, at timestamp: Date, result: SelectedTranscriptionResult) {
        transcriptionTask = nil
        guard transcriptionRequest == request else { return }
        guard isCurrentTranscriptionSelection(at: timestamp) else { invalidateSelectedTranscription(); return }
        transcriptionRequest = nil
        selectedTranscription.phase = .finished(result)
        if result != .cancelled {
            transcriptionRefreshTimestamp = timestamp
            refreshIfNeeded()
        }
    }

    // MARK: - Auto-Refresh

    private func reveal(_ request: TranscriptAudioRequest) {
        guard let coordinator else { return }
        revealTask?.cancel()
        revealTask = Task { [weak self] in
            do {
                try await TranscriptFinderSelection.reveal(while: { self?.isVisible == true && self?.coordinator === coordinator },
                    resolve: { try await TranscriptFinderSelection.resolve(request, coordinator: coordinator) },
                    using: TranscriptFinderSelection.openFinder)
            } catch {
                if !Task.isCancelled { Log.warning("[TranscriptWindowController] Audio reveal unavailable", category: .ui) }
            }
        }
    }

    private func startRefreshTimer() {
        stopRefreshTimer()
        Log.debug("[TranscriptWindowController] refresh timer started", category: .ui)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIfNeeded()
            }
        }
    }

    private func stopRefreshTimer() {
        if refreshTimer != nil {
            Log.debug("[TranscriptWindowController] refresh timer stopped", category: .ui)
        }
        refreshTimer?.invalidate()
        refreshTimer = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration = UUID()
        sourceRefreshRecovery = nil
    }

    @discardableResult
    func refreshIfNeeded(now: Date = Date()) -> Task<Void, Never>? {
        if let transcriptionTimestamp, currentTimestampProvider?() != transcriptionTimestamp {
            invalidateSelectedTranscription()
        }
        updateTranscriptionAvailability()
        guard isVisible, timelineScrollRequest != nil, openTask == nil, exactCommandGeneration == nil,
              let provider = currentTimestampProvider,
              let currentTimestamp = provider(),
              let loadRecordings, refreshTask == nil else { return nil }

        let transcriptionNeedsRefresh = transcriptionRefreshTimestamp == currentTimestamp
        let wasFirstSourceRefresh = sourceRefreshRecovery == .firstRead(currentTimestamp)
        let retrySourceRefresh = sourceRefreshRecovery == .retry(currentTimestamp)
        sourceRefreshRecovery = nil
        guard transcriptionNeedsRefresh || retrySourceRefresh || TranscriptRefreshPolicy.shouldStartRefresh(
            isVisible: isVisible,
            isRefreshInFlight: refreshTask != nil,
            currentTimestamp: currentTimestamp,
            lastRefreshedTimestamp: lastRefreshedTimestamp,
            lastRefreshAttemptAt: lastRefreshAttemptAt,
            now: now
        ) else {
            return nil
        }

        if transcriptionNeedsRefresh { transcriptionRefreshTimestamp = nil }
        let generation = refreshGeneration
        // Keep the normal backoff unless the first read after source invalidation needs one retry.
        lastRefreshedTimestamp = currentTimestamp
        lastRefreshAttemptAt = now
        refreshTask = Task { [weak self, currentTimestamp] in
            defer {
                if let self, self.refreshGeneration == generation {
                    self.refreshTask = nil
                    if self.transcriptionRefreshTimestamp != nil { self.refreshIfNeeded() }
                }
            }

            let start = CFAbsoluteTimeGetCurrent()
            do {
                Log.debug("[TranscriptWindowController] refresh query started timestamp=\(Log.timestamp(from: currentTimestamp))", category: .ui)
                var page = try await loadRecordings(currentTimestamp)
                try Task.checkCancellation()
                // Keep the current speaker text on screen during a routine poll.
                // A revoked page, like initial open, needs its audio links first.
                if self?.hostingView?.rootView.recordingsAreUpdating == false, let enriched = page.enriched {
                    page = try await enriched()
                }
                let transcriptions = page.transcriptions
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                Task.detached(priority: .utility) {
                    Log.recordLatency(
                        "transcript.refresh.query_ms", valueMs: elapsedMs, category: .ui,
                        summaryEvery: 10, warningThresholdMs: 100, criticalThresholdMs: 500
                    )
                }
                Log.info("[TranscriptWindowController] refresh query completed count=\(transcriptions.count) elapsed=\(String(format: "%.1f", elapsedMs))ms", category: .ui)
                try await MainActor.run {
                    guard !Task.isCancelled, self?.isVisible == true,
                          self?.refreshGeneration == generation, self?.exactCommandGeneration == nil,
                          self?.currentTimestampProvider?() == currentTimestamp else { return }
                    try self?.publish(page, timestamp: currentTimestamp, bringToFront: false)
                }
            } catch {
                guard !Task.isCancelled else { return }
                if wasFirstSourceRefresh, let self, self.refreshGeneration == generation,
                   self.currentTimestampProvider?() == currentTimestamp,
                   self.hostingView?.rootView.recordingsAreUpdating == true,
                   (error as? AudioContextReadError == .connectionBusy || error as? CompanionError == .staleEvidence) {
                    self.sourceRefreshRecovery = .retry(currentTimestamp)
                }
                Log.warning("[TranscriptWindowController] Refresh failed: \(error)", category: .ui)
            }
        }
        return refreshTask
    }
}

// MARK: - NSWindowDelegate

extension TranscriptWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        invalidateSelectedTranscription()
        transcribablePage = nil
        timelineSelectionObservation = nil
        clearEnrichmentObserver()
        clearExactCommandObserver()
        cancelOpen()
        Log.info("[TranscriptWindowController] windowWillClose", category: .ui)
        playback?.stop(reason: .closed)
        revealTask?.cancel()
        revealTask = nil
        isVisible = false
        stopRefreshTimer()
    }
}
