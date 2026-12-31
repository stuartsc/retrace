import Database
import Foundation
import Shared
import SwiftUI
import XCTest
@testable import App
@testable import Retrace

@MainActor
final class LocalWordingReviewTests: XCTestCase {
    func testComparisonUnderlinesOneReplacementWithoutItsPunctuation() {
        let original = "We asked the courier, and waited."
        let proposed = "We asked the clerk, and waited."
        let comparison = LocalWordingComparison(original: original, proposed: proposed)

        assertPassage(comparison.original, reads: original, underlines: ["courier"])
        assertPassage(comparison.proposed, reads: proposed, underlines: ["clerk"])
    }

    func testComparisonUnderlinesBothAdjacentReplacements() {
        let original = "Their trusted adviser told us."
        let proposed = "Their local contact told us."
        let comparison = LocalWordingComparison(original: original, proposed: proposed)

        assertPassage(comparison.original, reads: original, underlines: ["trusted", "adviser"])
        assertPassage(comparison.proposed, reads: proposed, underlines: ["local", "contact"])
    }

    func testComparisonLeavesDistantWindowJoinUnmarked() {
        let original = "We played the first chime.\nLater they asked about the fee."
        let proposed = "We played the first chime later they asked about the key."
        let comparison = LocalWordingComparison(original: original, proposed: proposed)

        assertPassage(comparison.original, reads: original, underlines: ["fee"])
        assertPassage(comparison.proposed, reads: proposed, underlines: ["key"])
    }

    func testComparisonUsesPlainTextWhenWordAlignmentIsUnclear() {
        for (original, proposed) in [
            ("The bell bell rang.", "The bell rang."),
            ("We picked the lime before noon.", "We picked the before noon lime."),
            ("No.", "Yes.")
        ] {
            let comparison = LocalWordingComparison(original: original, proposed: proposed)
            assertPassage(comparison.original, reads: original, underlines: [])
            assertPassage(comparison.proposed, reads: proposed, underlines: [])
        }
    }

    func testRecordingReviewUsesExactLocalWordingAndUndoesWithoutCompanion() async throws {
        let original = Self.recording()
        let confirmed = Self.recording(id: 52, confirmed: true)
        let heldFence = NativeMutationFence(), confirmedFence = NativeMutationFence()
        let held = Self.review(original, fence: heldFence)
        let saved = Self.review(confirmed, fence: confirmedFence)
        let entered = expectation(description: "The approval reached the native write boundary")
        let hold = Suspension()
        let writes = WriteLog()
        let model = CompanionWorkspaceModel(service: {
            XCTFail("The native comparison must not acquire the companion")
            throw CompanionError.unavailable
        }, readLocalWording: { row in
            XCTAssertEqual(row, original)
            return held
        }, writeLocalWording: { review, editorFence in
            await writes.record(review.id)
            if review.isConfirmed {
                try editorFence.withJoinedAdmission { confirmedFence.closeAdmission() }
                return nil
            }
            await hold.pause { entered.fulfill() }
            try editorFence.withJoinedAdmission { heldFence.closeAdmission() }
            return saved
        })

        XCTAssertNil(model.localWordingReview)
        await model.open(.recording(original)).value
        let review = try XCTUnwrap(model.localWordingReview)
        XCTAssertEqual(review.recording, original)
        XCTAssertEqual(review.original, "The cure accounted for it.")
        XCTAssertEqual(review.proposed, "The courier counted it.")
        XCTAssertFalse(review.isConfirmed)
        XCTAssertEqual(TranscriptAudioRequest(transcription: review.recording).excerpt?.path, original.audioPath)

        let revision = model.localWordingRevision
        model.changeLocalWording(review.id)
        await fulfillment(of: [entered], timeout: 3)
        model.changeLocalWording(review.id)
        model.editorSourceChanged()
        XCTAssertTrue(model.presentsEditor)
        XCTAssertTrue(model.isSaving)
        await hold.release()
        await model.finishPendingWrite()

        let approval = try XCTUnwrap(model.localWordingReview)
        XCTAssertTrue(approval.isConfirmed)
        XCTAssertEqual(approval.recording, confirmed)
        XCTAssertFalse(held.isCurrent)
        XCTAssertEqual(TranscriptAudioRequest(transcription: approval.recording).excerpt?.path, original.audioPath)
        XCTAssertNotEqual(model.localWordingRevision, revision)
        let approvedRevision = model.localWordingRevision
        model.changeLocalWording(review.id)
        model.changeLocalWording(approval.id)
        await model.finishPendingWrite()
        let recordedWrites = await writes.ids
        XCTAssertEqual(recordedWrites, [review.id, approval.id])
        XCTAssertNotEqual(model.localWordingRevision, approvedRevision)
        XCTAssertNil(model.localWordingReview)
        XCTAssertEqual(model.message, "Original draft restored.")
    }

    func testPrivacyRevocationWithholdsALateComparison() async {
        let original = Self.recording()
        let privacy = NativeMutationFence()
        let held = Self.review(original, fence: privacy)
        let entered = expectation(description: "The local comparison read is suspended")
        let hold = Suspension()
        let model = CompanionWorkspaceModel(service: { throw CompanionError.unavailable },
            privacyFence: { privacy }, readLocalWording: { _ in
                await hold.pause { entered.fulfill() }
                return held
            })
        let opening = model.open(.recording(original))
        await fulfillment(of: [entered], timeout: 3)
        privacy.invalidate()
        await hold.release()
        await opening.value

        XCTAssertNil(model.localWordingReview)
        XCTAssertFalse(model.presentsEditor)
        XCTAssertFalse(model.isLoading)
    }

    func testIntervalReviewDoesNotLoadAPrivateLocalProposal() async {
        let model = CompanionWorkspaceModel(service: { throw CompanionError.unavailable },
            readLocalWording: { _ in
                XCTFail("Opening the interval cannot disclose any recording's local suggestion")
                return nil
            })
        let range = DateInterval(start: Self.recording().startTime, duration: 10)
        await model.open(.history(range)).value
        XCTAssertNil(model.localWordingReview)
        XCTAssertFalse(model.isLocalWordingEditor)
    }

    func testDismissalClosesTheWriteAndTheComparisonProofIsRechecked() async throws {
        let original = Self.recording()
        let heldFence = NativeMutationFence()
        let held = Self.review(original, fence: heldFence)
        let entered = expectation(description: "The local write is waiting before joining admission")
        let hold = Suspension()
        let writes = WriteLog()
        let model = CompanionWorkspaceModel(service: { throw CompanionError.unavailable },
            readLocalWording: { _ in held }, writeLocalWording: { review, editorFence in
                await hold.pause { entered.fulfill() }
                try editorFence.withJoinedAdmission {}
                await writes.record(review.id)
                return nil
            })
        await model.open(.recording(original)).value
        let review = try XCTUnwrap(model.localWordingReview)
        model.changeLocalWording(review.id)
        await fulfillment(of: [entered], timeout: 3)
        model.hide()
        await hold.release()
        await model.finishPendingWrite()
        let recordedWrites = await writes.ids
        XCTAssertTrue(recordedWrites.isEmpty)
        XCTAssertNil(model.localWordingReview)

        await model.open(.recording(original)).value
        XCTAssertNotNil(model.localWordingReview)
        heldFence.invalidate()
        XCTAssertNil(model.localWordingReview, "A revoked proof must be withheld before the sheet redraws")
        model.discardStaleLocalWordingReview()
        XCTAssertNotNil(model.message)
    }

    func testAListenerDecisionDoesNotClaimAnAutomaticContextualCheck() throws {
        let confirmed = Self.recording(id: 42, confirmed: true)
        XCTAssertEqual(TranscriptPreparation.label(confirmed), "Wording you confirmed")
        XCTAssertEqual(TranscriptPreparation.recordingWindowLabel(confirmed), "Wording you confirmed")
        XCTAssertEqual(TranscriptPreparation.loadedChecks([confirmed]).withContext, 0)
        XCTAssertFalse(CompanionTranscriptSnapshot.permitsContextReference(confirmed))
    }

    func testDeletionOrMutationOfEitherReadingRevokesTheComparisonWithoutAffectingNeighbours() {
        let sessions = LocalWordingSessions()
        let other = sessions.bind(71, currentID: 72, path: "audio/b.m4a")
        for target: NativeSourceTarget in [.audioRow(41), .audioRow(42), .audioBatch("audio/a.m4a")] {
            let held = sessions.bind(41, currentID: 42, path: "audio/a.m4a")
            sessions.sourceChanged(.indexOnly)
            XCTAssertTrue(held.isCurrent)
            sessions.sourceChanged(.init(.init(targets: [target])))
            XCTAssertFalse(held.isCurrent)
            XCTAssertTrue(other.isCurrent)
        }
        sessions.sourceChanged(.all)
        XCTAssertFalse(other.isCurrent)
    }

    func testPinnedConversationRestoresOnlyTheExactOriginalAfterUndo() async throws {
        let original = Self.recording(), confirmed = Self.recording(id: 52, confirmed: true)
        let sibling = Self.recording(id: 76)
        let store = UUID()
        let clock = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: original.startTime)
        let draftAnchor = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: original.source,
            identity: clock, samples: 80..<15_000))
        let approvedAnchor = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: original.source,
            identity: clock, samples: 0..<16_000, recognisedRanges: []))
        let rows = ReadingPage([original])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("local-wording-ui-\(UUID())")
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let changes = ContextRangePresentationService(markers: markers, validateEvidence: { _ in }, currentEpoch: { "wording-test" })
        let model = LiveContextWorkspaceModel(loadAudio: { interval, _, _ in
            let entries = await rows.entries.filter { interval.contains($0.startTime) }
            return AudioContextPage(entries: entries, nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { id in
            await rows.entries.first { $0.id == id }
        }, sourceChanges: { changes }, readConversationSources: { rows in
            (store, Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.id == confirmed.id ? approvedAnchor : draftAnchor) }))
        })
        model.setActive(true)
        let now = original.endTime.addingTimeInterval(60)
        await model.refresh(now: now)
        let slot = try XCTUnwrap(model.conversationReading.recordingPassageIDs[original.id])
        model.noteReadingPosition(slot)
        model.pauseFollowing()

        await rows.replace(with: [confirmed])
        changes.invalidate(.init(.init(targets: [.audioRow(original.id)])))
        await waitForRemoval(original.id, in: model)
        await model.refresh(now: now.addingTimeInterval(30))
        XCTAssertEqual(model.transcripts.map(\.id), [confirmed.id])
        XCTAssertEqual(model.conversationReading.recordingPassageIDs[confirmed.id], slot)

        await rows.replace(with: [sibling, original])
        changes.invalidate(.init(.init(targets: [.audioRow(confirmed.id)])))
        await waitForRemoval(confirmed.id, in: model)
        await model.refresh(now: now.addingTimeInterval(30))
        XCTAssertEqual(model.transcripts.map(\.id), [original.id])
        XCTAssertEqual(model.conversationReading.recordingPassageIDs[original.id], slot)
        XCTAssertFalse(model.followingLive)

        model.setActive(false)
        await changes.close()
        try await markers.close()
    }

    private func waitForRemoval(_ id: Int64, in model: LiveContextWorkspaceModel) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.transcripts.contains(where: { $0.id == id }), ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertFalse(model.transcripts.contains { $0.id == id })
    }

    private func assertPassage(_ passage: LocalWordingComparison.Passage, reads original: String,
                               underlines words: [String], file: StaticString = #filePath, line: UInt = #line) {
        let attributed = passage.attributedText
        let markedWords = attributed.runs.compactMap { run in
            run.swiftUI.underlineStyle == .single ? String(attributed[run.range].characters) : nil
        }
        XCTAssertEqual(String(attributed.characters), original, file: file, line: line)
        XCTAssertEqual(markedWords, words, file: file, line: line)
        XCTAssertEqual(passage.changedWords, words, file: file, line: line)
    }

    private static func recording(id: Int64 = 41, confirmed: Bool = false) -> AudioTranscription {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_local-wording.m4a"
        let flags = confirmed ? AudioPreparationMetadata.localConfirmedWording + ",41," + String(repeating: "a", count: 64) :
            [AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.wordReview,
             AudioPreparationMetadata.contextRequested].joined(separator: ",")
        return .init(id: id, sessionID: nil, text: confirmed ? "The courier counted it." : "The cure accounted for it.",
            startTime: start, endTime: start.addingTimeInterval(1), source: .microphone, confidence: nil,
            createdAt: start.addingTimeInterval(2), audioPath: path, batchAudioPath: confirmed ? path : nil,
            transcriptStatus: confirmed ? "transcribed" : "needs_review", qualityFlags: flags,
            transcriptionPass: confirmed ? 3 : 1)
    }

    private static func review(_ row: AudioTranscription, fence: NativeMutationFence) -> LocalWordingReview {
        .init(id: UUID(), recording: row, original: "The cure accounted for it.", proposed: "The courier counted it.",
              isConfirmed: row.transcriptionPass == 3, current: { (try? fence.withJoinedAdmission { true }) == true })
    }

    private actor WriteLog {
        private(set) var ids: [UUID] = []
        func record(_ id: UUID) { ids.append(id) }
    }

    private actor Suspension {
        private var continuation: CheckedContinuation<Void, Never>?
        func pause(entered: @Sendable () -> Void) async {
            await withCheckedContinuation {
                continuation = $0
                entered()
            }
        }
        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private actor ReadingPage {
        private(set) var entries: [AudioTranscription]
        init(_ entries: [AudioTranscription]) { self.entries = entries }
        func replace(with entries: [AudioTranscription]) { self.entries = entries }
    }
}
