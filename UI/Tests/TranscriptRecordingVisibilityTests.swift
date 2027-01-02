import AVFoundation
import App
import AppKit
import CryptoKit
import XCTest
import Database
import Shared
import Storage
@testable import Retrace

@MainActor
final class TranscriptRecordingVisibilityTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testEightPendingRecordingsKeepQuietAudioDistinctAndExcludeNoOriginal() throws {
        let saved: [AudioTranscription] = (0..<8).map { step in
            let start = base.addingTimeInterval(10 * Double(step))
            return .init(id: Int64(step + 1), sessionID: nil, text: "", startTime: start,
                endTime: start.addingTimeInterval(15), source: .microphone, confidence: nil, createdAt: start,
                audioPath: "audio/batch_\(step)_microphone_test.m4a", transcriptStatus: "pending",
                qualityFlags: [0, 5, 6, 7].contains(step) ? AudioPreparationMetadata.lowEnergyPending : nil)
        }
        let counts = try RecordingCounts(saved)
        XCTAssertEqual(TranscriptPresentationPolicy.recordingSummary(counts),
                       "0 with words · 4 awaiting first text · 4 likely quiet")
        XCTAssertEqual(TranscriptPresentationPolicy.presentationRows(from: saved).map(\.id),
                       saved.map(\.id))
    }

    func testTimelinePanelOrdersNewestFirstAndIdentifiesOverlappingTracks() {
        let earlier = timelineRow(1, from: -10, to: 5)
        let mic = timelineRow(2, from: -2, to: 5)
        let mac = timelineRow(3, from: -2, to: 5, source: .system)
        let later = timelineRow(4, from: 8, to: 10)
        let items = TranscriptPanelItem.make(recordings: [mic, later, mac, earlier], speakers: [], timestamp: base)
        let ids = [later, mac, mic, earlier].map { PreparedTranscriptItem.recording($0).id }
        XCTAssertEqual(items.map(\.id), ids)

        let selection = TranscriptTimelineSelection(items: items, at: base)
        XCTAssertEqual(selection.insertionIndex, 1)
        XCTAssertEqual(selection.matchingIDs, Set(ids.dropFirst()))
        XCTAssertEqual(selection.ranges, [TranscriptTimeRange(mic), TranscriptTimeRange(mac)])
    }

    func testTimelineCueSitsInChronologicalGapWithoutHighlightingAnAdjacentRecording() {
        let older = timelineRow(1, from: -10, to: 0)
        let newer = timelineRow(2, from: 2, to: 6)
        let items = TranscriptPanelItem.make(recordings: [older, newer], speakers: [], timestamp: base)
        let gap = TranscriptTimelineSelection(items: items, at: base)
        XCTAssertEqual(gap.insertionIndex, 1)
        XCTAssertTrue(gap.matchingIDs.isEmpty)
        XCTAssertTrue(gap.ranges.isEmpty)
        XCTAssertEqual(TranscriptTimelineSelection(items: items, at: base.addingTimeInterval(8)).insertionIndex, 0)
        XCTAssertEqual(TranscriptTimelineSelection(items: items, at: base.addingTimeInterval(-12)).insertionIndex, 2)
    }

    func testCollapsedAmbientRowMatchesOnlyItsMembersAndRetainsBothTracks() {
        let olderMic = timelineRow(1, from: -6, to: -4, text: "[typing]", path: nil)
        let newerMic = timelineRow(2, from: 1, to: 4, text: "[typing]", path: nil)
        let mac = timelineRow(3, from: 2, to: 5, source: .system, text: "[typing]", path: nil)
        let items = TranscriptPanelItem.make(recordings: [newerMic, olderMic, mac], speakers: [], timestamp: base)
        XCTAssertEqual(items.map(\.id), [mac, olderMic].map { PreparedTranscriptItem.recording($0).id })
        XCTAssertTrue(TranscriptTimelineSelection(items: items, at: base).ranges.isEmpty)
        let overlap = TranscriptTimelineSelection(items: items, at: base.addingTimeInterval(3))
        XCTAssertEqual(overlap.matchingIDs, Set(items.map(\.id)))
        XCTAssertEqual(overlap.ranges, [TranscriptTimeRange(newerMic), TranscriptTimeRange(mac)])
    }

    func testTimelineCueUsesPreparedSpeakerPassageAndIndependentMacAudio() throws {
        let mic = timelineRow(1, from: -4, to: 4, text: "Stored microphone draft.")
        let mac = timelineRow(2, from: -2, to: 5, source: .system)
        let newer = timelineRow(3, from: 8, to: 9)
        let store = UUID(), generation = UUID()
        let identity = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: UUID(), startSample: 0,
            sampleCount: 128_000, sampleRate: 16_000, approximateOrigin: mic.startTime)
        let reference = try CompanionTranscriptSnapshot.reference(for: mic, nativeStoreID: store)
        let job = String(repeating: "a", count: 64), digest = String(repeating: "b", count: 64)
        let turn = CompanionSpeakerTurn(start: 3, end: 5, text: mic.text, speakerID: job + ":cluster:0",
            speakerLabel: "Speaker 1", speakerStatus: .unknown)
        let presentation = CompanionSpeakerPresentation(jobID: job, nativeStoreID: store, firstPassText: mic.text,
            enhancement: .init(sourceIdentity: identity, firstPassSHA256: digest, enhancedText: mic.text,
                turns: [turn], automaticNamesCalibrated: false, modelFingerprint: digest), corrections: [],
            firstPassReferences: [reference], turnReferences: [
                .init(nativeStoreID: store, jobID: job, resultSHA256: digest, turnIndex: 0, correctionRevision: nil)])
        let items = TranscriptPanelItem.make(recordings: [mic, mac, newer], speakers: [presentation], timestamp: base,
            recordingReferences: [reference])
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items.first?.id, PreparedTranscriptItem.recording(newer).id)
        let selection = TranscriptTimelineSelection(items: items, at: base)
        XCTAssertEqual(selection.insertionIndex, 1)
        let anchor = try XCTUnwrap(items.dropFirst(selection.insertionIndex).first)
        guard case .turn = anchor else { return XCTFail("Expected the cue by the covering speaker turn") }
        XCTAssertEqual(selection.matchingIDs, Set(items.dropFirst().map(\.id)))
        XCTAssertEqual(selection.ranges.map(\.source), [.microphone, .system])
        XCTAssertTrue(selection.ranges[0].isApproximate)
        XCTAssertEqual(selection.ranges[1], TranscriptTimeRange(mac))
    }

    func testTransitionToSentenceIDsAndExactSearchKeepScrollRequestsScoped() throws {
        _ = NSApplication.shared
        let pending = timelineRow(1, from: -10, to: 10)
        let firstSentence = timelineRow(2, from: -10, to: 0, text: "First sentence.")
        let currentSentence = timelineRow(3, from: 0, to: 10, text: "Second sentence.")
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in })
        defer { controller.hide(); controller.window?.close() }
        controller.show(transcriptions: [pending], timestamp: base)
        let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
        let initialRequest = try XCTUnwrap(content.rootView.timelineScrollRequest)
        XCTAssertEqual(TranscriptTimelineSelection(items: content.rootView.panelItems, at: base).matchingIDs,
                       [PreparedTranscriptItem.recording(pending).id])

        controller.show(transcriptions: [firstSentence, currentSentence], timestamp: base, bringToFront: false)
        XCTAssertEqual(content.rootView.timelineScrollRequest, initialRequest, "Refresh does not request another scroll")
        XCTAssertEqual(TranscriptTimelineSelection(items: content.rootView.panelItems, at: base).matchingIDs,
                       [PreparedTranscriptItem.recording(currentSentence).id])

        controller.showExactSearchResult(firstSentence)
        XCTAssertNil(content.rootView.timelineScrollRequest)
        XCTAssertEqual(content.rootView.transcriptions.map(\.id), [firstSentence.id])
        controller.show(transcriptions: [firstSentence, currentSentence], timestamp: base)
        let nextRequest = try XCTUnwrap(content.rootView.timelineScrollRequest)
        XCTAssertNotEqual(nextRequest, initialRequest)
        XCTAssertNil(playback.player)
    }

    func testRecordingSummaryGroupsBySourceAndOriginalPath() throws {
        func row(_ id: Int64, path: String?, batchPath: String? = nil, source: AudioSource = .microphone,
                 text: String = "", status: String = "pending", flags: String? = nil) -> AudioTranscription {
            .init(id: id, sessionID: nil, text: text, startTime: base, endTime: base.addingTimeInterval(3),
                  source: source, confidence: nil, createdAt: base, audioPath: path, batchAudioPath: batchPath,
                  transcriptStatus: status, qualityFlags: flags)
        }

        let batch = "audio/batch.m4a"
        let left = row(1, path: "audio/sentence1.m4a", batchPath: batch, text: "First sentence", status: "transcribed")
        let right = row(2, path: "audio/sentence2.m4a", batchPath: batch, text: "Second sentence", status: "transcribed")
        let queued = row(3, path: batch, source: .system)
        let stalePending = row(4, path: batch)
        let quiet = row(5, path: "audio/quiet.m4a", flags: AudioPreparationMetadata.lowEnergyPending)
        let probable = row(6, path: "audio/probable.m4a", text: "[silence]", status: "probable_silence")
        let blank = row(7, path: "audio/blank.m4a", status: "transcribed", flags: AudioPreparationMetadata.verifiedBlank)
        let malformed = row(8, path: "audio/../malformed.m4a")
        let unknown = row(9, path: "audio/unknown.m4a", status: "unknown")
        let failed = row(10, path: "audio/failed.m4a", text: "[decode_error]", status: "probable_silence")

        let repair = row(11, path: "audio/repair.m4a", status: "needs_repair")
        let reviewed = row(12, path: "audio/other.m4a", status: "needs_review")
        let counts = try RecordingCounts([left, right, queued, queued, stalePending,
            quiet, probable, blank, malformed, unknown, failed, repair, reviewed])
        XCTAssertEqual(counts.blank, 1)
        XCTAssertEqual(counts.noWords, 2)
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(repair), "Needs another pass")
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(reviewed), "No words saved")
        XCTAssertEqual(counts.withWords, 1)
        XCTAssertEqual(counts.awaiting, 1)
        XCTAssertEqual(counts.likelyQuiet, 2)
        XCTAssertEqual(TranscriptPresentationPolicy.recordingSummary(counts),
                       "1 with words · 1 awaiting first text · 2 likely quiet · 2 with no words saved · 1 verified blank")
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(queued), "Awaiting first text")
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(quiet), "Likely quiet · awaiting text")
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(probable), "Likely quiet")
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(blank), "Verified blank")
        XCTAssertNil(TranscriptPreparation.recordingWindowLabel(unknown))
        XCTAssertNil(TranscriptPreparation.recordingWindowLabel(failed))
    }

    func testSpeakerCoverageDoesNotClaimMissingResultsWithoutACursor() {
        XCTAssertNil(TranscriptPresentationPolicy.enrichmentNotice(hasCursor: false, isIncomplete: false))
        XCTAssertEqual(TranscriptPresentationPolicy.enrichmentNotice(hasCursor: false, isIncomplete: true),
                       "Speaker and quality coverage is unconfirmed.")
        XCTAssertEqual(TranscriptPresentationPolicy.enrichmentNotice(hasCursor: true, isIncomplete: true),
                       "More speaker and quality entries are available to check.")
    }

    func testFirstPassReferenceCandidatesRequireExactSavedRevisionAndTrack() throws {
        let store = UUID()
        let unrelated = (1...500).map { timelineRow(Int64($0), from: 0, to: 3, text: "Other recording.") }
        let match = timelineRow(501, from: 0, to: 3, text: "Original words.")
        let edited = timelineRow(502, from: 0, to: 3, text: "Updated words.")
        let original = timelineRow(502, from: 0, to: 3, text: "Original words.")
        let mac = timelineRow(503, from: 0, to: 3, source: .system, text: "Original words.")
        let mic = timelineRow(503, from: 0, to: 3, text: "Original words.")
        let pending = timelineRow(504, from: 0, to: 3)
        let laterPass = preparationRow(status: "transcribed", flags: nil, pass: 2)
        let rows = unrelated + [match, edited, mac, pending, laterPass]
        let matchingProof = try CompanionTranscriptSnapshot.recordingReference(for: match, nativeStoreID: store)
        let proofs = try [original, mic, pending, laterPass].map {
            try CompanionTranscriptSnapshot.recordingReference(for: $0, nativeStoreID: store)
        }
        XCTAssertTrue(TranscriptRecordingLoader.firstPassRows(in: rows, matching: []).isEmpty)
        XCTAssertTrue(TranscriptRecordingLoader.firstPassRows(in: rows, matching: proofs).isEmpty)
        XCTAssertEqual(TranscriptRecordingLoader.firstPassRows(in: rows, matching: proofs + [matchingProof, matchingProof]), [match])
    }

    func testPartialSpeakerCoverageDoesNotUseUpFirstPassReferenceBudget() throws {
        let store = UUID(), generation = UUID(), continuity = UUID()
        let rows = (1...501).map { timelineRow(Int64($0), from: 0, to: 3, text: "First pass.") }
        let proofs = try rows.map { try CompanionTranscriptSnapshot.recordingReference(for: $0, nativeStoreID: store) }
        func identity(_ count: Int64) -> LiveAudioSampleIdentity {
            LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: 0,
                sampleCount: count, sampleRate: 16_000, approximateOrigin: base)
        }
        let digest = String(repeating: "a", count: 64)
        func item(_ references: [V23TranscriptReference], duration: Int64, words: String) -> CompanionSpeakerPresentation {
            .init(jobID: UUID().uuidString, nativeStoreID: store, firstPassText: "First pass.",
                enhancement: .init(sourceIdentity: identity(duration), firstPassSHA256: digest,
                    enhancedText: words, turns: [], automaticNamesCalibrated: false, modelFingerprint: digest),
                corrections: [], firstPassSourceIdentity: identity(48_000), firstPassReferences: references)
        }
        let fragments = item(Array(proofs.prefix(500)), duration: 16_000, words: "Partial.")
        let complete = item([proofs[500]], duration: 48_000, words: "Complete.")
        let matches = TranscriptRecordingLoader.replacementReferences([fragments, complete], at: base)
        XCTAssertEqual(matches, [proofs[500]])
        XCTAssertEqual(TranscriptRecordingLoader.firstPassRows(in: rows, matching: matches), [rows[500]])
        let noWords = item([proofs[0]], duration: 48_000, words: "")
        XCTAssertTrue(TranscriptRecordingLoader.replacementReferences([noWords], at: base).isEmpty)
    }

    func testFirstPassReferenceCandidatesKeepPageOrderAndBoundTheRead() throws {
        let store = UUID()
        let rows = (1...501).reversed().map { timelineRow(Int64($0), from: 0, to: 3, text: "First pass.") }
        let proofs = try rows.reversed().map {
            try CompanionTranscriptSnapshot.recordingReference(for: $0, nativeStoreID: store)
        }
        let candidates = TranscriptRecordingLoader.firstPassRows(in: rows, matching: proofs)
        XCTAssertEqual(candidates.map(\.id), Array(rows.prefix(500)).map(\.id))
    }

    func testIntactDraftShowsWhatWasCheckedWithoutPromotingItsRevision() throws {
        let word = AudioPreparationMetadata.wordReview
        let request = AudioPreparationMetadata.contextRequested
        let context = AudioPreparationMetadata.contextReview
        let reviewed = "Reviewed · original draft kept"
        let awaitingContext = "Original draft kept · context check pending"
        for status in ["transcribed", "needs_review"] {
            let unreviewed = status == "transcribed" ? "Draft" : "Draft · improving text"
            for (flags, expected) in [
                (nil, unreviewed),
                ("before_\(word),\(word)_after", unreviewed),
                ("other,\(word),later", reviewed),
                ("\(word),\(request)_suffix", reviewed),
                ("\(word),\(request)", awaitingContext),
                ("\(word),\(request),fake_\(context)", awaitingContext),
                ("\(word),\(request),\(context)", reviewed),
                ("\(word),\(AudioPreparationMetadata.firstPassRepairPending)", unreviewed)
            ] as [(String?, String)] {
                let row = preparationRow(status: status, flags: flags)
                let presented = try XCTUnwrap(TranscriptPresentationPolicy.presentationRows(from: [row]).first)
                XCTAssertEqual(presented.textPreparationLabel, expected, "\(status), \(flags ?? "no flags")")
                XCTAssertEqual(TranscriptPreparation.label(row), expected)
                XCTAssertEqual(presented.displayText, row.text)
                XCTAssertEqual(TranscriptPreparation.revision(row)?.stage, .preview)
                XCTAssertEqual(TranscriptPreparation.revision(row)?.provisional, true)
            }
        }
    }

    func testReviewReceiptDoesNotDisguisePendingExcerptsOrRepairs() throws {
        let word = AudioPreparationMetadata.wordReview
        let excerpt = AudioPreparationMetadata.windowedExcerpt
        let reviewedExcerpt = AudioPreparationMetadata.reviewedWindowedExcerpt
        for (status, flags, expected) in [
            ("pending", excerpt, "Draft excerpt · full transcript pending"),
            ("needs_repair", excerpt, "Draft excerpt · full transcript being checked"),
            ("needs_review", reviewedExcerpt + "," + word, "Draft excerpt · no full transcript available"),
            ("needs_repair", word, "Draft · improving text")
        ] {
            let row = preparationRow(status: status, flags: flags)
            let presented = try XCTUnwrap(TranscriptPresentationPolicy.presentationRows(from: [row]).first)
            XCTAssertEqual(presented.textPreparationLabel, expected)
            XCTAssertEqual(TranscriptPreparation.label(row), expected)
        }
        let unsupported = preparationRow(status: "pending", flags: excerpt + "," + word)
        XCTAssertFalse(AudioPreparationMetadata.isWindowedExcerpt(unsupported.qualityFlags))
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(unsupported), "Text not ready — waiting for background processing")
        XCTAssertEqual(TranscriptPreparation.label(unsupported), "Draft · improving text")
    }

    func testLaterRefinedTextKeepsItsExistingPresentation() throws {
        for flags in [nil, AudioPreparationMetadata.wordReview] {
            let row = preparationRow(status: "transcribed", flags: flags, pass: 2)
            let presented = try XCTUnwrap(TranscriptPresentationPolicy.presentationRows(from: [row]).first)
            XCTAssertNil(presented.textPreparationLabel)
            XCTAssertEqual(TranscriptPreparation.label(row), "Refined transcript")
            XCTAssertEqual(TranscriptPreparation.revision(row)?.stage, .verified)
            XCTAssertEqual(TranscriptPreparation.revision(row)?.provisional, false)
        }
    }

    func testPendingAACLoadsWithoutTranscribingOrPlayingAndRetainsItsExactRange() async throws {
        let fixture = try await makeRecording()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let id = try await queries.insertRawBatch(startTime: base, endTime: base.addingTimeInterval(3),
            source: .microphone, audioPath: fixture.path, audioSize: fixture.size)
        let originalBytes = try Data(contentsOf: fixture.root.appendingPathComponent(fixture.path))

        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        XCTAssertEqual(page.transcriptions.map(\.id), [id], "Saved audio must be visible before text is prepared")
        XCTAssertFalse(page.isTruncated)
        let row = try XCTUnwrap(page.transcriptions.first)
        XCTAssertEqual(row.transcriptStatus, "pending")
        XCTAssertEqual(row.text, "")
        XCTAssertEqual(TranscriptPresentationPolicy.presentationRows(from: [row]).first?.textPreparationLabel,
            "Awaiting first text")
        let request = TranscriptAudioRequest(transcription: row)
        let clip = try await TranscriptAudioFileResolver.resolve(request: request, storageRoot: fixture.root)
        XCTAssertEqual(clip.startTime, 0, accuracy: 0.002)
        XCTAssertEqual(clip.endTime, 3, accuracy: 0.002)
        let playback = TranscriptAudioPlayback(resolve: { _ in clip }, isMuted: true)
        _ = NSApplication.shared
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in },
            loadRecordings: { try await TranscriptRecordingLoader.load(queries: queries, at: $0) })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { self.base }
        await controller.open(at: base)
        let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
        XCTAssertEqual(content.rootView.transcriptions.map(\.id), [id])
        XCTAssertEqual(content.rootView.recordingSummary, "0 with words · 1 awaiting first text")
        XCTAssertEqual(playback.state.phase, .idle, "Opening recordings must not start playback")
        XCTAssertNil(playback.player)
        let pendingCount = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pendingCount, 1, "Opening the panel must not start transcription or mutate pending work")
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(fixture.path)), originalBytes)

        playback.toggle(request)
        try await waitUntil { playback.state.phase == .playing }
        XCTAssertTrue(playback.player?.isMuted == true)
        XCTAssertEqual(playback.player?.currentItem?.forwardPlaybackEndTime.seconds ?? 0, 3, accuracy: 0.002)
        controller.hide()
        XCTAssertNil(playback.player)
        try await database.close()
    }

    func testPrivacyPauseDiscardsVisibleWordsAndLateReadCannotReopenPanel() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        _ = try await insert(queries, text: "Authored private passage", offset: 1)
        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        let gate = TranscriptRecordingReadGate()
        var presentations = 0
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
            loadRecordings: { _ in await gate.wait(); return page })
        controller.currentTimestampProvider = { self.base }
        controller.show(transcriptions: page.transcriptions, timestamp: base)
        let originalPanel = try XCTUnwrap(controller.window)
        XCTAssertNotNil(originalPanel.contentView)
        let lateRead = Task { await controller.open(at: base) }
        await gate.waitUntilEntered()
        NotificationCenter.default.post(name: .retraceAudioPrivacyChanged, object: nil)
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(controller.window)
        XCTAssertNil(originalPanel.contentView)
        await gate.open()
        await lateRead.value
        controller.bringToFront()
        XCTAssertEqual(presentations, 1)
        XCTAssertNil(controller.window)
        try await database.close()
    }

    func testRecordingPageIncludesActivityAndRepairRowsButKeepsLatestTranscriptPass() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let ambient = try await insert(queries, text: "[silence]", status: "probable_silence", offset: 1)
        let repair = try await insert(queries, text: "", status: "needs_repair", offset: 2)
        let batchPath = "audio/batch_1800000000000_microphone_fixture.m4a"
        _ = try await queries.insertTranscription(sessionID: nil, text: "Old pass", startTime: base,
            endTime: base.addingTimeInterval(1), source: .microphone, confidence: nil, words: [],
            audioPath: batchPath, transcriptionPass: 1, batchAudioPath: batchPath)
        let newest = try await queries.insertTranscription(sessionID: nil, text: "Stuart’s amount: $3,210.50 ✅",
            startTime: base, endTime: base.addingTimeInterval(1), source: .microphone, confidence: nil,
            words: [], audioPath: batchPath, transcriptionPass: 2, batchAudioPath: batchPath)
        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        XCTAssertEqual(Set(page.transcriptions.map(\.id)), Set([ambient, repair, newest]))
        XCTAssertEqual(page.transcriptions.first(where: { $0.id == newest })?.text, "Stuart’s amount: $3,210.50 ✅")
        let presented = TranscriptPresentationPolicy.presentationRows(from: page.transcriptions)
        XCTAssertEqual(presented.first(where: { $0.id == repair })?.textPreparationLabel,
            "Needs another pass")
        XCTAssertNil(presented.first(where: { $0.id == newest })?.textPreparationLabel)
        try await database.close()
    }

    func testTenThousandRowsStayBoundedAndReportOmittedOlderRecordings() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let records: [AudioTranscriptionQueries.TranscriptionBatchRecord] = (0..<10_005).map { index in
            let start = base.addingTimeInterval(Double(index) / 10)
            return (sessionID: nil, text: "", startTime: start, endTime: start.addingTimeInterval(0.05),
                source: .microphone, confidence: nil, words: [], audioPath: nil, transcriptionPass: 1,
                batchAudioPath: nil, transcriptStatus: "pending", detectedLanguage: nil,
                audioVariant: "raw", qualityFlags: nil)
        }
        let ids = try await queries.insertTranscriptionsBatch(records)
        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        XCTAssertEqual(page.transcriptions.count, TranscriptRecordingLoader.maximumRows)
        XCTAssertTrue(page.isTruncated)
        XCTAssertEqual(page.transcriptions.map(\.id), Array(ids.suffix(TranscriptRecordingLoader.maximumRows).reversed()))
        try await database.close()
    }

    func testEmptyAndExactlyFullPagesDoNotClaimTruncation() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let empty = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        XCTAssertTrue(empty.transcriptions.isEmpty)
        XCTAssertFalse(empty.isTruncated)
        for index in 0..<TranscriptRecordingLoader.maximumRows {
            _ = try await insert(queries, text: "Saved line \(index)", offset: Double(index))
        }
        let full = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        XCTAssertEqual(full.transcriptions.count, TranscriptRecordingLoader.maximumRows)
        XCTAssertFalse(full.isTruncated)
        let outside = try await TranscriptRecordingLoader.load(queries: queries, at: base.addingTimeInterval(3_600))
        XCTAssertTrue(outside.transcriptions.isEmpty)
        try await database.close()
    }

    func testStationaryPanelRefreshesCompletedTextAndDeletionWithoutPresentingOrPlaying() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let id = try await insert(queries, text: "", status: "pending", offset: 1)
        let initial = try await queries.getTranscriptions(from: base, to: base.addingTimeInterval(3), includeActivityRows: true)
        var presentations = 0
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
            loadRecordings: { try await TranscriptRecordingLoader.load(queries: queries, at: $0) })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { self.base }
        controller.show(transcriptions: initial, timestamp: base)
        let now = Date()
        XCTAssertNil(controller.refreshIfNeeded(now: now), "Do not query once per timer tick")
        try await queries.updateBatchOutcome(id: id, text: "Prepared text after opening", transcriptStatus: "transcribed",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
        let refresh = try XCTUnwrap(controller.refreshIfNeeded(now: now.addingTimeInterval(16)),
            "A stationary visible panel must eventually discover text preparation")
        await refresh.value
        let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
        XCTAssertEqual(content.rootView.transcriptions.map(\.text), ["Prepared text after opening"])
        XCTAssertEqual(presentations, 1, "A background read must not steal focus")
        XCTAssertNil(playback.player)
        try await queries.deleteTranscription(id: id)
        let deletionRefresh = try XCTUnwrap(controller.refreshIfNeeded(now: now.addingTimeInterval(32)))
        await deletionRefresh.value
        XCTAssertTrue(content.rootView.transcriptions.isEmpty, "Deleted rows must disappear without scrubbing")
        XCTAssertEqual(presentations, 1)
        controller.hide()
        XCTAssertNil(controller.refreshIfNeeded(now: now.addingTimeInterval(48)))
        try await database.close()
    }

    func testTranscribeOnlyAcceptsCurrentCoveringRawRowsFromCheckedTimelinePages() async throws {
        _ = NSApplication.shared
        let mic = manualTranscriptionRow(1, from: -1, to: 5)
        let mac = manualTranscriptionRow(2, from: -2, to: 4, source: .system)
        let endsAtSelection = manualTranscriptionRow(3, from: -6, to: 0)
        let later = manualTranscriptionRow(4, from: 1, to: 6)
        let unverified = timelineRow(5, from: -1, to: 4, path: "audio/unknown.m4a")
        let saved = timelineRow(6, from: -2, to: 5, text: "Already transcribed.")
        let rows = [mic, mac, endsAtSelection, later, unverified, saved]
        let events = TranscriptPublicationEvents()
        var requests: [Int64] = []
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in },
            loadRecordings: { _ in
                let publication = events.guardBeforeRead()
                publication.narrow(recordings: rows, speakers: [])
                return TranscriptRecordingPage(transcriptions: rows, isTruncated: false, publication: publication)
            },
            transcribeRecording: { row in requests.append(row.id); return .failed })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { self.base }
        controller.show(transcriptions: rows, timestamp: base)
        let host = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
        XCTAssertNil(host.rootView.onTranscribe, "A manually supplied page has no checked row actions")

        await controller.open(at: base)
        let content = host.rootView
        XCTAssertEqual(Set(content.panelItems.compactMap { content.transcriptionCandidate(for: $0)?.id }), [mic.id, mac.id])
        let oldAction = try XCTUnwrap(content.onTranscribe)
        for row in [endsAtSelection, later, unverified, saved] { oldAction(row) }
        // A same-ID row with other metadata also has no authority.
        oldAction(manualTranscriptionRow(mic.id, from: -2, to: 5))
        XCTAssertEqual(content.selectedTranscription?.phase, .idle)

        let refresh = try XCTUnwrap(controller.refreshIfNeeded(now: Date().addingTimeInterval(20)))
        oldAction(mic)
        XCTAssertFalse(try XCTUnwrap(content.selectedTranscription).canStart)
        XCTAssertEqual(content.selectedTranscription?.phase, .idle)
        await refresh.value
        oldAction(mic)
        XCTAssertEqual(content.selectedTranscription?.phase, .idle, "Old page controls are revoked after refresh")

        let latestAction = try XCTUnwrap(host.rootView.onTranscribe)
        controller.showExactSearchResult(mic)
        XCTAssertNil(host.rootView.onTranscribe)
        XCTAssertNil(host.rootView.selectedTranscription)
        latestAction(mic)
        XCTAssertEqual(content.selectedTranscription?.phase, .idle)
        XCTAssertTrue(requests.isEmpty, "Selection, loading and search navigation must not start transcription")
    }

    func testTranscribeReloadsSavedWordsWithoutReopeningOrRepositioningThePanel() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let authored = manualTranscriptionRow(1, from: -3, to: 5)
        let pendingID = try await queries.insertRawBatch(startTime: authored.startTime, endTime: authored.endTime,
            source: authored.source, audioPath: try XCTUnwrap(authored.audioPath), audioSize: 32768)
        let candidate = try await queries.getRecentPendingBatch(now: base.addingTimeInterval(10))
        let batch = try XCTUnwrap(candidate)
        let events = TranscriptPublicationEvents()
        let hold = TranscriptRecordingReadGate()
        var presentations = 0
        var requests: [Int64] = []
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
            loadRecordings: { instant in
                let publication = events.guardBeforeRead()
                var page = try await TranscriptRecordingLoader.load(queries: queries, at: instant)
                publication.narrow(recordings: page.transcriptions, speakers: [])
                page.publication = publication
                return page
            },
            transcribeRecording: { row in
                requests.append(row.id)
                await hold.wait()
                do {
                    let committed = try await queries.completePendingRawBatch(batch, with: [(
                        sessionID: nil, text: "The cedar room is open.", startTime: batch.startTime, endTime: batch.endTime,
                        source: batch.source, confidence: 0.9, words: [], audioPath: batch.audioPath,
                        transcriptionPass: 1, batchAudioPath: batch.audioPath, transcriptStatus: "transcribed",
                        detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil
                    )])
                    guard committed else { return .changed }
                    events.send(.source(.all))
                    return .saved
                } catch {
                    return .failed
                }
            })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { self.base }
        await controller.open(at: base)
        let panel = try XCTUnwrap(controller.window)
        let host = try XCTUnwrap(panel.contentView as? FirstMouseHostingView<TranscriptContentView>)
        let scrollRequest = try XCTUnwrap(host.rootView.timelineScrollRequest)
        let row = try XCTUnwrap(host.rootView.transcriptions.first)
        XCTAssertEqual(row.id, pendingID)
        XCTAssertTrue(requests.isEmpty, "Opening must only read the existing recordings")
        let action = try XCTUnwrap(host.rootView.onTranscribe)
        let status = try XCTUnwrap(host.rootView.selectedTranscription)
        XCTAssertTrue(status.canStart)
        action(row)
        action(row)
        XCTAssertEqual(status.phase, .transcribing(.microphone))
        XCTAssertFalse(status.canStart)
        await hold.open()

        try await waitUntil { status.phase == .finished(.saved) && host.rootView.transcriptions.first?.text == "The cedar room is open." }
        XCTAssertEqual(requests, [pendingID])
        XCTAssertTrue(controller.window === panel)
        XCTAssertEqual(host.rootView.timelineScrollRequest, scrollRequest)
        XCTAssertEqual(presentations, 1)
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(playback.player)
        XCTAssertTrue(host.rootView.panelItems.allSatisfy { host.rootView.transcriptionCandidate(for: $0) == nil })
        controller.hide()
        try await database.close()
    }

    func testHeldTranscriptionCancelsAndCannotPublishIntoADifferentPanelContext() async throws {
        _ = NSApplication.shared
        enum Route: CaseIterable {
            case cancel, scrub, replaceFrame, replaceFrameAtSameTime, exactEvidence, hideTimeline, hide, privacy, close
        }
        let row = manualTranscriptionRow(1, from: -1, to: 5)
        for route in Route.allCases {
            let entered = expectation(description: "Transcription started before \(route)")
            let completed = expectation(description: "Transcription joined after \(route)")
            let hold = TranscriptRecordingReadGate()
            let reads = TranscriptRecordingReadGate()
            await reads.open()
            let events = TranscriptPublicationEvents()
            var observedCancellation = false
            var presentations = 0
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
            let timeline = SimpleTimelineViewModel(coordinator: AppCoordinator(),
                evidenceClient: .live(service: { throw CancellationError() }),
                transientDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            timeline.frames = (0..<2).map { index in
                let frame = FrameReference(id: .init(value: Int64(index + 1)),
                    timestamp: base.addingTimeInterval(Double(index * 10)), segmentID: .init(value: 1),
                    frameIndexInSegment: index,
                    metadata: .init(appBundleID: "com.test.timeline", appName: "Authored", windowName: nil))
                return TimelineFrame(frame: frame, videoInfo: nil, processingStatus: 0)
            }
            let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
                loadRecordings: { _ in
                    await reads.wait()
                    let publication = events.guardBeforeRead()
                    publication.narrow(recordings: [row], speakers: [])
                    return TranscriptRecordingPage(transcriptions: [row], isTruncated: false, publication: publication)
                },
                transcribeRecording: { _ in
                    entered.fulfill()
                    await hold.wait()
                    observedCancellation = Task.isCancelled
                    completed.fulfill()
                    // A late backend completion tries to publish success after the context is revoked.
                    return route == .cancel ? .cancelled : .saved
                })
            defer { controller.hide(); controller.window?.close() }
            controller.configureTimelineSelection(viewModel: timeline)
            await controller.open(at: base)
            let host = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
            let status = try XCTUnwrap(host.rootView.selectedTranscription)
            let start = try XCTUnwrap(host.rootView.onTranscribe)
            timeline.isLoading = true
            start(row)
            XCTAssertEqual(status.phase, .idle)
            timeline.isLoading = false
            timeline.isActivelyScrolling = true
            start(row)
            XCTAssertEqual(status.phase, .idle)
            timeline.isActivelyScrolling = false
            start(row)
            await fulfillment(of: [entered], timeout: 3)
            switch route {
            case .cancel:
                host.rootView.onCancelTranscription?()
                XCTAssertEqual(status.phase, .cancelling)
            case .scrub:
                timeline.currentIndex = 1
                timeline.currentIndex = 0
            case .replaceFrame:
                let before = timeline.frames
                timeline.frames.swapAt(0, 1)
                XCTAssertEqual(timeline.currentIndex, 0)
                XCTAssertNotEqual(timeline.currentTimestamp, base)
                timeline.frames = before
                XCTAssertEqual(timeline.currentTimestamp, base)
            case .replaceFrameAtSameTime:
                let before = timeline.frames
                let frame = before[0].frame
                let replacement = FrameReference(id: .init(value: 42), timestamp: frame.timestamp,
                    segmentID: frame.segmentID, frameIndexInSegment: frame.frameIndexInSegment, metadata: frame.metadata)
                timeline.frames[0] = TimelineFrame(frame: replacement, videoInfo: nil, processingStatus: 0)
                XCTAssertEqual(timeline.currentIndex, 0)
                XCTAssertEqual(timeline.currentTimestamp, base)
                timeline.frames = before
            case .exactEvidence:
                let reference = ScreenEvidenceRef(storeID: UUID(), source: .native, observationID: UUID(),
                    frameID: .init(value: 42), extractionRevision: 1)
                await timeline.openEvidence(.screen(reference))
                XCTAssertTrue(timeline.evidence.isPresentingEvidence)
                XCTAssertEqual(timeline.currentIndex, 0)
                timeline.closeExactEvidence(recordMetric: false)
                XCTAssertEqual(timeline.currentTimestamp, base)
            case .hideTimeline:
                // The Audio Recordings window can still be open when its Timeline owner is hidden.
                timeline.handleTimelineClosed()
                XCTAssertEqual(timeline.currentTimestamp, base)
                XCTAssertTrue(controller.isVisible)
            case .hide:
                controller.hide()
            case .privacy:
                NotificationCenter.default.post(name: .retraceAudioPrivacyChanged, object: nil)
            case .close:
                controller.window?.close()
            }
            if route != .cancel {
                XCTAssertEqual(status.phase, .idle, "The UI cancels immediately on \(route) without a timer poll")
            }
            await hold.open()
            await fulfillment(of: [completed], timeout: 3)
            XCTAssertTrue(observedCancellation)
            XCTAssertEqual(status.phase, route == .cancel ? .finished(.cancelled) : .idle)
            XCTAssertEqual(presentations, 1)
            XCTAssertEqual(controller.isVisible, ![.hide, .privacy, .close].contains(route))
            let attempts = await reads.attempts
            XCTAssertEqual(attempts, 1, "Late completion must not reload a different context")
            if route == .hideTimeline {
                start(row)
                XCTAssertEqual(status.phase, .idle, "A hidden Timeline cannot start another transcription")
            }
            withExtendedLifetime(timeline) {}
        }
    }

    func testRefreshCoalescesAndDiscardsRowsWhenTimelineMovesDuringRead() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        _ = try await insert(queries, text: "Late result", offset: 1)
        let gate = TranscriptRecordingReadGate()
        var selected = base.addingTimeInterval(5)
        var presentations = 0
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
            loadRecordings: { timestamp in
                await gate.wait()
                return try await TranscriptRecordingLoader.load(queries: queries, at: timestamp)
            })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { selected }
        controller.show(transcriptions: [], timestamp: base)
        let refresh = try XCTUnwrap(controller.refreshIfNeeded())
        await gate.waitUntilEntered()
        XCTAssertNil(controller.refreshIfNeeded(), "Only one bounded read may be in flight")
        selected = base.addingTimeInterval(10)
        await gate.open()
        await refresh.value
        let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
        XCTAssertTrue(content.rootView.transcriptions.isEmpty, "An old range must not overwrite the new timeline selection")
        XCTAssertEqual(presentations, 1)
        try await database.close()
    }

    func testReplacingTimestampProviderOrClosingRejectsHeldRefresh() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        _ = try await insert(queries, text: "Old provider result", offset: 1)
        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        for closesPanel in [false, true] {
            let gate = TranscriptRecordingReadGate()
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
            let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in },
                loadRecordings: { _ in
                    await gate.wait()
                    return page // Deliberately ignores cancellation to exercise the publication fence.
                })
            defer { controller.hide(); controller.window?.close() }
            let selected = base.addingTimeInterval(5)
            controller.currentTimestampProvider = { selected }
            controller.show(transcriptions: [], timestamp: base)
            let refresh = try XCTUnwrap(controller.refreshIfNeeded())
            await gate.waitUntilEntered()
            if closesPanel { controller.hide() }
            else { controller.currentTimestampProvider = { selected } }
            await gate.open()
            await refresh.value
            let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
            XCTAssertTrue(content.rootView.transcriptions.isEmpty)
            XCTAssertEqual(controller.isVisible, !closesPanel)
            XCTAssertNil(playback.player)
        }
        try await database.close()
    }

    func testClosingPanelOrReplacingProviderCannotBeUndoneByHeldInitialOpen() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        _ = try await insert(queries, text: "Late initial result", offset: 1)
        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        for route in ["hide", "windowClose", "provider"] {
            let gate = TranscriptRecordingReadGate()
            var presentations = 0
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
            let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
                loadRecordings: { _ in await gate.wait(); return page })
            defer { controller.hide(); controller.window?.close() }
            controller.currentTimestampProvider = { self.base }
            controller.show(transcriptions: [], timestamp: base)
            let opening = Task { await controller.open(at: base) }
            await gate.waitUntilEntered()
            switch route {
            case "hide": controller.hide()
            case "windowClose": controller.window?.close()
            default: controller.currentTimestampProvider = { self.base }
            }
            await gate.open()
            await opening.value
            XCTAssertEqual(presentations, 1, "A late \(route) completion must not reopen or focus the panel")
            XCTAssertEqual(controller.isVisible, route == "provider")
            let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
            XCTAssertTrue(content.rootView.transcriptions.isEmpty)
            XCTAssertNil(playback.player)
        }
        try await database.close()
    }

    func testInitialOpenCoalescesAndOnlyItsOriginalCallerCanCancelTheRead() async throws {
        _ = NSApplication.shared
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let id = try await insert(queries, text: "One owned read", offset: 1)
        let page = try await TranscriptRecordingLoader.load(queries: queries, at: base)
        for cancelOriginal in [false, true] {
            let gate = TranscriptRecordingReadGate()
            var presentations = 0
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
            let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presentations += 1 },
                loadRecordings: { _ in await gate.wait(); return page })
            defer { controller.hide(); controller.window?.close() }
            controller.currentTimestampProvider = { self.base }
            let opening = Task { await controller.open(at: base) }
            await gate.waitUntilEntered()
            var duplicateStarted = false
            let duplicate = Task { duplicateStarted = true; await controller.open(at: base) }
            try await waitUntil { duplicateStarted }
            if cancelOriginal { opening.cancel() } else { duplicate.cancel() }
            await gate.open()
            await opening.value
            await duplicate.value
            let attempts = await gate.attempts
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(presentations, cancelOriginal ? 0 : 1)
            XCTAssertEqual(controller.isVisible, !cancelOriginal)
            if !cancelOriginal {
                let content = try XCTUnwrap(controller.window?.contentView as? FirstMouseHostingView<TranscriptContentView>)
                XCTAssertEqual(content.rootView.transcriptions.map(\.id), [id])
            }
        }
        try await database.close()
    }

    func testReadFailureDoesNotOpenPanelOrRetryEveryTimerTick() async throws {
        _ = NSApplication.shared
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in },
            loadRecordings: { _ in throw TranscriptRecordingLoadError.unavailable })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { self.base }
        await controller.open(at: base)
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(controller.window)
        controller.show(transcriptions: [], timestamp: base)
        let now = Date().addingTimeInterval(16)
        let failedRefresh = try XCTUnwrap(controller.refreshIfNeeded(now: now))
        await failedRefresh.value
        XCTAssertNil(controller.refreshIfNeeded(now: now.addingTimeInterval(1)))
        XCTAssertNil(playback.player)
    }

    private func timelineRow(_ id: Int64, from: TimeInterval, to: TimeInterval, source: AudioSource = .microphone,
                             text: String = "", path: String? = "audio/authored.m4a") -> AudioTranscription {
        AudioTranscription(id: id, sessionID: nil, text: text, startTime: base.addingTimeInterval(from),
            endTime: base.addingTimeInterval(to), source: source, confidence: nil, createdAt: base,
            audioPath: path, transcriptStatus: text.isEmpty ? "pending" : "transcribed")
    }

    private func manualTranscriptionRow(_ id: Int64, from: TimeInterval, to: TimeInterval,
                                        source: AudioSource = .microphone) -> AudioTranscription {
        let milliseconds = Int64((base.addingTimeInterval(from).timeIntervalSince1970 * 1_000).rounded())
        let path = "audio/2027/01/15/batch_\(milliseconds)_\(source.rawValue)_\(UUID().uuidString).m4a"
        return timelineRow(id, from: from, to: to, source: source, path: path)
    }

    private func preparationRow(status: String, flags: String?, pass: Int = 1) -> AudioTranscription {
        AudioTranscription(id: 1, sessionID: nil, text: "Please keep the original words.",
            startTime: base, endTime: base.addingTimeInterval(3), source: .microphone,
            confidence: nil, createdAt: base, transcriptStatus: status, qualityFlags: flags,
            transcriptionPass: pass)
    }

    private func insert(_ queries: AudioTranscriptionQueries, text: String, status: String = "transcribed",
                        offset: TimeInterval) async throws -> Int64 {
        try await queries.insertTranscription(sessionID: nil, text: text,
            startTime: base.addingTimeInterval(offset), endTime: base.addingTimeInterval(offset + 0.05),
            source: .microphone, confidence: nil, words: [], transcriptStatus: status)
    }

    private func makeRecording() async throws -> (root: URL, path: String, size: Int64) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-pending-audio-\(UUID())")
        if let fixturePath = ProcessInfo.processInfo.environment["RETRACE_AUDIO_VISIBILITY_FIXTURE_AAC"] {
            // Explicit, byte-pinned authored fixture for hosts without AAC encoding services.
            // This path does not count as native writer acceptance.
            let bytes = try Data(contentsOf: URL(fileURLWithPath: fixturePath))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard hash == "12d984dc71bad6e5bacab2f8fceb4423911a46e7ae5a23c9c1c41c349f8830dd" else {
                throw NSError(domain: "AuthoredAACFixtureHashMismatch", code: 1)
            }
            try FileManager.default.createDirectory(at: root.appendingPathComponent("audio"), withIntermediateDirectories: true)
            let path = "audio/batch_1800000000000_microphone_authored.m4a"
            try bytes.write(to: root.appendingPathComponent(path))
            return (root, path, Int64(bytes.count))
        }
        // Authored tone only. The production writer creates a genuine three-second AAC recording.
        let samples = (0..<48_000).map { Int16(sin(Double($0) * 2 * .pi * 440 / 16_000) * 4_000) }
        let file = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(
            audioData: samples.withUnsafeBytes { Data($0) }, timestamp: base, source: .microphone)
        let bytes = try Data(contentsOf: root.appendingPathComponent(file.filePath)).count
        return (root, file.filePath, Int64(bytes))
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
        if !predicate() { throw NSError(domain: "TranscriptRecordingVisibilityTests", code: 1) }
    }
}

private actor TranscriptRecordingReadGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var entered: CheckedContinuation<Void, Never>?
    private var isOpen = false
    private(set) var attempts = 0

    func wait() async {
        attempts += 1
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
            entered?.resume()
            entered = nil
        }
    }

    func waitUntilEntered() async {
        guard continuations.isEmpty else { return }
        await withCheckedContinuation { entered = $0 }
    }

    func open() {
        isOpen = true
        continuations.forEach { $0.resume() }
        continuations.removeAll()
    }
}
