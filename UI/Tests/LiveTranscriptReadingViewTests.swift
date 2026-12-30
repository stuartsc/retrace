@testable import App
import AppKit
import Database
import Shared
import Storage
import SwiftUI
import Vision
import XCTest
@testable import Retrace

/// Runs the production dashboard against authored conversations without ordering a window or opening a device.
@MainActor
final class LiveTranscriptReadingViewTests: XCTestCase {
    func testScrollingOneConversationPastQuietAudioReachesPreviousDay() async throws {
        #if DEBUG
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        // Keep the passages together on one local day, even when tests run at midnight.
        let calendar = Calendar(identifier: .gregorian)
        let now = try XCTUnwrap(calendar.date(from: .init(year: 2025, month: 11, day: 18, hour: 12)))
        let previousDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        let prior = try await queries.insertTranscription(sessionID: nil, text: "The ferry leaves from the west pier.",
            startTime: previousDay, endTime: previousDay.addingTimeInterval(10), source: .system,
            confidence: nil, words: [], audioPath: "audio/earlier.m4a", transcriptionPass: 2)
        for index in 1...60 {
            let date = now.addingTimeInterval(-1_000 - Double(index) * 10)
            _ = try await queries.insertRawBatch(startTime: date, endTime: date.addingTimeInterval(15),
                source: .microphone, audioPath: "audio/quiet-\(index).m4a", audioSize: 100)
        }
        let phrases = [
            "The last boat back is at six. Let's take that one.",
            "I'll send the revised times to the group.",
            "We have enough seats for everyone on the list.",
            "(water running)",
            "The students can leave their bags at the desk.",
            "We should check the tide before we head out.",
            "Can you bring the blue folder with the permission slips?",
            "I'll collect the maps on my way in.",
            "We can meet by the information desk.",
            "We still have two families to call.",
            "Let's confirm the arrangements this morning."
        ]
        for (index, words) in phrases.enumerated() {
            let date = now.addingTimeInterval(-Double(index) * 10)
            _ = try await queries.insertTranscription(sessionID: nil, text: words,
                startTime: date, endTime: date.addingTimeInterval(15), source: .microphone, confidence: nil, words: [],
                audioPath: "audio/recent-\(index).m4a", transcriptStatus: "pending", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        }
        let model = LiveContextWorkspaceModel(loadAudio: { scope, cursor, query in
            try await queries.getContextPage(from: scope.start, to: scope.end, limit: 15, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { try await queries.getContextEntry(id: $0) },
           loadConversationPage: { scope, cursor in
               try await queries.getConversationContextPage(from: scope.start, to: scope.end, before: cursor)
           })
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false }, openEvidence: { _ in XCTFail() })
        _ = NSApplication.shared
        let controller = NSHostingController(rootView: view.padding(16).background(Color.retraceBackground)
            .environment(\.colorScheme, .dark).environment(\.observesTranscriptControlActions, true))
        let size = NSSize(width: 920, height: 430)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            XCTAssertFalse(window.isVisible)
            model.setActive(false)
            model.conversation.setActive(false)
            window.contentViewController = nil
            window.close()
        }
        model.setActive(true)
        await model.refresh(forceAfterJoin: true)
        let surface = ReadingSurface(host: controller.view)
        try await surface.wait("recent excerpts are visible and scrollable") {
            guard let scroll = surface.transcriptScroll, let document = scroll.documentView else { return false }
            return model.presentationReady && model.conversationReading.savedCount == 10 &&
                document.bounds.height > scroll.documentVisibleRect.height
        }
        let scroll = try XCTUnwrap(surface.transcriptScroll)
        let document = try XCTUnwrap(scroll.documentView)
        let recordingCursor = try XCTUnwrap(model.nextCursor)
        let observer = try XCTUnwrap(surface.activeObserver)
        try XCTUnwrap(observer.onScroll)()
        let end = document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.height : document.bounds.minY
        document.scroll(.init(x: 0, y: end))
        scroll.reflectScrolledClipView(scroll.contentView)
        observer.inspectReadingPosition()
        try await surface.wait("one scroll reaches the earlier day without pressing a load button") {
            !model.loadingEarlierConversation && model.conversationReading.savedCount == 11 && surface.hasControl("live-return-to-live")
        }
        XCTAssertEqual(model.nextCursor, recordingCursor)
        XCTAssertEqual(model.conversationReading.rows(live: []).last?.item?.recording?.id, prior)
        XCTAssertFalse(model.canLoadEarlierConversation)
        XCTAssertFalse(model.followingLive)
        window.setContentSize(.init(width: 920, height: 930))
        try await surface.wait("the previous day has retained its own playback action") {
            surface.hasControl("live-play-recording:system:\(prior)")
        }
        let expectedIDs = model.conversationReading.rows(live: []).map(\.id)
        let settled = try await surface.settledConversationLayout(expectedIDs: expectedIDs)
        try surface.exportIfRequested("conversation-across-quiet-day.png")
        let layout = try XCTUnwrap(settled.layout, "The expanded conversation has no native geometry")
        let diagnostics = "Expected IDs: \(expectedIDs). Equal samples: \(settled.samples). \(layout.diagnostics)"
        XCTAssertEqual(settled.samples, 3, diagnostics)
        XCTAssertEqual(expectedIDs.count, 11, diagnostics)
        // At this width, the eleven short passages, their headings and the footer
        // fit within 760 points. A stale document height cannot decide this check.
        XCTAssertGreaterThanOrEqual(layout.clipBounds.height, 760, diagnostics)
        XCTAssertEqual(layout.rows.map(\.id), expectedIDs, diagnostics)
        XCTAssertEqual(layout.firstVisibleID, expectedIDs.first, diagnostics)
        XCTAssertTrue(layout.rows.allSatisfy { layout.clipBounds.insetBy(dx: -1, dy: -1).contains($0.clipFrame) },
                      diagnostics)
        if let visibleOffset = layout.firstVisibleOffset {
            XCTAssertEqual(visibleOffset, 16, accuracy: 1, diagnostics)
        } else {
            XCTFail("The expanded conversation has no visible passage. \(diagnostics)")
        }
        try surface.trigger("live-return-to-live", in: window)
        try await surface.wait("the reader can resume following speech") { model.followingLive && model.canLoadEarlierConversation }
        model.setActive(false)
        try await db.close()
        #endif
    }

    func testDeepConversationScrollPreservesNativeReadingPositionAcrossFourPages() async throws {
        try await scrollConversation(jumpAfterResize: false)
    }

    func testJumpPrefetchIsBoundedAndRequiresMovementTowardsOlderWords() {
        func fetch(_ distance: CGFloat, from prior: CGFloat, end: CGFloat = 24_505, last: Bool = false) -> Bool {
            LiveContextScrollInteractionObserver.approachesOlderEnd(distance: distance, prior: prior,
                end: end, viewport: 403, finalRowVisible: last)
        }
        // After the jump on macOS 15, realised rows raised the estimate by 1,151 points.
        XCTAssertTrue(fetch(23_354, from: 11_500))
        XCTAssertFalse(fetch(23_354, from: 23_300))
        XCTAssertFalse(fetch(23_354, from: 23_354, last: true))
        XCTAssertFalse(fetch(23_354, from: 24_300, last: true))
        XCTAssertFalse(fetch(16_000, from: 300))
        XCTAssertFalse(fetch(92_000, from: 300, end: 100_000))
        XCTAssertTrue(fetch(24_200, from: 24_100))
        XCTAssertTrue(fetch(23_354, from: 23_300, last: true))
    }

    func testEndImmediatelyAfterResizeReachesOlderMixedHeightPassages() async throws {
        try await scrollConversation(jumpAfterResize: true)
    }

    func testEndStillReachesOldestWordsWhenLastPageReflowsAfterTheJump() async throws {
        try await scrollConversation(jumpAfterResize: true, reflowAfterEnd: true)
    }

    private func scrollConversation(jumpAfterResize: Bool, reflowAfterEnd: Bool = false) async throws {
        #if DEBUG
        let pageSize = 100
        let pageCount = 5
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let now = Date().addingTimeInterval(-180)
        let sentence = "The revised ferry timetable is on the desk beside the blue folder. "
        var recordingIDs: [Int64] = []
        for index in 0..<(pageSize * pageCount) {
            let date = now.addingTimeInterval(-Double(index) * 90)
            let words = "Ferry briefing \(index). " + String(repeating: sentence, count: 1 + (index % 4) * 3)
            let id = try await queries.insertTranscription(sessionID: nil, text: words, startTime: date,
                endTime: date.addingTimeInterval(10), source: .microphone, confidence: nil, words: [],
                audioPath: "audio/ferry-\(index).m4a", transcriptionPass: 2)
            recordingIDs.append(id)
        }
        let expectedIDs = recordingIDs.map { "recording:microphone:\($0)" }
        let model = LiveContextWorkspaceModel(loadAudio: { scope, cursor, query in
            try await queries.getContextPage(from: scope.start, to: scope.end, limit: pageSize, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { try await queries.getContextEntry(id: $0) },
           loadConversationPage: { scope, cursor in
               try await queries.getConversationContextPage(from: scope.start, to: scope.end, limit: pageSize, before: cursor)
           })
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false }, openEvidence: { _ in XCTFail() })
        _ = NSApplication.shared
        let controller = NSHostingController(rootView: view.padding(16).background(Color.retraceBackground)
            .environment(\.colorScheme, .dark).environment(\.observesTranscriptControlActions, true))
        let size = NSSize(width: 980, height: 520)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            XCTAssertFalse(window.isVisible)
            model.setActive(false)
            model.conversation.setActive(false)
            window.contentViewController = nil
            window.close()
        }
        let surface = ReadingSurface(host: controller.view)
        model.setActive(true)
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("the newest hundred passages at the top") {
            guard let scroll = surface.transcriptScroll else { return false }
            return model.presentationReady && model.conversationReading.savedCount == pageSize &&
                NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1)
        }
        let scroll = try XCTUnwrap(surface.transcriptScroll)
        let document = try XCTUnwrap(scroll.documentView)
        let observer = try XCTUnwrap(surface.activeObserver)
        let detailsCursor = try XCTUnwrap(model.nextCursor)

        func visibleAnchor() -> NativeLiveTranscriptGeometry.Anchor? {
            let ids = Array(expectedIDs.prefix(model.conversationReading.savedCount))
            return NativeLiveTranscriptGeometry.anchor(in: scroll, expectedIDs: ids)
        }
        func setScrollOrigin(_ y: CGFloat) {
            document.scroll(.init(x: scroll.documentVisibleRect.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            surface.host.layoutSubtreeIfNeeded()
            surface.host.displayIfNeeded()
        }
        func scrollBy(_ points: CGFloat) {
            let delta = document.isFlipped ? points : -points
            setScrollOrigin(scroll.documentVisibleRect.minY + delta)
        }

        try XCTUnwrap(observer.onScroll)()
        try await surface.wait("reading is pinned before moving within the first page") {
            !model.followingLive && surface.hasControl("live-return-to-live")
        }
        let head = try XCTUnwrap(visibleAnchor())
        for _ in 0..<3 {
            scrollBy(110)
            observer.inspectReadingPosition()
        }
        try await surface.wait("a short scroll moves past the newest visible passage") {
            visibleAnchor()?.itemID != nil && visibleAnchor()?.itemID != head.itemID
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(model.conversationReading.savedCount, pageSize, "Motion within a page must not fetch history")

        for page in 1..<pageCount {
            let count = page * pageSize
            let previousLastID = expectedIDs[count - 1]
            try await surface.wait("page \(page) has reached the scroll observer") {
                observer.lastPassageID == previousLastID && observer.olderPageRevision == model.olderPageRevision
            }
            if jumpAfterResize {
                // End can arrive while AppKit is still estimating the new height.
                // Deliver the real post-input check before waiting for any row to
                // appear. A temporarily unmounted last row must not strand paging.
                let end = document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.height : document.bounds.minY
                setScrollOrigin(end)
                observer.inspectReadingPosition(endRequested: true)
                try await surface.wait("End reaches the next hundred and displays words", diagnostics: {
                    "Rows \(model.conversationReading.savedCount), clip \(scroll.documentVisibleRect), height \(document.bounds.height)"
                }) {
                    model.conversationReading.savedCount == count + pageSize && !model.loadingEarlierConversation &&
                        visibleAnchor() != nil && observer.olderPageRevision == model.olderPageRevision
                }
                XCTAssertEqual(model.conversationReading.rows(live: []).map(\.id), Array(expectedIDs.prefix(count + pageSize)))
                if page == 2 { window.setContentSize(.init(width: size.width, height: size.height - 60)) }
                continue
            }
            // Move by less than a viewport all the way through the page. Observe
            // the reader's real request, including a prefetch before the footer
            // is mounted. Never wait for a row before delivering the movement.
            var accepted = false
            for _ in 0..<100 {
                scrollBy(scroll.documentVisibleRect.height * 0.85)
                let request = try XCTUnwrap(observer.onApproachOlderEnd)
                observer.onApproachOlderEnd = {
                    accepted = request()
                    return accepted
                }
                observer.inspectReadingPosition()
                observer.onApproachOlderEnd = request
                if accepted { break }
                await Task.yield()
                XCTAssertEqual(model.conversationReading.savedCount, count)
            }
            XCTAssertTrue(accepted, "Reading to the edge must actually start a page request")
            let beforeAppend = try XCTUnwrap(visibleAnchor())
            XCTAssertEqual(model.pinnedReadingID, beforeAppend.itemID)
            try await surface.wait("page \(page + 1) appends at the reading position", diagnostics: {
                "Rows \(model.conversationReading.savedCount), revision \(model.olderPageRevision), previous \(beforeAppend), actual \(String(describing: visibleAnchor())), clip \(scroll.documentVisibleRect), height \(document.bounds.height)"
            }) {
                !model.loadingEarlierConversation && model.conversationReading.savedCount == count + pageSize &&
                    visibleAnchor()?.itemID == beforeAppend.itemID
            }
            let afterAppend = try XCTUnwrap(visibleAnchor())
            XCTAssertEqual(afterAppend.offsetY, beforeAppend.offsetY, accuracy: 2)
            let savedIDs = model.conversationReading.rows(live: []).map(\.id)
            XCTAssertEqual(savedIDs, Array(expectedIDs.prefix(count + pageSize)))
            XCTAssertEqual(savedIDs[count - 1], previousLastID)
            XCTAssertEqual(savedIDs[count], expectedIDs[count])

            for _ in 0..<3 { observer.inspectReadingPosition() }
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(model.conversationReading.savedCount, count + pageSize, "Unmoved inspection must not fetch again")
            let beforeCrossing = try XCTUnwrap(visibleAnchor())
            // The estimated distance to the footer changes when a long paragraph
            // replaces a short estimate. Follow the first newly added row.
            for _ in 0..<pageSize {
                scrollBy(scroll.documentVisibleRect.height * 0.45)
                observer.inspectReadingPosition()
                if visibleAnchor()?.itemID != beforeCrossing.itemID && surface.conversationRows.contains(where: {
                    $0.id == expectedIDs[count] && $0.frame.intersects(scroll.documentVisibleRect)
                }) { break }
                await Task.yield()
            }
            try await surface.wait("the viewport moves into page \(page + 1)", diagnostics: {
                "Before \(beforeCrossing), now \(String(describing: visibleAnchor())), clip \(scroll.documentVisibleRect)"
            }) {
                guard let anchor = visibleAnchor() else { return false }
                return anchor.itemID != beforeCrossing.itemID && surface.conversationRows.contains {
                    $0.id == expectedIDs[count] && $0.frame.intersects(scroll.documentVisibleRect)
                }
            }
            if page == 2 {
                let beforeResize = try XCTUnwrap(visibleAnchor())
                window.setContentSize(.init(width: size.width, height: size.height - 60))
                try await surface.wait("resize retains the native viewport and pinned passage") {
                    surface.transcriptScroll === scroll && scroll.documentView === document &&
                        visibleAnchor()?.itemID == beforeResize.itemID
                }
                XCTAssertEqual(try XCTUnwrap(visibleAnchor()).offsetY, beforeResize.offsetY, accuracy: 2)
            }
        }

        XCTAssertFalse(model.canLoadEarlierConversation)
        let bottom = document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.height : document.bounds.minY
        setScrollOrigin(bottom)
        observer.inspectReadingPosition(endRequested: true)
        if reflowAfterEnd {
            // Materialise a later height estimate using real wrapped text, as
            // can happen after the native End handler has already returned.
            window.setContentSize(.init(width: 736, height: size.height - 60))
        }
        try await surface.wait("the final page still has readable words when there is no more history", diagnostics: {
            let markers = LiveContextNativeViewTests.nativeDescendants(document)
                .compactMap { $0 as? LiveContextTranscriptRowIdentity.MarkerView }
                .filter { $0.enclosingScrollView === scroll && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }
            let attached = LiveContextNativeViewTests.nativeDescendants(surface.host).contains { $0 === scroll }
            let final = markers.first { $0.rowID == expectedIDs.last }
                .map { document.convert($0.bounds, from: $0) }
            return "Clip \(scroll.documentVisibleRect), height \(document.bounds.height), anchor \(String(describing: visibleAnchor())), " +
                "attached scroll \(attached), same document \(scroll.documentView === document), " +
                "mounted marker count \(markers.count), unique IDs \(Set(markers.map(\.rowID)).count), " +
                "final marker \(String(describing: final)), last \(String(describing: observer.lastPassageID))"
        }) {
            (!reflowAfterEnd || scroll.documentVisibleRect.width <= 736) && visibleAnchor() != nil && surface.conversationRows.contains {
                $0.id == expectedIDs.last && $0.frame.intersects(scroll.documentVisibleRect)
            }
        }
        if reflowAfterEnd {
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertTrue(surface.transcriptScroll === scroll && scroll.documentView === document)
            XCTAssertTrue(surface.conversationRows.contains {
                $0.id == expectedIDs.last && $0.frame.intersects(scroll.documentVisibleRect)
            }, "The oldest passage must stay visible after wrapped text settles")
        }
        XCTAssertEqual(model.nextCursor, detailsCursor, "Conversation paging must not consume the recordings cursor")
        try surface.trigger("live-return-to-live", in: window)
        try await surface.wait("Return to live resets the retained pages and native scroll origin") {
            model.followingLive && model.canLoadEarlierConversation && model.conversationReading.savedCount == pageSize &&
                visibleAnchor()?.itemID == expectedIDs.first &&
                NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1)
        }
        model.setActive(false)
        try await db.close()
        #endif
    }

    func testConversationRevisesOneVisiblePassageAndPreservesReadingPosition() async throws {
        let now = Date()
        let calendar = Calendar.current
        let tenToday = try XCTUnwrap(calendar.date(bySettingHour: 10, minute: 24, second: 0, of: now))
        let recordingTime = tenToday < now ? tenToday : try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: tenToday))
        let fixture = try ReadingFixture(time: recordingTime)
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { writer.finish() }
        writer.yield(fixture.preview)
        let health = LiveAudioHealthSnapshot(
            runtime: .init(microphone: .init(.running, lastSampleAt: now), systemAudio: .init(.running, lastSampleAt: now)),
            microphoneLastSavedAt: now.addingTimeInterval(-4), systemLastSavedAt: now.addingTimeInterval(-7),
            pendingBySource: [.microphone: 398, .system: 1])
        let conversation = LiveConversationModel(subscribe: { updates }, readHealth: { health },
            didPaint: { _, _ in XCTFail("An unordered window must not count towards visible speech latency") })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-reading-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let storeID = fixture.storeID
        let markerStore = TimelineMarkerService(storageRoot: scratch, nativeStoreID: { storeID })
        addTeardownBlock {
            try await markerStore.close()
            try FileManager.default.removeItem(at: scratch)
        }
        let markers = TimelineMarkersViewModel(service: { markerStore })
        let changes = ContextRangePresentationService(markers: markerStore,
            validateEvidence: { _ in }, currentEpoch: { "authored" })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in await fixture.page() },
            loadScreens: { _ in await fixture.screenPage() }, readEntry: { await fixture.row($0) },
            loadSpeakers: { _, _ in await fixture.speakerPage() }, readSpeaker: { await fixture.speaker($0) },
            sourceChanges: { changes }, referenceRecordings: { rows in
                try rows.map { try CompanionTranscriptSnapshot.reference(for: $0, nativeStoreID: storeID) }
            }, readConversationAnchors: { await fixture.anchors(for: $0) }, conversation: conversation)
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let played = ReadingPlaybackWitness()
        let playback = TranscriptAudioPlayback(resolve: { request in
            await played.requested(request)
            let clip = try await TranscriptAudioFileResolver.resolve(request: request, storageRoot: scratch)
            await played.resolved(clip)
            return clip
        }, isMuted: true, onEvent: { played.outcomes.append($0.outcome.rawValue) })
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false },
            openEvidence: { _ in XCTFail("Reading must not open the timeline") }, markers: markers,
            openVoiceMarkerSettings: { XCTFail("Reading must not open settings") })

        _ = NSApplication.shared
        let content = view.frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16).background(Color.retraceBackground).environment(\.colorScheme, .dark)
        #if DEBUG
        let controller = NSHostingController(rootView: content.environment(\.observesTranscriptControlActions, true))
        #else
        let controller = NSHostingController(rootView: content)
        #endif
        let desktop = NSSize(width: 1040, height: 780)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: desktop),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(desktop)
        let surface = ReadingSurface(host: controller.view)
        defer {
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertFalse(window.isMainWindow)
            model.setActive(false)
            conversation.setActive(false)
            evidence.closeEvidence()
            playback.stop(reason: .closed)
            window.contentViewController = nil
            window.close()
        }
        model.setActive(true)
        conversation.setActive(true)
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("the first microphone partial and older spoken turns are mounted") {
            model.presentationReady && conversation.snapshot != nil && surface.conversationRows.count >= 4
        }
        let initialRows = surface.conversationRows
        let newest = try XCTUnwrap(initialRows.first)
        let slot = newest.id
        let scroll = try XCTUnwrap(surface.transcriptScroll)
        let firstPaint = try surface.words(in: newest, scroll: scroll)
        XCTAssertTrue(firstPaint.contains("west pear"), firstPaint)
        XCTAssertFalse(firstPaint.contains("nina reed"), firstPaint)
        let beforeCommit = try surface.words()
        XCTAssertTrue(beforeCommit.contains("conversation"), beforeCommit)
        assertConversationOnly(beforeCommit)

        // Leave the recogniser's old partial present throughout both promotions. The recorder
        // and the companion read can finish in a different order from the live callback.
        await fixture.commitNewestWords()
        await model.refresh(forceAfterJoin: true)
        try await surface.expectPassage(slot, containing: "west pier", excluding: "west pear")
        XCTAssertEqual(surface.conversationRows.first?.id, slot, "The saved revision must occupy its live utterance")
        XCTAssertEqual(try surface.words().components(separatedBy: "meet at the west").count - 1, 1)

        try await fixture.refineNewestWords()
        await model.refresh(forceAfterJoin: true)
        try await surface.expectPassage(slot, containing: "before eight", excluding: "west pear")
        let named = try surface.words(in: XCTUnwrap(surface.conversationRows.first { $0.id == slot }), scroll: scroll)
        XCTAssertTrue(named.contains("nina reed"), "A confirmed speaker should appear on the revised passage: \(named)")
        let all = try surface.words()
        XCTAssertEqual(all.components(separatedBy: "meet at the west").count - 1, 1, all)
        XCTAssertTrue(all.contains("miles"), all)
        XCTAssertTrue(all.contains("eli"), all)
        assertConversationOnly(all)
        try surface.exportIfRequested("live-transcript-reading.png")
        window.setContentSize(.init(width: 580, height: 780))
        try await surface.expectPassage(slot, containing: "before eight", excluding: "west pear")
        try surface.exportIfRequested("live-transcript-reading-compact.png")

        #if DEBUG
        // Pin a genuinely older visible line, then deliver a new saved recording and a new in-memory utterance.
        window.setContentSize(.init(width: 720, height: 410))
        try await surface.wait("a native conversation document overflows at compact height") {
            guard let document = scroll.documentView else { return false }
            return document.bounds.height > scroll.documentVisibleRect.height + 120
        }
        let observer = try XCTUnwrap(surface.activeObserver)
        try XCTUnwrap(observer.onScroll)()
        let document = try XCTUnwrap(scroll.documentView)
        let bottom = document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.height : document.bounds.minY
        document.scroll(.init(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await surface.wait("an older passage is pinned") {
            !model.followingLive && !NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1)
        }
        let pinnedIDs = surface.conversationRows.map(\.id)
        let pinned = try XCTUnwrap(NativeLiveTranscriptGeometry.anchor(in: scroll, expectedIDs: pinnedIDs))
        let savedIDs = model.transcripts.map(\.id)
        try await fixture.addArrival(in: scratch)
        writer.yield(fixture.nextPreview)
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("the explicit Return to live action is available") { model.hasNewerContent && surface.hasControl("live-return-to-live") }
        XCTAssertEqual(model.transcripts.map(\.id), savedIDs)
        let retained = try XCTUnwrap(NativeLiveTranscriptGeometry.anchor(in: scroll, expectedIDs: surface.conversationRows.map(\.id)))
        XCTAssertEqual(retained.itemID, pinned.itemID)
        XCTAssertEqual(retained.offsetY, pinned.offsetY, accuracy: 1)
        let whilePinned = try surface.words()
        XCTAssertFalse(whilePinned.contains("departure board"), whilePinned)
        XCTAssertFalse(whilePinned.contains("ferry bell"), whilePinned)
        try surface.trigger("live-return-to-live", in: window)
        try await surface.wait("returning to Live shows the latest saved and live words") {
            model.followingLive && model.transcripts.first?.id == ReadingFixture.arrivalID &&
                NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1)
        }
        let returned = try surface.words()
        XCTAssertTrue(returned.contains("departure board"), returned)
        XCTAssertTrue(returned.contains("ferry bell"), returned)
        XCTAssertTrue(played.requests.isEmpty, "Browsing must never prepare playback")

        let beforeMark = Date()
        try surface.trigger("live-mark", in: window)
        try await surface.wait("the main reader's Mark button creates its timeline entry") { !markers.isSaving && markers.undoMarker != nil }
        let marked = try XCTUnwrap(markers.undoMarker)
        let persistedMark = try await markerStore.marker(id: marked.id)
        XCTAssertEqual(persistedMark?.nativeStoreID, storeID)
        XCTAssertGreaterThanOrEqual(marked.anchoredAt, beforeMark.addingTimeInterval(-0.01))
        XCTAssertLessThanOrEqual(marked.anchoredAt, Date())
        XCTAssertTrue(surface.hasControl("live-details"), "Marking must keep the reader in the conversation")

        // Retained recordings, including those with no words, remain reachable from the page.
        try surface.trigger("live-details", in: window)
        window.setContentSize(desktop)
        try await surface.wait("detailed recording controls mount") {
            surface.hasControl("live-back-to-conversation") && waitingRun(in: model).map(surface.hasControl) == true
        }
        let waiting = try XCTUnwrap(waitingRun(in: model))
        try surface.trigger(waiting, in: window)
        try await surface.wait("the pending microphone recording can be inspected individually") {
            surface.allNativeRowIDs.contains("recording:microphone:\(ReadingFixture.pendingID)")
        }
        let frame = FrameReference(id: .init(value: 42), timestamp: recordingTime,
            segmentID: .init(value: 100), frameIndexInSegment: 0,
            metadata: .init(appBundleID: "test.reading", appName: "Authored", windowName: "Fictional tide chart"))
        await fixture.setScreen(.init(value: .init(frame: frame, videoInfo: nil), sourceGeneration: "authored"))
        await model.refresh(forceAfterJoin: true)
        let oldRevision = model.sourceInvalidationRevision
        await fixture.setScreen(nil)
        changes.invalidate(.init(.init(targets: [.frame(frame.id.value)])))
        try await surface.wait("retiring a screen preserves the recording disclosure") {
            model.sourceInvalidationRevision != oldRevision && model.screens.isEmpty &&
                surface.allNativeRowIDs.contains("recording:microphone:\(ReadingFixture.pendingID)")
        }
        try surface.trigger("live-back-to-conversation", in: window)
        try await surface.wait("the single transcript is restored") { surface.hasControl("live-details") }
        if !model.followingLive { try surface.trigger("live-return-to-live", in: window) }
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("the arrival can be played from its own words") {
            model.followingLive && model.presentationReady && !model.isLoading &&
                surface.hasControl("live-play-recording:system:\(ReadingFixture.arrivalID)")
        }
        let arrival = try XCTUnwrap(model.transcripts.first { $0.id == ReadingFixture.arrivalID })
        let current = await model.validateForAction([arrival])
        XCTAssertTrue(current, "The arrival is still an authorised saved recording")
        try surface.trigger("live-play-recording:system:\(ReadingFixture.arrivalID)", in: window)
        try await surface.wait("the recording reaches its real AAC media", diagnostics: {
            "playback=\(playback.state.phase), requests=\(played.requests.map(\.id)), outcomes=\(played.outcomes), ready=\(model.presentationReady), revision=\(model.requestRevision)"
        }) { played.clip != nil }
        XCTAssertEqual(played.requests, [TranscriptAudioRequest(transcription: arrival)])
        let clip = try XCTUnwrap(played.clip)
        XCTAssertEqual(clip.url.standardizedFileURL, scratch.appendingPathComponent(try XCTUnwrap(arrival.audioPath)).standardizedFileURL)
        XCTAssertEqual(clip.startTime, 0, accuracy: 0.002)
        XCTAssertEqual(clip.endTime, arrival.endTime.timeIntervalSince(arrival.startTime), accuracy: 0.02)
        #endif
    }

    func testQuietCaptureDoesNotTurnAQueueIntoAnAlarm() async throws {
        let health = ReadingHealthFixture()
        var listening = LiveTranscriptionSnapshot()
        listening.enabled = true
        listening.sources = [.microphone: .init(source: .microphone, state: .listening)]
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        writer.yield(listening)
        defer { writer.finish() }
        let conversation = LiveConversationModel(subscribe: { updates }, readHealth: { await health.read() })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: [], nextCursor: nil) },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, conversation: conversation)
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback, isActive: true, isRecording: true,
            validateScreen: { _ in false }, openEvidence: { _ in XCTFail("Quiet capture cannot open recorded evidence") })
        _ = NSApplication.shared
        let controller = NSHostingController(rootView: view.padding(12).environment(\.colorScheme, .dark))
        let size = NSSize(width: 640, height: 440)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            model.setActive(false); conversation.setActive(false); evidence.closeEvidence(); playback.stop(reason: .closed)
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil; window.close()
        }
        conversation.setActive(true)
        model.setActive(true)
        await model.refresh(forceAfterJoin: true)
        let surface = ReadingSurface(host: controller.view)
        try await surface.wait("quiet microphone capture and its independent worker state") {
            guard model.presentationReady, conversation.snapshot?.enabled == true,
                  conversation.health?.pendingBySource[.microphone] == 500 else { return false }
            return try surface.words().contains("listening for words")
        }
        let quiet = try surface.words()
        XCTAssertTrue(quiet.contains("listening for words"), quiet)
        XCTAssertFalse(quiet.contains("needs attention"), quiet)
        XCTAssertFalse(quiet.contains("500"), quiet)
        let failureStart = ContinuousClock.now
        await health.failWorker()
        var fault = ""
        try await surface.wait("only a real quality-worker fault surfaces in the reader") {
            guard conversation.health?.qualityWorkerNeedsAttention == true else { return false }
            fault = try surface.words()
            return fault.contains("transcription needs attention")
        }
        XCTAssertLessThan(ContinuousClock.now - failureStart, .seconds(5), "Measure rendered words, including UI delivery")
        XCTAssertTrue(fault.contains("transcription needs attention"), fault)
        XCTAssertTrue(fault.contains("listening for words"), "Capture continues independently of the quality worker. \(fault)")
        XCTAssertFalse(fault.contains("runtime mismatch"), fault)

        // A phone exchange can fit several short replies into a single saved recording window.
        // The floating panel has room for three; every utterance belongs in the conversation.
        let phrases = ["Open the map.", "Found it.", "Search the coast.", "Which inlet?", "Pelican Bay.", "Got the route."]
        let start = Date()
        for (offset, source) in [AudioSource.microphone, .system].enumerated() {
            let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: start)
            let spans = stride(from: offset, to: phrases.count, by: 2).map { index in
                VoiceRecognitionUpdate(source: identity, startSample: Int64(index) * 16_000, endSample: Int64(index + 1) * 16_000,
                    text: phrases[index], tokens: [], isFinal: false, previewTraceID: UUID())
            }
            listening.sources[source] = .init(source: source, state: .listening, spans: spans)
        }
        window.setContentSize(.init(width: 640, height: 760))
        writer.yield(listening)
        try await surface.wait("all six unsaved passages are present in the reading document") { surface.conversationRows.count == 6 }
        XCTAssertTrue(model.transcripts.isEmpty)
        let actualWords = try surface.words()
        for phrase in phrases { XCTAssertTrue(actualWords.contains(phrase.lowercased()), actualWords) }
        let captionWords = LiveConversationLine.recent(in: conversation.snapshot).map(\.update.text)
        XCTAssertEqual(captionWords, Array(phrases.suffix(3).reversed()))

        let ids = surface.conversationRows.map(\.id)
        try XCTUnwrap(surface.activeObserver?.onScroll)()
        try await surface.wait("reading intent pins the uncommitted conversation") { !model.followingLive }
        let mic = try XCTUnwrap(listening.sources[.microphone]?.spans.first?.source)
        listening.sources[.microphone]?.spans.append(.init(source: mic, startSample: 128_000, endSample: 144_000,
            text: "Turn north here.", tokens: [], isFinal: false, previewTraceID: UUID()))
        writer.yield(listening)
        try await surface.wait("new speech has reached the live subscriber") { conversation.snapshot == listening }
        XCTAssertEqual(surface.conversationRows.map(\.id), ids, "New words must not push authorised utterances off a pinned page")
        XCTAssertFalse(try surface.words().contains("turn north here"))
        listening.sources[.microphone]?.spans.removeFirst()
        writer.yield(listening)
        try await surface.wait("a withdrawn preview is removed even while pinned") { surface.conversationRows.count == 5 }
        let afterWithdrawal = try surface.words()
        XCTAssertFalse(afterWithdrawal.contains("open the map"), afterWithdrawal)
        XCTAssertTrue(afterWithdrawal.contains("found it"), afterWithdrawal)
    }

    func testLiveWordsSurviveSavedHistoryFailureAndRetry() async throws {
        let now = Date().addingTimeInterval(-10)
        let history = ReadingHistoryFault(at: now.addingTimeInterval(-45))
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 96_000, sampleRate: 16_000, approximateOrigin: now)
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Keep a distinct leading word for the full-window Vision check. A
        // solitary capital I beside a numeric timestamp can be read as 1.
        let utterance = "We can see the lighthouse."
        writer.yield(ReadingFixture.snapshot(utterance, source: .microphone, identity: identity, storeID: UUID()))
        defer { writer.finish() }
        let live = LiveConversationModel(subscribe: { updates })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in try await history.page() },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, conversation: live)
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback, isActive: true, isRecording: true,
            validateScreen: { _ in false }, openEvidence: { _ in XCTFail("Retry must stay in the conversation") })
        _ = NSApplication.shared
        let content = view.padding(12).environment(\.colorScheme, .dark)
        #if DEBUG
        let controller = NSHostingController(rootView: content.environment(\.observesTranscriptControlActions, true))
        #else
        let controller = NSHostingController(rootView: content)
        #endif
        let size = NSSize(width: 700, height: 520)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            model.setActive(false); live.setActive(false); evidence.closeEvidence(); playback.stop(reason: .closed)
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil; window.close()
        }
        model.setActive(true); live.setActive(true)
        await model.refresh(forceAfterJoin: true)
        let surface = ReadingSurface(host: controller.view)
        try await surface.wait("live words despite an unavailable history page") { model.audioError != nil && surface.conversationRows.count == 1 }
        let failure = try surface.words()
        XCTAssertTrue(failure.contains("saved conversation could not be refreshed"), failure)
        XCTAssertEqual(model.conversationReading.rows(live: LiveConversationLine.conversation(in: live.snapshot)).first?.text, utterance)
        XCTAssertTrue(failure.contains("we can see the lighthouse"), failure)
        let original = try XCTUnwrap(surface.conversationRows.first?.id)
        #if DEBUG
        await history.recover()
        try surface.trigger("live-retry-history", in: window)
        try await surface.wait("the mounted retry button restores recorded words") { model.audioError == nil && surface.conversationRows.count == 2 }
        let recovered = try surface.words()
        XCTAssertTrue(recovered.contains("we reached the harbour"), recovered)
        XCTAssertEqual(model.conversationReading.rows(live: LiveConversationLine.conversation(in: live.snapshot)).first?.text, utterance)
        XCTAssertTrue(recovered.contains("we can see the lighthouse"), recovered)
        XCTAssertEqual(surface.conversationRows.first?.id, original)
        XCTAssertFalse(recovered.contains("could not be refreshed"), recovered)
        #endif
    }

    func testReadingKeepsUnverifiedOverlapAndPlaysAnExactInputAlternatesOwnAAC() async throws {
        let store = UUID(), generation = UUID(), continuity = UUID()
        let origin = Date().addingTimeInterval(-200)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-overlap-reading-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = AudioSegmentWriter(storageRoot: root)
        var recordings: [AudioTranscription] = [], anchors: [Int64: ConversationAudioAnchor] = [:]
        let scripts = ["Please label the transcript more than one.", "Please label the transcript more than once.",
                       "The kettle is ready when the lanterns flicker beside the empty garden gate.",
                       "When the lanterns flicker beside the empty garden gate. Bring the blue blanket."]
        let exactInput: Range<Int64> = 182_000..<224_000
        for (index, words) in scripts.enumerated() {
            let start = Int64([0, 160_080, 1_600_000, 1_760_080][index])
            let id = Int64(index + 1), count: Int64 = 240_080
            let clip = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: start,
                                               sampleCount: count, sampleRate: 16_000, approximateOrigin: origin)
            let at = origin.addingTimeInterval(Double(start) / 16_000), end = at.addingTimeInterval(Double(count) / 16_000)
            let path: String
            if id == 2 {
                let tone = (0..<Int(count)).map { Int16(sin(Double($0) * 2 * .pi * 440 / 16_000) * 3_000) }
                path = try await writer.writeFullBatch(audioData: tone.withUnsafeBytes { Data($0) }, timestamp: at, source: .microphone).filePath
            } else { path = "audio/authored-\(id).m4a" }
            recordings.append(.init(id: id, sessionID: nil, text: words, startTime: at, endTime: end, source: .microphone,
                                    confidence: nil, createdAt: end, audioPath: path, batchAudioPath: path))
            let ranges = index < 2 ? [exactInput] : []
            anchors[id] = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: clip,
                samples: ranges.first ?? start..<(start + count), recognisedRanges: ranges, sentencePosition: .only))
        }
        let page = AudioContextPage(entries: recordings.reversed(), nextCursor: nil)
        let byID = Dictionary(uniqueKeysWithValues: recordings.map { ($0.id, $0) }), savedAnchors = anchors
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in page }, loadScreens: { _ in .init(rows: [], hasMore: false) },
            readEntry: { byID[$0] }, readConversationSources: { _ in (store, savedAnchors) })
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let played = ReadingPlaybackWitness()
        let playback = TranscriptAudioPlayback(resolve: { request in
            await played.requested(request)
            let clip = try await TranscriptAudioFileResolver.resolve(request: request, storageRoot: root)
            await played.resolved(clip)
            return clip
        }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback, isActive: true, isRecording: true,
            validateScreen: { _ in false }, openEvidence: { _ in XCTFail("Reading a recording should stay in the conversation") })
        _ = NSApplication.shared
        let content = view.padding(16).environment(\.colorScheme, .dark)
        #if DEBUG
        let controller = NSHostingController(rootView: content.environment(\.observesTranscriptControlActions, true))
        #else
        let controller = NSHostingController(rootView: content)
        #endif
        let size = NSSize(width: 980, height: 760)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            model.setActive(false); playback.stop(reason: .closed); evidence.closeEvidence()
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil; window.close()
        }
        let surface = ReadingSurface(host: controller.view)
        model.setActive(true)
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("three conversation paragraphs represent four recording files") {
            model.presentationReady && surface.conversationRows.count == 3
        }
        let words = try surface.words()
        XCTAssertEqual(words.components(separatedBy: "beside the empty garden gate").count - 1, 2, words)
        XCTAssertTrue(words.contains("bring the blue blanket"), words)
        XCTAssertTrue(words.contains("overlapping recordings") && words.contains("other ending") && words.contains("once"), words)
        #if DEBUG
        let ending = try XCTUnwrap(model.conversationReading.rows(live: []).flatMap(\.alternatives).first { $0.otherEnding != nil })
        try surface.trigger("live-play-\(ending.passage.id)", in: window)
        try await surface.wait("the alternate ending opens its separate AAC") { played.clip != nil }
        XCTAssertEqual(played.requests.map(\.id), [2])
        let path = try XCTUnwrap(recordings.first { $0.id == 2 }?.audioPath)
        XCTAssertEqual(played.clip?.url.lastPathComponent, path.split(separator: "/").last.map(String.init))
        #endif
    }

    private func waitingRun(in model: LiveContextWorkspaceModel) -> String? {
        model.transcriptFeed.rows.compactMap { row -> String? in
            guard case .waiting(let run) = row, run.recordings.contains(where: { $0.id == ReadingFixture.pendingID }) else { return nil }
            return run.id
        }.first
    }

    private func assertConversationOnly(_ words: String, file: StaticString = #filePath, line: UInt = #line) {
        for technical in ["text not ready", "text pending", "saved recording", "waiting for words", "for review",
                          "preparation details", "speaker unassigned", "speakers unassigned", "fast microphone drafts",
                          "latest saved words", "microphone drafts", "refined", "398", "queue checked", "pass 1", "pass 2"] {
            XCTAssertFalse(words.contains(technical), "Unexpected in ordinary reading: \(technical). Rendered: \(words)", file: file, line: line)
        }
    }
}

/// The test cannot order a window, activate the app, move the pointer or send keyboard events.
@MainActor
final class HiddenTranscriptWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        guard place == .out else { XCTFail("Offscreen verification must never show a window"); return }
        super.order(place, relativeTo: otherWin)
    }
}

@MainActor
struct ReadingSurface {
    let host: NSView

    var activeObserver: LiveContextScrollInteractionObserver.ObserverView? {
        LiveContextNativeViewTests.nativeDescendants(host)
            .compactMap { $0 as? LiveContextScrollInteractionObserver.ObserverView }.first { $0.isActive() }
    }

    var transcriptScroll: NSScrollView? {
        LiveContextNativeViewTests.nativeDescendants(host)
            .compactMap { $0 as? NSScrollView }
            .first { !$0.isHiddenOrHasHiddenAncestor && NativeLiveTranscriptGeometry.renderedRows(in: $0) != nil }
    }

    var conversationRows: [NativeLiveTranscriptGeometry.Row] {
        transcriptScroll.flatMap(NativeLiveTranscriptGeometry.renderedRows(in:)) ?? []
    }

    var allNativeRowIDs: [String] {
        LiveContextNativeViewTests.nativeDescendants(host)
            .compactMap { $0 as? LiveContextTranscriptRowIdentity.MarkerView }
            .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }.map(\.rowID)
    }

    struct ConversationLayout: Equatable {
        struct Row: Equatable {
            let id: String
            let documentFrame: NSRect
            let clipFrame: NSRect
        }

        let rows: [Row]
        let clipBounds: NSRect
        let documentBounds: NSRect
        let documentVisibleRect: NSRect
        let firstVisibleID: String?
        let firstVisibleOffset: CGFloat?

        var diagnostics: String {
            let frames = rows.map { "\($0.id): document \($0.documentFrame), clip \($0.clipFrame)" }
            return "Clip: \(clipBounds). Document: \(documentBounds). Visible: \(documentVisibleRect). " +
                "First visible: \(firstVisibleID ?? "none"), offset: \(String(describing: firstVisibleOffset)). Rows: \(frames)"
        }
    }

    private func conversationLayout() -> ConversationLayout? {
        guard let scroll = transcriptScroll, let document = scroll.documentView,
              let rendered = NativeLiveTranscriptGeometry.renderedRows(in: scroll) else { return nil }
        let clip = scroll.contentView
        let visible = scroll.documentVisibleRect
        let anchor = NativeLiveTranscriptGeometry.anchor(in: scroll, expectedIDs: rendered.map(\.id))
        let rows = rendered.map {
            ConversationLayout.Row(id: $0.id, documentFrame: $0.frame, clipFrame: clip.convert($0.frame, from: document))
        }
        return .init(rows: rows, clipBounds: clip.bounds, documentBounds: document.bounds,
                     documentVisibleRect: visible, firstVisibleID: anchor?.itemID, firstVisibleOffset: anchor?.offsetY)
    }

    func settledConversationLayout(expectedIDs: [String]) async throws -> (layout: ConversationLayout?, samples: Int) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var latest: ConversationLayout?
        var samples = 0
        repeat {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let current = conversationLayout()
            if let current {
                let resized = current.clipBounds.height >= 760 && current.rows.map(\.id) == expectedIDs
                samples = resized ? (current == latest ? samples + 1 : 1) : 0
                latest = current
                if samples == 3 { break }
            } else {
                samples = 0
            }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        return (latest, samples)
    }

    func wait(_ description: String, diagnostics: () -> String = { "" }, until condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        XCTFail("Timed out waiting for \(description). \(diagnostics()) Rendered words: \((try? words()) ?? "unavailable")")
        throw ReadingFixtureError.presentation
    }

    func expectPassage(_ id: String, containing words: String, excluding oldWords: String) async throws {
        try await wait("revised words on \(id)") {
            guard let scroll = transcriptScroll, let row = conversationRows.first(where: { $0.id == id }) else { return false }
            let rendered = try self.words(in: row, scroll: scroll)
            return rendered.contains(words) && !rendered.contains(oldWords)
        }
    }

    private func bitmap(in rect: NSRect) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
        host.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    func words() throws -> String { try recognisedWords(in: bitmap(in: host.bounds)) }

    func words(in row: NativeLiveTranscriptGeometry.Row, scroll: NSScrollView) throws -> String {
        let document = try XCTUnwrap(scroll.documentView)
        let visiblePart = row.frame.intersection(scroll.documentVisibleRect)
        let region = host.convert(visiblePart, from: document).intersection(host.bounds).integral
        guard !region.isNull, !region.isEmpty else { throw ReadingFixtureError.presentation }
        return try recognisedWords(in: bitmap(in: region))
    }

    // Read the actual pixels of the offscreen NSHostingController. Native controls stay inert.
    private func recognisedWords(in bitmap: NSBitmapImageRep) throws -> String {
        let image = try XCTUnwrap(bitmap.cgImage)
        do {
            return try recognise(image)
        } catch {
            // Never turn an OCR failure into a "microphone timeout". Check
            // the same request on a static authored image, then fail the test
            // regardless of the control result. Do not log screenshot text.
            let failure = error as NSError
            let control = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("docs/fixtures/progressive-recall/phase2d/04-cedar-approved.jpeg")
            var result = "control image unavailable"
            if let source = CGImageSourceCreateWithURL(control as CFURL, nil),
               let known = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                do { result = try recognise(known).isEmpty ? "no text" : "recognised text" }
                catch {
                    let other = error as NSError
                    result = "\(other.domain) \(other.code)"
                }
            }
            // XCTest can attribute the throw to a later framework cleanup.
            // Leave the two content-free outcomes together before unwinding.
            print("READING_OCR_ERROR surface=\(failure.domain) \(failure.code) control=\(result)")
            throw error
        }
    }

    private func recognise(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased()
    }

    #if DEBUG
    private func witness(_ id: String) -> TranscriptControlActionWitness.WitnessView? {
        LiveContextNativeViewTests.nativeDescendants(host)
            .compactMap { $0 as? TranscriptControlActionWitness.WitnessView }
            .first { $0.controlID == id && $0.window === host.window && !$0.isHiddenOrHasHiddenAncestor }
    }

    func hasControl(_ id: String) -> Bool { witness(id)?.controlAction != nil }

    func trigger(_ id: String, in window: NSWindow) throws {
        let action = try XCTUnwrap(witness(id)?.controlAction, "The mounted button must supply its production action: \(id)")
        action()
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(NSApp.isActive)
    }
    #endif

    func exportIfRequested(_ filename: String) throws {
        guard let path = ProcessInfo.processInfo.environment["RETRACE_LIVE_TRANSCRIPT_RENDER_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let roots = [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/private/tmp")]
        guard roots.contains(where: { directory.path.hasPrefix($0.standardizedFileURL.resolvingSymlinksInPath().path + "/") }),
              try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw ReadingFixtureError.exportDirectory }
        let image = try bitmap(in: host.bounds)
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(host.bounds.width))
        XCTAssertGreaterThan(png.count, 18_000, "The fixture should contain a legible native conversation")
        try png.write(to: directory.appendingPathComponent(filename), options: .atomic)
    }
}

private enum ReadingFixtureError: Error { case presentation, exportDirectory }

@MainActor
private final class ReadingPlaybackWitness {
    private(set) var requests: [TranscriptAudioRequest] = []
    private(set) var clip: TranscriptAudioClip?
    var outcomes: [String] = []

    func requested(_ request: TranscriptAudioRequest) { requests.append(request) }
    func resolved(_ value: TranscriptAudioClip) { clip = value }
}

private actor ReadingHistoryFault {
    private let row: AudioTranscription
    private var available = false

    init(at date: Date) {
        row = .init(id: 5, sessionID: nil, text: "We reached the harbour.", startTime: date, endTime: date.addingTimeInterval(3),
            source: .system, confidence: nil, createdAt: date, transcriptStatus: "transcribed", transcriptionPass: 1)
    }

    func recover() { available = true }
    func page() throws -> AudioContextPage {
        guard available else { throw AudioContextReadError.budgetExceeded }
        return .init(entries: [row], nextCursor: nil)
    }
}

private actor ReadingHealthFixture {
    private var failed = false
    func failWorker() { failed = true }
    func read() -> LiveAudioHealthSnapshot {
        let now = Date()
        return .init(runtime: .init(microphone: .init(.running, lastSampleAt: now), systemAudio: .init(.running, lastSampleAt: now)),
            microphoneLastSavedAt: now, systemLastSavedAt: now, workerNotice: failed ? "Runtime mismatch" : "Waiting for work",
            qualityWorkerNeedsAttention: failed, pendingBySource: [.microphone: 500])
    }
}

private actor ReadingFixture {
    static let newestID: Int64 = 30
    static let arrivalID: Int64 = 32
    static let pendingID: Int64 = 29
    let storeID: UUID
    let preview: LiveTranscriptionSnapshot
    let nextPreview: LiveTranscriptionSnapshot
    private let time: Date
    private let latest: AudioTranscription
    private let identity: LiveAudioSampleIdentity
    private var entries: [AudioTranscription]
    private var speakers: [CompanionSpeakerPresentation]
    private var screen: DashboardScreenshotRow?

    init(time: Date) throws {
        self.time = time
        let storeID = UUID()
        self.storeID = storeID
        let newest = Self.recording(id: Self.newestID, source: .microphone, start: time, words: "Meet at the west pier.")
        latest = newest
        let identity = Self.identity(for: newest)
        self.identity = identity
        preview = Self.snapshot("Meet at the west pear.", source: .microphone, identity: identity, storeID: storeID)
        let arrival = Self.recording(id: Self.arrivalID + 1, source: .microphone, start: time.addingTimeInterval(35), words: "")
        nextPreview = Self.snapshot("I can hear the ferry bell.", source: .microphone, identity: Self.identity(for: arrival), storeID: storeID)

        // All names, speech and recording times are authored here. No production transcript is read.
        let dialogue: [(AudioSource, String, String)] = [
            (.system, "Miles Tan", "I’ll tell the guides where to meet us. They can bring the printed tide chart."),
            (.microphone, "Eli Hart", "The boardwalk stays level all the way to the lookout."),
            (.system, "Miles Tan", "That sounds good. My only concern was getting the first group down those steps."),
            (.microphone, "Eli Hart", "Let’s take the coastal walk before lunch while the tide is out."),
            (.system, "Miles Tan", "Eight students have booked. Two more families are waiting for a place."),
            (.microphone, "Eli Hart", "We can split the group at the lighthouse and meet again for lunch."),
            (.system, "Miles Tan", "I’ll check whether the smaller ferry has room for the field kit."),
            (.microphone, "Eli Hart", "Bring the folding table too. We’ll need somewhere to lay out the charts.")
        ]
        var recorded: [AudioTranscription] = [Self.recording(id: Self.pendingID, source: .microphone,
            start: time.addingTimeInterval(-16), words: "")]
        var prepared: [CompanionSpeakerPresentation] = []
        for (index, passage) in dialogue.enumerated() {
            let row = Self.recording(id: 20 - Int64(index), source: passage.0, start: time.addingTimeInterval(Double(-42 - 23 * index)), words: passage.2)
            recorded.append(row)
            prepared.append(try Self.named(row, identity: Self.identity(for: row), name: passage.1, words: passage.2, storeID: storeID))
        }
        entries = recorded
        speakers = prepared
    }

    func commitNewestWords() { entries.insert(latest, at: 0) }
    func refineNewestWords() throws {
        speakers.insert(try Self.named(latest, identity: identity, name: "Nina Reed", words: "Meet at the West Pier before eight.", storeID: storeID), at: 0)
    }
    func addArrival(in root: URL) async throws {
        let start = time.addingTimeInterval(19)
        let samples = (0..<96_000).map { Int16(sin(Double($0) * 2 * .pi * 440 / 16_000) * 4_000) }
        let media = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: samples.withUnsafeBytes { Data($0) },
            timestamp: start, source: .system)
        entries.insert(Self.recording(id: Self.arrivalID, source: .system, start: start,
            words: "The departure board has just been updated.", mediaPath: media.filePath), at: 0)
    }

    func page() -> AudioContextPage { .init(entries: entries, nextCursor: nil) }
    func row(_ id: Int64) -> AudioTranscription? { entries.first { $0.id == id } }
    func speakerPage() -> CompanionSpeakerPage { .init(items: speakers, nextCursor: nil, incomplete: false) }
    func speaker(_ job: String) -> CompanionSpeakerPresentation? { speakers.first { $0.jobID == job } }
    func anchors(for rows: [AudioTranscription]) -> [Int64: ConversationAudioAnchor] {
        guard rows.contains(where: { $0.id == latest.id }),
              let anchor = ConversationAudioAnchor(storeID: storeID, source: latest.source, identity: identity,
                  samples: identity.startSample..<(identity.startSample + identity.sampleCount)) else { return [:] }
        return [latest.id: anchor]
    }
    func setScreen(_ value: DashboardScreenshotRow?) { screen = value }
    func screenPage() -> LiveContextScreenPage { .init(rows: screen.map { [$0] } ?? [], hasMore: false) }

    private static func recording(id: Int64, source: AudioSource, start: Date, words: String, mediaPath: String? = nil) -> AudioTranscription {
        let path = mediaPath ?? "audio/authored-reading-\(id).m4a"
        return .init(id: id, sessionID: nil, text: words, startTime: start, endTime: start.addingTimeInterval(6),
            source: source, confidence: nil, createdAt: start.addingTimeInterval(6), audioPath: path, batchAudioPath: path,
            transcriptStatus: words.isEmpty ? "pending" : "transcribed", transcriptionPass: 1)
    }

    private static func identity(for row: AudioTranscription) -> LiveAudioSampleIdentity {
        .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0, sampleCount: 96_000,
            sampleRate: 16_000, approximateOrigin: row.startTime)
    }

    fileprivate static func snapshot(_ words: String, source: AudioSource, identity: LiveAudioSampleIdentity, storeID: UUID) -> LiveTranscriptionSnapshot {
        let update = VoiceRecognitionUpdate(source: identity, startSample: 0, endSample: 96_000, text: words, tokens: [],
            isFinal: false, previewTraceID: UUID())
        var snapshot = LiveTranscriptionSnapshot()
        snapshot.enabled = true
        snapshot.nativeStoreID = storeID
        snapshot.sources = [.microphone: .init(source: .microphone, state: .listening), .system: .init(source: .system, state: .listening)]
        snapshot.sources[source] = .init(source: source, state: .listening, spans: [update])
        return snapshot
    }

    private static func named(_ row: AudioTranscription, identity: LiveAudioSampleIdentity, name: String,
                              words: String, storeID: UUID) throws -> CompanionSpeakerPresentation {
        let job = CompanionWire.digest(Data("authored-pier-walk-\(row.id)".utf8))
        let person = job + ":cluster:1"
        let turn = CompanionSpeakerTurn(start: 0, end: 6, text: words, speakerID: person, speakerLabel: "Speaker 1", speakerStatus: .unknown)
        let enhancement = CompanionSpeakerEnrichment(sourceIdentity: identity, firstPassSHA256: CompanionWire.digest(Data(row.text.utf8)),
            enhancedText: words, turns: [turn], automaticNamesCalibrated: false, modelFingerprint: String(repeating: "c", count: 64), source: row.source)
        let correction = CompanionSpeakerCorrection(nativeStoreID: storeID, speakerID: person, sourceIdentity: identity,
            revision: UUID(), displayName: name, personID: nil, updatedAt: row.endTime)
        return .init(jobID: job, nativeStoreID: storeID, firstPassText: row.text, enhancement: enhancement, corrections: [correction],
            firstPassSourceIdentity: identity, firstPassReferences: [try CompanionTranscriptSnapshot.reference(for: row, nativeStoreID: storeID)],
            turnReferences: [.init(nativeStoreID: storeID, jobID: job, resultSHA256: CompanionWire.digest(Data(words.utf8)), turnIndex: 0,
                correctionRevision: correction.revision)])
    }
}
