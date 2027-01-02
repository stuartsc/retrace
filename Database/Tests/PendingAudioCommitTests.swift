import XCTest
import Shared
import SQLCipher
@testable import Database

final class PendingAudioCommitTests: XCTestCase {
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var connection: OpaquePointer!
    override func setUp() async throws {
        database = DatabaseManager(databasePath: "file:pending_audio_\(UUID().uuidString)?mode=memory&cache=shared")
        try await database.initialize()
        connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: connection)
    }
    override func tearDown() async throws { try await database.close() }

    func testCommitReplacesRawRowExactlyOnceAndKeepsCanonicalMedia() async throws {
        let pending = try await makePending()
        let committed = try await queries.completePendingRawBatch(pending, with: [record(pending)])
        XCTAssertTrue(committed)
        let replay = try await queries.completePendingRawBatch(pending, with: [record(pending)])
        XCTAssertFalse(replay)
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 0)
        let rows = try await queries.getTranscriptions(from: pending.startTime, to: pending.endTime)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.audioPath, pending.audioPath)
    }

    func testRevokedExcerptPrivacyAtPendingCommitKeepsDraftAndMetrics() async throws {
        let raw = try await makePending()
        let draftText = "The original invoice draft."
        try await queries.updateBatchOutcome(id: raw.id, text: draftText,
            transcriptStatus: "pending", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        let selected = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(selected)
        XCTAssertEqual(batch.windowedExcerpt?.text, draftText)
        let storeID = try await database.activityStoreID()
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: batch.startTime)
        let manifest = AudioMediaManifest(nativeStoreID: storeID, source: batch.source, relativePath: batch.audioPath,
            sha256: String(repeating: "a", count: 64), frameCount: source.sampleCount,
            sourceRanges: [.init(source: source, batchStartSample: 0)])
        let metrics = try preparationMetrics()

        for promotes in [true, false] {
            let fence = NativeMutationFence()
            let media = UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: manifest,
                privacyFence: fence, isCurrent: { true })
            let reachedCommit = PendingAudioCompletionFlag()
            await queries.setPendingTransactionWillCommitForTesting {
                reachedCommit.set()
                fence.invalidate()
            }
            let committed: Bool
            if promotes {
                committed = try await queries.completePendingRawBatch(batch, with: [record(batch)],
                                                                       verifiedExcerptMedia: media)
            } else {
                committed = try await queries.updatePendingRawBatchOutcome(batch, text: "",
                    transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
                    qualityFlags: nil, verifiedExcerptMedia: media)
            }
            XCTAssertTrue(reachedCommit.value)
            XCTAssertFalse(committed)
            let retained = try await queries.getOldestUntranscribedBatch()
            XCTAssertEqual(retained?.id, batch.id)
            XCTAssertEqual(retained?.windowedExcerpt?.text, draftText)
            XCTAssertEqual(retained?.windowedExcerpt?.rawAttempted, false)
            XCTAssertEqual(try preparationMetrics(), metrics)
            let search = try await queries.searchTranscriptions(query: "twelve")
            XCTAssertTrue(search.isEmpty)
        }
        await queries.setPendingTransactionWillCommitForTesting(nil)
        let current = UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: manifest,
            privacyFence: NativeMutationFence(), isCurrent: { true })
        let committed = try await queries.completePendingRawBatch(batch, with: [record(batch)], verifiedExcerptMedia: current)
        XCTAssertTrue(committed)
        let published = try await queries.searchTranscriptions(query: "twelve")
        XCTAssertEqual(published.map(\.text), [record(batch).text])
    }

    func testReviewExpiredDuringFinalPrivacyReservationCannotPublishAReceipt() async throws {
        let raw = try await makePending()
        try await queries.updateBatchOutcome(id: raw.id, text: "Before the overnight pause.",
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let loaded = try await queries.recordingForRefinement(batchAudioPath: raw.audioPath, inputPass: 1)
        let original = try XCTUnwrap(loaded)
        let afterWake = PendingAudioCompletionFlag()
        let permit = BackgroundProcessingPermit(threadCount: 1)
        permit.cancellation.expire(at: 60, now: { afterWake.value ? 61 : 4 })
        let privacy = NativeMutationFence(expiresAt: .distantFuture, clock: {
            // The permit was current when we entered the final privacy reservation.
            afterWake.set()
            return .distantPast
        })
        let wrote = try await BackgroundProcessingContext.$permit.withValue(permit) {
            try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
                try await queries.markWordingReviewed(batchAudioPath: raw.audioPath, expected: original,
                    privacyFence: privacy, mediaIsCurrent: { true })
            }
        }
        XCTAssertTrue(afterWake.value)
        XCTAssertTrue(permit.cancellation.didExpire)
        XCTAssertFalse(wrote)
        let retained = try await queries.recordingForRefinement(batchAudioPath: raw.audioPath, inputPass: 1)
        XCTAssertEqual(retained, original)
        let retry = try await queries.markWordingReviewed(batchAudioPath: raw.audioPath, expected: original,
            mediaIsCurrent: { true })
        XCTAssertTrue(retry)
    }

    func testRevokedExcerptPrivacyAtVersionedCommitKeepsOriginalDraftAndWordingMetadata() async throws {
        let raw = try await makePending()
        try await queries.updateBatchOutcome(id: raw.id, text: "The original invoice draft.",
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let loaded = try await queries.recordingForRefinement(batchAudioPath: raw.audioPath, inputPass: 1)
        let original = try XCTUnwrap(loaded)
        XCTAssertEqual(original.retainedWindowedExcerptID, raw.id)
        var revised = record(raw)
        revised.transcriptionPass = 2
        revised.words = [.init(word: "twelve", start: 2, end: 3, confidence: 0.9)]

        let replacementFence = NativeMutationFence()
        let replacementReachedCommit = PendingAudioCompletionFlag()
        let inserted = try await queries.replacePass1RecordsForBatch(batchAudioPath: raw.audioPath, with: [revised],
            expectedRecording: original, privacyFence: replacementFence, mediaIsCurrent: {
                replacementReachedCommit.set()
                replacementFence.invalidate()
                return true
            })
        XCTAssertTrue(replacementReachedCommit.value)
        XCTAssertTrue(inserted.isEmpty)
        let search = try await queries.searchTranscriptions(query: "twelve")
        XCTAssertTrue(search.isEmpty)

        let reviewFence = NativeMutationFence()
        let reviewReachedCommit = PendingAudioCompletionFlag()
        let reviewed = try await queries.markWordingReviewed(batchAudioPath: raw.audioPath, expected: original,
            privacyFence: reviewFence, mediaIsCurrent: {
                reviewReachedCommit.set()
                reviewFence.invalidate()
                return true
            })
        XCTAssertTrue(reviewReachedCommit.value)
        XCTAssertFalse(reviewed)
        let after = try await queries.recordingForRefinement(batchAudioPath: raw.audioPath, inputPass: 1)
        XCTAssertEqual(after, original)
        let retained = try await queries.getContextEntry(id: raw.id)
        XCTAssertEqual(retained?.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        let retried = try await queries.replacePass1RecordsForBatch(batchAudioPath: raw.audioPath, with: [revised],
            expectedRecording: original, privacyFence: NativeMutationFence(), mediaIsCurrent: { true })
        XCTAssertEqual(retried.count, 1)

        let secondPass = try await queries.recordingForRefinement(batchAudioPath: raw.audioPath, inputPass: 2)
        let second = try XCTUnwrap(secondPass)
        XCTAssertNil(second.retainedWindowedExcerptID)
        let statusFence = NativeMutationFence()
        let statusReachedCommit = PendingAudioCompletionFlag()
        let updated = try await queries.markBatchRefinementAttempted(batchAudioPath: raw.audioPath,
            transcriptionPass: 2, transcriptStatus: "needs_review", qualityFlag: "fixture_review",
            expectedRecording: second, privacyFence: statusFence, mediaIsCurrent: {
                statusReachedCommit.set()
                statusFence.invalidate()
                return true
            })
        XCTAssertTrue(statusReachedCommit.value)
        XCTAssertEqual(updated, 0)
        let afterStatus = try await queries.recordingForRefinement(batchAudioPath: raw.audioPath, inputPass: 2)
        XCTAssertEqual(afterStatus, second)
    }

    func testSpellingRevisionKeepsOriginalAndRebindsOneFragmentToItsNewRow() async throws {
        let fixture = try await makeSpellingRevisionFixture()
        let raw = fixture.original
        let originalAnchor = try XCTUnwrap(fixture.lineage.anchors(for: [raw], storeID: fixture.store)[raw.id])
        XCTAssertEqual(originalAnchor.recognisedRanges, fixture.windows)
        let fence = NativeMutationFence()
        let inserted = try await queries.saveSpellingReview(fixture.proof(fence), expected: fixture.recording,
            context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        let id = try XCTUnwrap(inserted.first)
        XCTAssertEqual(inserted.count, 1)
        XCTAssertNotEqual(id, raw.id)

        let latest = try await queries.getContextEntry(id: id)
        let revised = try XCTUnwrap(latest)
        XCTAssertTrue(revised.isSpellingRevision)
        XCTAssertEqual(revised.text, "The café kept its original wording intact.")
        XCTAssertEqual(revised.startTime, raw.startTime)
        XCTAssertEqual(revised.endTime, raw.endTime)
        let retained = try await queries.getRetainedFirstPassEntry(id: raw.id)
        XCTAssertEqual(retained, raw)
        let previousVisible = try await queries.getContextEntry(id: raw.id)
        XCTAssertNil(previousVisible)

        let anchor = try XCTUnwrap(fixture.lineage.anchors(for: [revised], storeID: fixture.store)[id])
        XCTAssertEqual(anchor.identity, originalAnchor.identity)
        XCTAssertEqual(anchor.samples, originalAnchor.samples)
        XCTAssertEqual(anchor.recognisedRanges, fixture.windows)
        XCTAssertEqual(anchor.excerptGrant, originalAnchor.excerptGrant)
        XCTAssertNil(anchor.excerptLink)
        XCTAssertTrue(anchor.requiresExactPreviewRange)
        XCTAssertEqual(anchor.recognisedUTF8Lengths,
                       [originalAnchor.recognisedUTF8Lengths[0], originalAnchor.recognisedUTF8Lengths[1] + 1])
        XCTAssertEqual(anchor.recognisedText(at: 0, in: revised.text), "The café kept its")
        XCTAssertEqual(anchor.recognisedText(at: 1, in: revised.text), "original wording intact.")
        XCTAssertNil(fixture.lineage.anchors(for: [raw], storeID: fixture.store)[raw.id])

        let fresh = ConversationAudioLineage()
        let reopenedQueries = AudioTranscriptionQueries(db: connection, conversationLineage: fresh)
        let matchesRetained = try await reopenedQueries.matchesRetainedSpellingRevision(revised)
        XCTAssertTrue(matchesRetained)
        let restored = try XCTUnwrap(fresh.missingRecordingRequests(for: [revised]).first?
            .restoredAnchor(storeID: fixture.store, identity: originalAnchor.identity))
        XCTAssertFalse(restored.requiresExactPreviewRange)
        XCTAssertNil(restored.excerptGrant)
        XCTAssertTrue(restored.recognisedRanges.isEmpty)
        XCTAssertTrue(restored.recognisedUTF8Lengths.isEmpty)
        XCTAssertEqual(restored.samples, 77..<160_077)
    }

    func testSpellingRevisionRebindsAnUnchangedLinkedOpening() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true)
        let raw = fixture.original
        let originalAnchor = try XCTUnwrap(fixture.lineage.anchors(for: [raw], storeID: fixture.store)[raw.id])
        let link = try XCTUnwrap(originalAnchor.excerptLink)
        XCTAssertNotNil(link.extendsInputID)
        let fence = NativeMutationFence()
        let inserted = try await queries.saveSpellingReview(fixture.proof(fence), expected: fixture.recording,
            context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        let id = try XCTUnwrap(inserted.first)
        let saved = try await queries.getContextEntry(id: id)
        let row = try XCTUnwrap(saved)
        let anchor = try XCTUnwrap(fixture.lineage.anchors(for: [row], storeID: fixture.store)[id])
        XCTAssertEqual(anchor.excerptLink, link)
        XCTAssertEqual(anchor.recognisedText(at: 0, in: row.text), originalAnchor.recognisedText(at: 0, in: raw.text))
        XCTAssertEqual(anchor.recognisedText(at: 1, in: row.text), "original wording intact.")
    }

    func testSpellingRevisionDoesNotRebindAChangedOpening() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true)
        let fence = NativeMutationFence()
        let inserted = try await queries.saveSpellingReview(
            fixture.proof(fence, corrected: "The café keapt its orignal wording intact."), expected: fixture.recording,
            context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        let id = try XCTUnwrap(inserted.first)
        let saved = try await queries.getContextEntry(id: id)
        let row = try XCTUnwrap(saved)
        let anchor = try XCTUnwrap(fixture.lineage.anchors(for: [row], storeID: fixture.store)[id])
        XCTAssertNil(anchor.excerptLink)
        XCTAssertEqual(anchor.recognisedText(at: 0, in: row.text), "The café keapt its")
    }

    func testSpellingRevisionKeepsTheDraftWhenItsEndingSuppliesALinkedGrowth() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true, outgoing: .draft)
        try await assertSpellingReviewKeepsDraft(fixture)
    }

    func testSpellingRevisionKeepsTheDraftWhenTheLinkedSuccessorWasAlreadyCorrected() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true, outgoing: .correctedEnding)
        try await assertSpellingReviewKeepsDraft(fixture)
    }

    func testSpellingRevisionIgnoresTheSuccessorsDiscardedOpeningLink() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true, outgoing: .correctedOpening)
        let fence = NativeMutationFence()
        let inserted = try await queries.saveSpellingReview(fixture.proof(fence), expected: fixture.recording,
            context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertEqual(inserted.count, 1)
    }

    private func assertSpellingReviewKeepsDraft(_ fixture: SpellingRevisionFixture) async throws {
        let fence = NativeMutationFence()
        do {
            _ = try await queries.saveSpellingReview(fixture.proof(fence), expected: fixture.recording,
                context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
            XCTFail("The worker must be able to distinguish a protected join from a stale write")
        } catch ConversationAudioLineage.SpellingDisposition.linkedTail {}
        let retained = try await queries.getContextEntry(id: fixture.original.id)
        XCTAssertEqual(retained, fixture.original)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures WHERE transcription_pass=3"), [0])
    }

    func testSpellingRevisionRejectsUncheckedEditsAndRechecksEvidenceAtCommit() async throws {
        let fixture = try await makeSpellingRevisionFixture()
        let path = fixture.batch.audioPath
        let noExpected = try await queries.replacePass2RecordsForBatch(batchAudioPath: path, with: [fixture.revised])
        XCTAssertTrue(noExpected.isEmpty)
        // Neither the marker alone nor a caller-supplied freshness check
        // stands in for the independent reading receipt.
        let ordinary = try await queries.replacePass2RecordsForBatch(batchAudioPath: path, with: [fixture.revised],
            expectedRecording: fixture.recording, expectedContext: fixture.context,
            privacyFence: NativeMutationFence(), mediaIsCurrent: { true })
        XCTAssertTrue(ordinary.isEmpty)
        guard ordinary.isEmpty else { return }
        var invalid = fixture.revised
        invalid.text += " Extra words."
        let invalidEdit = try await queries.replacePass2RecordsForBatch(batchAudioPath: path, with: [invalid],
            expectedRecording: fixture.recording, expectedContext: fixture.context, privacyFence: NativeMutationFence(),
            mediaIsCurrent: { true })
        XCTAssertTrue(invalidEdit.isEmpty)
        invalid = fixture.revised
        invalid.confidence = 0.99
        let invalidShape = try await queries.replacePass2RecordsForBatch(batchAudioPath: path, with: [invalid],
            expectedRecording: fixture.recording, expectedContext: fixture.context, privacyFence: NativeMutationFence(),
            mediaIsCurrent: { true })
        XCTAssertTrue(invalidShape.isEmpty)
        do {
            _ = try await queries.insertTranscriptionsBatch([fixture.revised])
            XCTFail("An ordinary insert must refuse the reserved marker")
        } catch DatabaseError.queryExecutionFailed {}

        let revoked = NativeMutationFence()
        let staleFence = try await queries.saveSpellingReview(fixture.proof(revoked), expected: fixture.recording,
            context: fixture.context, privacyFence: NativeMutationFence(), mediaIsCurrent: { true })
        XCTAssertTrue(staleFence.isEmpty)
        let wrongBytes = try await queries.saveSpellingReview(fixture.proof(revoked, saved: "stale"),
            expected: fixture.recording, context: fixture.context, privacyFence: revoked, mediaIsCurrent: { true })
        XCTAssertTrue(wrongBytes.isEmpty)
        let expired = PendingAudioCompletionFlag()
        let staleReview = try await queries.saveSpellingReview(fixture.proof(revoked, valid: { !expired.value }),
            expected: fixture.recording, context: fixture.context, privacyFence: revoked,
            mediaIsCurrent: { expired.set(); return true })
        XCTAssertTrue(expired.value)
        XCTAssertTrue(staleReview.isEmpty)
        let reachedCommit = PendingAudioCompletionFlag()
        let rolledBack = try await queries.saveSpellingReview(fixture.proof(revoked),
            expected: fixture.recording, context: fixture.context, privacyFence: revoked, mediaIsCurrent: {
                reachedCommit.set()
                revoked.invalidate()
                return true
            })
        XCTAssertTrue(reachedCommit.value)
        XCTAssertTrue(rolledBack.isEmpty)
        let retained = try await queries.getContextEntry(id: fixture.original.id)
        XCTAssertEqual(retained, fixture.original)

        // A newly selected row whose current bytes no longer match the
        // authenticated preview must never grant the correction its ranges.
        try await queries.updateTranscriptionText(id: fixture.original.id, text: "The café kept its orignal wording alive.")
        let changed = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        let edited = try XCTUnwrap(changed)
        let fence = NativeMutationFence()
        let forged = fixture.proof(fence, saved: edited.inputText, corrected: "The café kept its original wording alive.")
        let badProof = try await queries.saveSpellingReview(forged, expected: edited, context: fixture.context,
            privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertTrue(badProof.isEmpty)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures WHERE transcription_pass=3"), [0])
    }

    func testInternalSpellingReplacementPreservesOriginalAccessAndAuthenticatedRanges() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true,
            fragments: ["The café kept its", "speeker wording", "intact until morning."],
            successorOpening: "Intact until morning, please.")
        let raw = fixture.original
        let originalAnchor = try XCTUnwrap(fixture.lineage.anchors(for: [raw], storeID: fixture.store)[raw.id])
        let corrected = "The café kept its speaker wording intact until morning."
        let fence = NativeMutationFence()
        let ordinary = try await queries.saveSpellingReview(fixture.proof(fence, corrected: corrected),
            expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertTrue(ordinary.isEmpty)

        let inserted = try await queries.saveSpellingReview(
            fixture.proof(fence, corrected: corrected, internalReplacement: true),
            expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        let id = try XCTUnwrap(inserted.first)
        XCTAssertEqual(inserted.count, 1)
        let row = try await queries.getContextEntry(id: id)
        let revised = try XCTUnwrap(row)
        XCTAssertEqual(revised.text, corrected)
        XCTAssertTrue(revised.isSpellingRevision)
        XCTAssertEqual(revised.startTime, raw.startTime)
        XCTAssertEqual(revised.endTime, raw.endTime)
        XCTAssertEqual(revised.audioPath, raw.audioPath)
        let retained = try await queries.getRetainedFirstPassEntry(id: raw.id)
        XCTAssertEqual(retained, raw)
        let anchor = try XCTUnwrap(fixture.lineage.anchors(for: [revised], storeID: fixture.store)[id])
        XCTAssertEqual(anchor.identity, originalAnchor.identity)
        XCTAssertEqual(anchor.samples, originalAnchor.samples)
        XCTAssertEqual(anchor.recognisedRanges, fixture.windows)
        XCTAssertEqual(anchor.recognisedUTF8Lengths, originalAnchor.recognisedUTF8Lengths)
        XCTAssertEqual(anchor.excerptGrant, originalAnchor.excerptGrant)
        XCTAssertEqual(anchor.excerptLink, originalAnchor.excerptLink)
        let reboundLink = try XCTUnwrap(anchor.excerptLink)
        XCTAssertTrue(anchor.permitsSpellingRevisionEndingLink)
        XCTAssertEqual(anchor.recognisedText(at: 0, in: revised.text), "The café kept its")
        XCTAssertEqual(anchor.recognisedText(at: 1, in: revised.text), "speaker wording")
        XCTAssertEqual(anchor.recognisedText(at: 2, in: revised.text), "intact until morning.")

        // The next recording is registered only after the correction commits.
        let successor = try fixture.registerSuccessor()
        let anchors = fixture.lineage.anchors(for: [revised, successor], storeID: fixture.store)
        let successorAnchor = try XCTUnwrap(anchors[successor.id])
        XCTAssertEqual(successorAnchor.excerptLink?.extendsInputID, reboundLink.lastInputID)
        XCTAssertEqual(successorAnchor.excerptGrant, anchor.excerptGrant)
        XCTAssertEqual(successorAnchor.recognisedRanges.first?.lowerBound, anchor.recognisedRanges.last?.lowerBound)
        XCTAssertGreaterThan(try XCTUnwrap(successorAnchor.recognisedRanges.first?.upperBound),
            try XCTUnwrap(anchor.recognisedRanges.last?.upperBound))
        XCTAssertEqual(anchors[id], anchor)

        let reopenedLineage = ConversationAudioLineage()
        let reopened = AudioTranscriptionQueries(db: connection, conversationLineage: reopenedLineage)
        let matches = try await reopened.matchesRetainedSpellingRevision(revised)
        XCTAssertTrue(matches)
        XCTAssertTrue(reopenedLineage.anchors(for: [revised, successor], storeID: fixture.store).isEmpty)
        let restored = try XCTUnwrap(reopenedLineage.missingRecordingRequests(for: [revised]).first?
            .restoredAnchor(storeID: fixture.store, identity: originalAnchor.identity))
        XCTAssertFalse(restored.requiresExactPreviewRange)
        XCTAssertTrue(restored.recognisedRanges.isEmpty)
        XCTAssertNil(restored.excerptGrant)
        XCTAssertFalse(restored.permitsSpellingRevisionEndingLink)

        try await queries.updateTranscriptionText(id: id, text: "The café kept its spacker wording intact until morning.")
        let afterTextUpdate = try await queries.getContextEntry(id: id)
        XCTAssertEqual(afterTextUpdate, revised)
        try await queries.updateBatchOutcome(id: id, text: "Generic mutation", transcriptStatus: "transcribed",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
        let afterOutcomeUpdate = try await queries.getContextEntry(id: id)
        XCTAssertEqual(afterOutcomeUpdate, revised)
    }

    func testInternalSpellingReplacementRetainsTheOpeningForALatePredecessor() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true, registerPredecessor: false,
            fragments: ["The café kept its", "speeker wording", "intact until morning."])
        let originalAnchor = try XCTUnwrap(
            fixture.lineage.anchors(for: [fixture.original], storeID: fixture.store)[fixture.original.id])
        let originallyReservedInput = try XCTUnwrap(originalAnchor.excerptLink?.extendsInputID)
        let fence = NativeMutationFence()
        let inserted = try await queries.saveSpellingReview(
            fixture.proof(fence, corrected: "The café kept its speaker wording intact until morning.", internalReplacement: true),
            expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        let id = try XCTUnwrap(inserted.first)
        let saved = try await queries.getContextEntry(id: id)
        let revised = try XCTUnwrap(saved)
        let beforePredecessor = try XCTUnwrap(fixture.lineage.anchors(for: [revised], storeID: fixture.store)[id])
        XCTAssertEqual(beforePredecessor.excerptLink?.extendsInputID, originallyReservedInput)

        let predecessor = try fixture.admitPredecessor()
        let anchors = fixture.lineage.anchors(for: [predecessor, revised], storeID: fixture.store)
        let preceding = try XCTUnwrap(anchors[predecessor.id])
        let rebound = try XCTUnwrap(anchors[id])
        XCTAssertEqual(rebound, beforePredecessor)
        XCTAssertEqual(preceding.excerptLink?.lastInputID, rebound.excerptLink?.extendsInputID)
        XCTAssertEqual(preceding.excerptGrant, rebound.excerptGrant)
        XCTAssertEqual(preceding.identity.continuityID, rebound.identity.continuityID)
        let shorter = try XCTUnwrap(preceding.recognisedRanges.last)
        let longer = try XCTUnwrap(rebound.recognisedRanges.first)
        XCTAssertEqual(shorter.lowerBound, longer.lowerBound)
        XCTAssertLessThan(shorter.upperBound, longer.upperBound)
        XCTAssertEqual(rebound.recognisedText(at: 0, in: revised.text), "The café kept its")
    }

    func testInternalSpellingReplacementRejectsOtherEditsAndStaleLineage() async throws {
        let fixture = try await makeSpellingRevisionFixture(
            fragments: ["The café kept its speeker", "speeker wording intact."])
        let fence = NativeMutationFence()
        let rejected = [
            "The café kept its speaker speaker wording intact.", // Two changed words and fragments.
            "The café kept its speeker spatter wording intact.", // Three adjacent bytes.
            "The café kept its speeker spaekar wording intact.", // Two non-adjacent bytes.
            "The café kept its speeker squeker wording intact.", // Changes the first two letters.
            "The café kept its speeker speekar wording intact.", // Changes the last two letters.
            "The café kept its speeker speAker wording intact.", // Uppercase.
            "The café kept its speeker spe4ker wording intact.", // Digit.
            "The café kept its speeker spe ker wording intact.", // Word boundary.
            "The café kept its speeker speékér wording intact.", // Non-ASCII.
            "The café kept its speeker speeaker wording intact.", // An insertion belongs to the old proof.
            "The café kept its speeker speker wording intact.",  // Deletion.
            "The café kept its speeker speeker wordeng intact!", // A second change away from the word.
            fixture.original.text                                // Identical.
        ]
        for corrected in rejected {
            let inserted = try await queries.saveSpellingReview(
                fixture.proof(fence, corrected: corrected, internalReplacement: true),
                expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
            XCTAssertTrue(inserted.isEmpty, corrected)
        }

        let corrected = "The café kept its speeker spooker wording intact."
        let plainReplacement = try await queries.saveSpellingReview(fixture.proof(fence, corrected: corrected),
            expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertTrue(plainReplacement.isEmpty)
        var forged = fixture.revised
        forged.text = corrected
        let generic = try await queries.replacePass2RecordsForBatch(batchAudioPath: fixture.batch.audioPath, with: [forged],
            expectedRecording: fixture.recording, expectedContext: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertTrue(generic.isEmpty)

        try await queries.updateTranscriptionText(id: fixture.original.id,
            text: "The café kept its speeker speeker wording aloud.")
        let selected = try await queries.recordingForRefinement(batchAudioPath: fixture.batch.audioPath, inputPass: 1)
        let changed = try XCTUnwrap(selected)
        let stale = try await queries.saveSpellingReview(fixture.proof(fence, saved: changed.inputText,
            corrected: "The café kept its speeker spooker wording aloud.", internalReplacement: true),
            expected: changed, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertTrue(stale.isEmpty)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures WHERE transcription_pass=3"), [0])
    }

    func testInternalSpellingReplacementAcceptsTwoAdjacentLetters() async throws {
        let fixture = try await makeSpellingRevisionFixture(
            fragments: ["The café kept its", "speeker wording intact."])
        let fence = NativeMutationFence()
        let inserted = try await queries.saveSpellingReview(
            fixture.proof(fence, corrected: "The café kept its spooker wording intact.", internalReplacement: true),
            expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
        XCTAssertEqual(inserted.count, 1)
    }

    func testInternalSpellingReplacementCannotChangeAnActiveIncomingLink() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true,
            fragments: ["The café kept its speeker", "orignal wording intact."])
        let fence = NativeMutationFence()
        do {
            _ = try await queries.saveSpellingReview(fixture.proof(fence,
                corrected: "The café kept its speaker orignal wording intact.", internalReplacement: true),
                expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
            XCTFail("An equal-length edit cannot supply the original opening")
        } catch ConversationAudioLineage.SpellingDisposition.linkedOpening {}
        let retained = try await queries.getContextEntry(id: fixture.original.id)
        XCTAssertEqual(retained, fixture.original)
    }

    func testInternalSpellingReplacementCannotChangeAnActiveOutgoingLink() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true, outgoing: .draft,
            fragments: ["The café kept its", "speeker wording intact."], successorOpening: "Speeker wording intact, please.")
        let fence = NativeMutationFence()
        do {
            _ = try await queries.saveSpellingReview(fixture.proof(fence,
                corrected: "The café kept its speaker wording intact.", internalReplacement: true),
                expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
            XCTFail("An equal-length edit cannot supply the original ending")
        } catch ConversationAudioLineage.SpellingDisposition.linkedTail {}
        let retained = try await queries.getContextEntry(id: fixture.original.id)
        XCTAssertEqual(retained, fixture.original)
    }

    func testInternalSpellingReplacementProtectsUnresolvedInputReservations() async throws {
        let fixture = try await makeSpellingRevisionFixture(linked: true, registerPredecessor: false,
            fragments: ["The café kept its speeker", "speeker wording intact."])
        let fence = NativeMutationFence()
        do {
            _ = try await queries.saveSpellingReview(fixture.proof(fence,
                corrected: "The café kept its speaker speeker wording intact.", internalReplacement: true),
                expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
            XCTFail("A missing predecessor cannot unreserve the opening")
        } catch ConversationAudioLineage.SpellingDisposition.linkedOpening {}
        do {
            _ = try await queries.saveSpellingReview(fixture.proof(fence,
                corrected: "The café kept its speeker speaker wording intact.", internalReplacement: true),
                expected: fixture.recording, context: fixture.context, privacyFence: fence, mediaIsCurrent: { true })
            XCTFail("A later recording may still own the extended ending")
        } catch ConversationAudioLineage.SpellingDisposition.linkedTail {}
        let retained = try await queries.getContextEntry(id: fixture.original.id)
        XCTAssertEqual(retained, fixture.original)
    }

    private struct SpellingRevisionFixture {
        let lineage: ConversationAudioLineage
        let store: UUID
        let original: AudioTranscription
        let batch: UntranscribedBatch
        let recording: AudioTranscriptionQueries.RefinementRecording
        let revised: AudioTranscriptionQueries.TranscriptionBatchRecord
        let context: String
        let windows: [Range<Int64>]
        let manifest: AudioMediaManifest
        let admitPredecessor: () throws -> AudioTranscription
        let registerSuccessor: () throws -> AudioTranscription

        func proof(_ fence: NativeMutationFence, saved: String? = nil, corrected: String? = nil,
                   internalReplacement: Bool = false, valid: @escaping @Sendable () -> Bool = { true }) -> AudioTranscriptionQueries.SpellingReview {
            .init(saved: saved ?? original.text, corrected: corrected ?? revised.text,
                  media: .init(rowID: original.id, manifest: manifest, privacyFence: fence, isCurrent: { true }),
                  internalReplacement: internalReplacement, isCurrent: valid)
        }
    }

    private enum LinkedSuccessor: Equatable { case draft, correctedOpening, correctedEnding }

    private func makeSpellingRevisionFixture(
        linked: Bool = false, outgoing: LinkedSuccessor? = nil, registerPredecessor: Bool = true,
        fragments: [String] = ["The café kept its", "orignal wording intact."],
        successorOpening: String = "Orignal wording intact, please."
    ) async throws -> SpellingRevisionFixture {
        let lineage = ConversationAudioLineage()
        queries = AudioTranscriptionQueries(db: connection, conversationLineage: lineage)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_fixture.m4a"
        _ = try await queries.insertRawBatch(startTime: start, endTime: start + 10, source: .microphone,
            audioPath: path, audioSize: 100)
        let pending = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(pending)
        let earlier = "audio/batch_1799999990000_microphone_context.m4a"
        let context = "We finished reviewing the orchard proposal."
        _ = try await queries.insertTranscription(sessionID: nil, text: context, startTime: start - 10,
            endTime: start - 8, source: .microphone, confidence: nil, words: [], audioPath: earlier, batchAudioPath: earlier)

        let store = try await database.activityStoreID()
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: linked ? 160_077 : 77,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: start)
        let digest = String(repeating: "a", count: 64)
        let manifest = AudioMediaManifest(nativeStoreID: store, source: batch.source, relativePath: path, sha256: digest,
            frameCount: identity.sampleCount, sourceRanges: [.init(source: identity, batchStartSample: 0)])
        lineage.register(manifest, rawID: batch.id)
        let native = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: batch.id, relativePath: path, encodedSHA256: digest,
            frameCount: identity.sampleCount, source: batch.source, sampleRate: 16_000, channels: 1,
            ranges: manifest.sourceRanges, mappingIncomplete: false))
        let lane = NativeMutationFence()
        let previousLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let link = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: previousLink.lastInputID)
        func linkPeer(id: Int64, start: Int64, fragments: [(Range<Int64>, String)],
                      link: ConversationExcerptLink) throws -> WindowedRecordingExcerpt {
            let path = "audio/authored-spelling-peer-\(id).m4a"
            let clock = LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration,
                continuityID: identity.continuityID, startSample: start, sampleCount: 240_000,
                sampleRate: identity.sampleRate, approximateOrigin: identity.approximateOrigin)
            let peer = AudioMediaManifest(nativeStoreID: store, source: batch.source, relativePath: path, sha256: digest,
                frameCount: clock.sampleCount, sourceRanges: [.init(source: clock, batchStartSample: 0)])
            let recording = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: path, encodedSHA256: digest,
                frameCount: clock.sampleCount, source: batch.source, sampleRate: 16_000, channels: 1,
                ranges: peer.sourceRanges, mappingIncomplete: false))
            let excerpt = try XCTUnwrap(WindowedRecordingExcerpt(storeID: store, recording: recording,
                text: fragments.map { $0.1 }.joined(separator: " "), expiresAt: Date() + 120, lane: lane, output: nil,
                sourceWindows: fragments.map { $0.0 }, sourceUTF8Lengths: fragments.map { $0.1.utf8.count }, excerptLink: link))
            lineage.register(peer, rawID: id)
            lineage.savedExcerpt(excerpt, manifest: peer)
            return excerpt
        }
        func peerRow(_ excerpt: WindowedRecordingExcerpt, startTime: Date) -> AudioTranscription {
            AudioTranscription(id: excerpt.recording.rawBatchID, sessionID: nil, text: excerpt.text,
                startTime: startTime, endTime: startTime + 15, source: batch.source, confidence: nil, createdAt: startTime,
                audioPath: excerpt.recording.relativePath, batchAudioPath: nil, transcriptStatus: "needs_review",
                audioVariant: "raw", qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt, transcriptionPass: 1)
        }
        func admitPredecessor() throws -> AudioTranscription {
            let preceding = try linkPeer(id: 8_101, start: 77,
                fragments: [(180_077..<210_077, "The café kept")], link: previousLink)
            return peerRow(preceding, startTime: start - 10)
        }
        if linked && registerPredecessor {
            _ = try admitPredecessor()
        }
        var windows: [Range<Int64>] = linked ? [180_077..<240_077, 260_077..<280_077] : [4_077..<24_077, 40_077..<60_077]
        if fragments.count == 3 {
            windows.insert(linked ? 244_077..<250_077 : 28_077..<35_077, at: 1)
        }
        let excerpt = try XCTUnwrap(WindowedRecordingExcerpt(storeID: store, recording: native,
            text: fragments.joined(separator: " "), expiresAt: Date() + 120, lane: lane, output: nil,
            sourceWindows: windows, sourceUTF8Lengths: fragments.map { $0.utf8.count }, excerptLink: linked ? link : nil))
        let published = try await queries.publishWindowedExcerpt(excerpt, for: batch, registeredMedia: manifest,
            mediaIsCurrent: { true })
        XCTAssertTrue(published)
        let successorLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: link.lastInputID)
        func registerSuccessor() throws -> AudioTranscription {
            let successor = try linkPeer(id: 8_102, start: 240_077,
                fragments: [(260_077..<310_077, successorOpening), (350_077..<380_077, "Keep the orignal note.")],
                link: successorLink)
            return peerRow(successor, startTime: start + 5)
        }
        if let outgoing {
            let old = try registerSuccessor()
            if outgoing != .draft {
                let fixOpening = outgoing == .correctedOpening
                let corrected = fixOpening ? "Original wording intact, please. Keep the orignal note."
                    : "Orignal wording intact, please. Keep the original note."
                // Stage the already-committed successor in the in-memory cache.
                let revised = AudioTranscription(id: 8_103, sessionID: nil, text: corrected, startTime: old.startTime,
                    endTime: old.endTime, source: old.source, confidence: nil, createdAt: old.createdAt,
                    audioPath: old.audioPath, batchAudioPath: old.audioPath, transcriptStatus: "needs_review",
                    audioVariant: "raw", qualityFlags: AudioPreparationMetadata.spellingRevision, transcriptionPass: 3)
                let proof = try XCTUnwrap(lineage.prepareSpellingRevision(original: old, revised: revised.text, storeID: store))
                XCTAssertTrue(try lineage.commitSpellingRevision(proof, id: revised.id, commit: { true }))
                let anchor = try XCTUnwrap(lineage.anchors(for: [revised], storeID: store)[revised.id])
                XCTAssertEqual(anchor.excerptLink, fixOpening ? nil : successorLink)
                XCTAssertFalse(anchor.permitsSpellingRevisionEndingLink)
            }
        }
        try await queries.updateBatchOutcome(id: batch.id, text: excerpt.text, transcriptStatus: "needs_review",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags:
                [AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.wordReview,
                 AudioPreparationMetadata.contextRequested].joined(separator: ","))
        let original = try await queries.getContextEntry(id: batch.id)
        let raw = try XCTUnwrap(original)
        let selected = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        let recording = try XCTUnwrap(selected)
        let nearby = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
        XCTAssertEqual(nearby, context)
        let revision: AudioTranscriptionQueries.TranscriptionBatchRecord = (nil,
            "The café kept its original wording intact.", raw.startTime, raw.endTime, batch.source, nil, [],
            path, 3, path, "needs_review", nil, "raw", AudioPreparationMetadata.spellingRevision)
        return .init(lineage: lineage, store: store, original: raw, batch: batch, recording: recording,
                     revised: revision, context: context, windows: windows, manifest: manifest,
                     admitPredecessor: admitPredecessor, registerSuccessor: registerSuccessor)
    }

    func testLateLiveWordsCanJoinOnlyTheirOwnBlankFaintRepair() async throws {
        let raw = try await makePending()
        let store = try await database.activityStoreID()
        let clock = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: raw.startTime)
        let digest = String(repeating: "b", count: 64)
        let manifest = AudioMediaManifest(nativeStoreID: store, source: raw.source, relativePath: raw.audioPath,
            sha256: digest, frameCount: clock.sampleCount, sourceRanges: [.init(source: clock, batchStartSample: 0)])
        let native = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: raw.id, relativePath: raw.audioPath,
            encodedSHA256: digest, frameCount: clock.sampleCount, source: raw.source, sampleRate: 16_000,
            channels: 1, ranges: manifest.sourceRanges, mappingIncomplete: false))
        let lane = NativeMutationFence()
        func preview(_ text: String, through end: Int64) throws -> WindowedRecordingExcerpt {
            try XCTUnwrap(.init(storeID: store, recording: native, text: text, expiresAt: Date() + 120,
                lane: lane, output: nil, sourceWindows: [0..<end], sourceUTF8Lengths: [text.utf8.count]))
        }
        let first = try preview("The blue proposal", through: 19_200)
        let longer = try preview("The blue proposal is still a draft.", through: 38_400)
        let receipt = "empty_text,faint_voice,variant:raw,language_hint:en,attempts:1," +
            AudioPreparationMetadata.firstPassRepairPending
        for (text, status, flags) in [("Edited by hand", "needs_repair", receipt),
                                      ("", "needs_repair", receipt + ",manual"),
                                      ("", "needs_repair", AudioPreparationMetadata.firstPassRepairPending),
                                      ("", "probable_silence", receipt)] {
            try await queries.updateBatchOutcome(id: raw.id, text: text, transcriptStatus: status,
                detectedLanguage: "en", audioVariant: "raw", qualityFlags: flags)
            let published = try await queries.publishWindowedExcerpt(first, for: raw, registeredMedia: manifest,
                mediaIsCurrent: { true })
            XCTAssertFalse(published)
        }
        try await queries.updateBatchOutcome(id: raw.id, text: "", transcriptStatus: "needs_repair",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: receipt)
        let stale = try await queries.getUntranscribedBatches(limit: 1)
        let repair = try XCTUnwrap(stale.first)
        XCTAssertEqual(repair.retainedFirstPass?.text, "")
        let refused = try await queries.publishWindowedExcerpt(first, for: raw, registeredMedia: manifest,
            mediaIsCurrent: { false })
        XCTAssertFalse(refused)
        // Invalidation between the conditional update and COMMIT must also
        // roll back its receipt. A valid later arrival can still publish.
        let revoke = PendingAudioCompletionFlag()
        let before = try preparationMetrics()
        await queries.setPendingTransactionWillCommitForTesting { revoke.set() }
        let aborted = try await queries.publishWindowedExcerpt(first, for: raw, registeredMedia: manifest,
            mediaIsCurrent: { !revoke.value })
        await queries.setPendingTransactionWillCommitForTesting(nil)
        XCTAssertTrue(revoke.value)
        XCTAssertFalse(aborted)
        XCTAssertEqual(try preparationMetrics(), before)
        let restored = try await queries.getUntranscribedBatches(limit: 1)
        XCTAssertEqual(restored.first?.retainedFirstPass?.text, "")
        let accepted = try await queries.publishWindowedExcerpt(first, for: raw, registeredMedia: manifest,
            mediaIsCurrent: { true })
        XCTAssertTrue(accepted)
        guard accepted else { return }
        XCTAssertEqual(try preparationMetrics().count, before.count + 1)
        let updated = try await queries.publishWindowedExcerpt(longer, for: raw, registeredMedia: manifest,
            replacing: first, mediaIsCurrent: { true })
        XCTAssertTrue(updated)
        let lostRace = try await queries.completePendingRawBatch(repair, with: [record(repair)])
        XCTAssertFalse(lostRace)
        let current = try await queries.getUntranscribedBatches(limit: 1)
        XCTAssertEqual(current.first?.windowedExcerpt?.text, longer.text)
        XCTAssertEqual(current.first?.windowedExcerpt?.rawAttempted, true)
        XCTAssertNil(current.first?.retainedFirstPass)
        let replayed = try await queries.publishWindowedExcerpt(first, for: raw, registeredMedia: manifest,
            mediaIsCurrent: { true })
        XCTAssertFalse(replayed)
    }

    func testReadingLineagePublishesCommittedSpeechOffsetsAndFencesOtherStores() async throws {
        let lineage = ConversationAudioLineage()
        queries = AudioTranscriptionQueries(db: connection, conversationLineage: lineage)
        let batch = try await makePending(), store = try await database.activityStoreID()
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 77,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: batch.startTime)
        let manifest = AudioMediaManifest(nativeStoreID: store, source: .microphone, relativePath: batch.audioPath,
            sha256: String(repeating: "a", count: 64), frameCount: identity.sampleCount, sourceRanges: [.init(source: identity, batchStartSample: 0)])
        lineage.register(manifest, rawID: batch.id)
        var first = record(batch, text: "Yes.")
        first.words = [.init(word: "Yes.", start: 0.25, end: 0.625, confidence: 0.95)]
        let committed = try await queries.completePendingRawBatch(batch, with: [first])
        XCTAssertTrue(committed)
        let page = try await queries.getContextPage(from: batch.startTime, to: batch.endTime, limit: 10)
        let row = try XCTUnwrap(page.entries.first)
        let matched = try XCTUnwrap(lineage.anchors(for: [row], storeID: store)[row.id])
        XCTAssertEqual(matched.samples, 4_077..<10_077, "Sentence times come from the recognised samples, even when civil dates name the full batch")
        XCTAssertEqual(matched.recognisedRanges, [4_077..<10_077])
        XCTAssertTrue(lineage.anchors(for: [row], storeID: UUID()).isEmpty)
        var refined = first
        refined.transcriptionPass = 2
        refined.text = "Yes, please."
        refined.words = [] // The full-pass fallback has no word timing.
        let replacementIDs = try await queries.replacePass1RecordsForBatch(batchAudioPath: batch.audioPath, with: [refined])
        let latest = try await queries.getContextPage(from: batch.startTime, to: batch.endTime, limit: 10)
        let latestRow = try XCTUnwrap(latest.entries.first)
        XCTAssertEqual(replacementIDs, [latestRow.id])
        let fallback = try XCTUnwrap(lineage.anchors(for: latest.entries, storeID: store)[latestRow.id])
        XCTAssertEqual(fallback.samples, 77..<160_077)
        XCTAssertTrue(fallback.recognisedRanges.isEmpty, "A recording link alone cannot settle live speech")
        XCTAssertNil(lineage.anchors(for: [row], storeID: store)[row.id])
        let other = AudioMediaManifest(nativeStoreID: store, source: .system, relativePath: manifest.relativePath,
            sha256: manifest.sha256, frameCount: identity.sampleCount, sourceRanges: manifest.sourceRanges)
        lineage.register(other, rawID: batch.id)
        XCTAssertTrue(lineage.anchors(for: latest.entries, storeID: store).isEmpty, "Conflicting media registration fails closed")
    }

    func testNativePendingOverlapKeepsUpdateAndSpeechRangesSeparate() async throws {
        let lineage = ConversationAudioLineage()
        queries = AudioTranscriptionQueries(db: connection, conversationLineage: lineage)
        let batch = try await makePending()
        let store = try await database.activityStoreID()
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 77,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: batch.startTime)
        let manifest = AudioMediaManifest(nativeStoreID: store, source: batch.source, relativePath: batch.audioPath,
            sha256: String(repeating: "a", count: 64), frameCount: identity.sampleCount,
            sourceRanges: [.init(source: identity, batchStartSample: 0)])
        lineage.register(manifest, rawID: batch.id)
        let speech: [Range<Int64>] = [7_277..<12_077, 24_077..<31_277]
        let updates: [Range<Int64>] = [4_077..<19_277, 22_477..<38_477]
        let flags = AudioPreparationMetadata.nativeFirstPassPending + "," + AudioPreparationMetadata.firstPassRepairPending
        let committed = try await queries.updatePendingRawBatchOutcome(batch, text: "Please keep both sentences.",
            transcriptStatus: "needs_repair", detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags,
            nativeSpeechRanges: speech, nativeUpdateRanges: updates)
        XCTAssertTrue(committed)
        let saved = try await queries.getContextEntry(id: batch.id)
        let draft = try XCTUnwrap(saved)
        let replay = try await queries.updatePendingRawBatchOutcome(batch, text: draft.text,
            transcriptStatus: "needs_repair", detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags,
            nativeSpeechRanges: speech, nativeUpdateRanges: [1_077..<1_677])
        XCTAssertFalse(replay)
        let anchor = try XCTUnwrap(lineage.anchors(for: [draft], storeID: store)[batch.id])
        XCTAssertEqual(anchor.recognisedRanges, speech)
        XCTAssertEqual(anchor.nativeUpdateRanges, updates)

        try await queries.updateBatchOutcome(id: batch.id, text: "Edited wording.",
            transcriptStatus: "needs_repair", detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags)
        let edited = try await queries.getContextEntry(id: batch.id)
        let editedDraft = try XCTUnwrap(edited)
        let editedAnchor = try XCTUnwrap(lineage.anchors(for: [editedDraft], storeID: store)[batch.id])
        XCTAssertTrue(editedAnchor.nativeUpdateRanges.isEmpty)

        let selected = try await queries.getOldestUntranscribedBatch()
        let repair = try XCTUnwrap(selected)
        let completed = try await queries.completePendingRawBatch(repair, with: [record(repair)])
        XCTAssertTrue(completed)
        let page = try await queries.getContextPage(from: batch.startTime, to: batch.endTime, limit: 10)
        let sentence = try XCTUnwrap(page.entries.first)
        let sentenceAnchor = try XCTUnwrap(lineage.anchors(for: [sentence], storeID: store)[sentence.id])
        XCTAssertTrue(sentenceAnchor.nativeUpdateRanges.isEmpty)
        XCTAssertNil(lineage.anchors(for: [draft], storeID: store)[draft.id])
    }

    func testDeletionDuringInferenceCannotResurrectAudio() async throws {
        let pending = try await makePending()
        try await queries.deleteTranscription(id: pending.id)
        let committed = try await queries.completePendingRawBatch(pending, with: [record(pending)])
        XCTAssertFalse(committed)
        let rows = try await queries.getTranscriptions(from: pending.startTime, to: pending.endTime)
        XCTAssertTrue(rows.isEmpty)
    }

    func testFailedInsertRollsBackSentencesAndKeepsRawPending() async throws {
        let pending = try await makePending()
        XCTAssertEqual(sqlite3_exec(connection, "CREATE TEMP TRIGGER fail_pending_test BEFORE INSERT ON audio_captures WHEN NEW.text = 'reject' BEGIN SELECT RAISE(ABORT, 'held insert'); END;", nil, nil, nil), SQLITE_OK)
        do {
            _ = try await queries.completePendingRawBatch(pending, with: [record(pending), record(pending, text: "reject")])
            XCTFail("injected second insert failure must propagate")
        } catch {}
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 1)
        let rows = try await queries.getTranscriptions(from: pending.startTime, to: pending.endTime)
        XCTAssertTrue(rows.allSatisfy { $0.text.isEmpty })
    }

    func testIgnoredPendingSentenceRollsBackTheEarlierSentenceAndKeepsRawPending() async throws {
        let pending = try await makePending()
        let sentences = [record(pending), record(pending, text: "A second sentence to save.")]
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER ignore_pending_sentence BEFORE INSERT ON audio_captures
            WHEN NEW.text = 'A second sentence to save.'
            BEGIN SELECT RAISE(IGNORE); END
            """)

        do {
            _ = try await queries.completePendingRawBatch(pending, with: sentences)
            XCTFail("An ignored sentence must fail the whole replacement")
        } catch DatabaseError.queryExecutionFailed {}
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures ORDER BY id"), [pending.id])
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 1)
        let search = try await queries.searchTranscriptions(query: "twelve")
        XCTAssertTrue(search.isEmpty)

        try PipelineSQL.execute(connection, "DROP TRIGGER ignore_pending_sentence")
        let retried = try await queries.completePendingRawBatch(pending, with: sentences)
        XCTAssertTrue(retried)
    }

    func testIgnoredPendingDeleteRollsBackInsertedSentences() async throws {
        let pending = try await makePending()
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER ignore_pending_delete BEFORE DELETE ON audio_captures
            WHEN OLD.id = \(pending.id)
            BEGIN SELECT RAISE(IGNORE); END
            """)

        do {
            _ = try await queries.completePendingRawBatch(pending, with: [record(pending)])
            XCTFail("An ignored raw-row delete must fail the whole replacement")
        } catch DatabaseError.queryExecutionFailed {}
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures ORDER BY id"), [pending.id])
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 1)

        try PipelineSQL.execute(connection, "DROP TRIGGER ignore_pending_delete")
        let retried = try await queries.completePendingRawBatch(pending, with: [record(pending)])
        XCTAssertTrue(retried)
        let replayedDelete = try await queries.deleteTranscription(id: pending.id)
        XCTAssertFalse(replayedDelete)
    }

    func testIgnoredPendingUpdateDoesNotReportAQueuedRepair() async throws {
        let pending = try await makePending()
        let metrics = try preparationMetrics()
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER ignore_pending_update BEFORE UPDATE ON audio_captures
            WHEN OLD.id = \(pending.id)
            BEGIN SELECT RAISE(IGNORE); END
            """)
        do {
            _ = try await queries.updatePendingRawBatchOutcome(pending, text: "A provisional sentence.",
                transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
                qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
            XCTFail("An ignored update cannot publish the outcome")
        } catch DatabaseError.queryExecutionFailed {}
        let remaining = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(remaining?.id, pending.id)
        XCTAssertNil(remaining?.retainedFirstPass)
        XCTAssertEqual(try preparationMetrics(), metrics)

        try PipelineSQL.execute(connection, "DROP TRIGGER ignore_pending_update")
        let retried = try await queries.updatePendingRawBatchOutcome(pending, text: "A provisional sentence.",
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        XCTAssertTrue(retried)
        XCTAssertEqual(try preparationMetrics().count, metrics.count + 1)
    }

    func testIgnoredPendingRepairUpdateDoesNotReportACompletedRepair() async throws {
        let pending = try await makePending()
        let draft = "A provisional sentence."
        let queued = try await queries.updatePendingRawBatchOutcome(pending, text: draft,
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        XCTAssertTrue(queued)
        let selected = try await queries.getOldestUntranscribedBatch()
        let repair = try XCTUnwrap(selected)
        let metrics = try preparationMetrics()
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER ignore_pending_repair BEFORE UPDATE ON audio_captures
            WHEN OLD.id = \(pending.id)
            BEGIN SELECT RAISE(IGNORE); END
            """)

        do {
            _ = try await queries.finishRetainedRepair(repair, cancellation: nil, media: nil) { _ in nil }
            XCTFail("An ignored update cannot finish the retained repair")
        } catch DatabaseError.queryExecutionFailed {}
        let remaining = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(remaining?.id, pending.id)
        XCTAssertEqual(remaining?.retainedFirstPass?.text, draft)
        XCTAssertEqual(try preparationMetrics(), metrics)

        try PipelineSQL.execute(connection, "DROP TRIGGER ignore_pending_repair")
        let retried = try await queries.finishRetainedRepair(repair, cancellation: nil, media: nil) { _ in nil }
        XCTAssertTrue(retried)
        XCTAssertEqual(try preparationMetrics().count, metrics.count + 1)
    }

    func testConflictingSourceOrPathCannotReplacePendingRow() async throws {
        let pending = try await makePending()
        let conflicting = UntranscribedBatch(id: pending.id, startTime: pending.startTime,
            endTime: pending.endTime, source: .system, audioPath: "audio/batch_other.m4a", audioSize: pending.audioSize)
        let committed = try await queries.completePendingRawBatch(conflicting, with: [record(conflicting)])
        XCTAssertFalse(committed)
        let count = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(count, 1)
    }

    func testCancelledPermitCannotPublishOrConsumeRawRow() async throws {
        let pending = try await makePending()
        let cancellation = BackgroundProcessingCancellation()
        cancellation.cancel()
        do {
            _ = try await queries.completePendingRawBatch(pending, with: [record(pending)], cancellation: cancellation)
            XCTFail("Revoked native permission must be checked on the database actor")
        } catch is CancellationError {
        } catch { XCTFail("Unexpected cancellation failure: \(error)") }
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 1)
    }

    func testRetainedFirstPassRejectsStaleRawAndChangedRepairCompletions() async throws {
        let raw = try await makePending()
        let queued = try await queries.updatePendingRawBatchOutcome(raw, text: "Keep invoice number four seven.",
            transcriptStatus: "needs_repair", detectedLanguage: "nn", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        XCTAssertTrue(queued)
        let selected = try await queries.getOldestUntranscribedBatch()
        let repair = try XCTUnwrap(selected)
        XCTAssertTrue(repair.needsFirstPassRepair)
        let staleRaw = try await queries.completePendingRawBatch(raw, with: [record(raw)])
        XCTAssertFalse(staleRaw, "An older raw snapshot cannot consume a newly retained first pass")
        guard !staleRaw else { return }

        try await queries.updateBatchOutcome(id: raw.id, text: "Corrected invoice number four eight.",
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        let staleRepair = try await queries.completePendingRawBatch(repair, with: [record(repair)])
        XCTAssertFalse(staleRepair, "Repair must still match the candidate it ranked")
        let rows = try await queries.getUntranscribedBatches(limit: 1)
        XCTAssertEqual(rows.first?.retainedFirstPass?.text, "Corrected invoice number four eight.")
        XCTAssertEqual(rows.first?.retainedFirstPass?.language, "en")
    }

    func testCompanionFirstPassAdmitsTerminalRawDraftsWithoutWideningContextLookup() async throws {
        let local = AudioPreparationMetadata.retainedLocalDraft
        let fixtures: [(path: String, text: String, flags: String, language: String?, source: AudioSource)] = [
            ("native", "Keep invoice number four seven.", AudioPreparationMetadata.nativeFirstPassPending, nil, .microphone),
            ("aside", "(I heard footsteps outside.)", AudioPreparationMetadata.nativeFirstPassPending, nil, .microphone),
            ("mixed", "*cough* Please ring the bell.", local, "en", .microphone),
            ("window", "Retain the first recorded sentence.", AudioPreparationMetadata.reviewedWindowedExcerpt, nil, .microphone),
            ("local", "Keep this original wording.", local, "en", .microphone),
            ("uncertain", "Please keep these recorded words.", "language_uncertain,variant:raw,language_hint:en,attempts:1,\(local)", "nn", .system),
            ("short", "Seven dollars.", "short_text,variant:raw,language_hint:en,attempts:1,\(local)", "en", .microphone)
        ]
        for fixture in fixtures {
            let path = "audio/\(fixture.path).m4a"
            let id = try await saveCompanionDraft(path: path, text: fixture.text, flags: fixture.flags,
                language: fixture.language, source: fixture.source)
            let companion = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
            let context = try await queries.getContextBatchEntries(batchAudioPath: path)
            XCTAssertEqual(companion.map(\.id), [id], fixture.path)
            XCTAssertEqual(companion.first?.text, fixture.text, fixture.path)
            XCTAssertEqual(companion.first?.qualityFlags, fixture.flags, fixture.path)
            XCTAssertEqual(companion.first?.source, fixture.source, fixture.path)
            XCTAssertTrue(context.isEmpty, fixture.path)
        }
    }

    func testCompanionFirstPassRejectsCuesAndInvalidDraftReceipts() async throws {
        let native = AudioPreparationMetadata.nativeFirstPassPending
        let local = AudioPreparationMetadata.retainedLocalDraft
        let fixtures: [(name: String, text: String, flags: String)] = [
            ("cue", "[music]", AudioPreparationMetadata.reviewedWindowedExcerpt),
            ("room", "[fire crackling]", AudioPreparationMetadata.nativeFirstPassPending),
            ("sound", "[breathing]", native),
            ("movement", "(footsteps)", local),
            ("cough", "*cough*", AudioPreparationMetadata.reviewedWindowedExcerpt),
            ("unreviewed-window", "These words still await repair.", AudioPreparationMetadata.windowedExcerpt),
            ("unrelated-review", "A different review tagged these words.", AudioPreparationMetadata.wordReview),
            ("mixed-state", "These words still await repair.", "\(native),\(AudioPreparationMetadata.firstPassRepairPending)"),
            ("unknown-flag", "These words have an unexpected flag.", "\(native),unexpected"),
            ("wrong-attempt", "The raw receipt claims two attempts.", "variant:raw,language_hint:en,attempts:2,\(local)"),
            ("artifact", "These words have an artifact flag.", "junk_pattern,variant:raw,language_hint:en,attempts:1,\(local)")
        ]
        for fixture in fixtures {
            let path = "audio/\(fixture.name).m4a"
            _ = try await saveCompanionDraft(path: path, text: fixture.text, flags: fixture.flags)
            let companion = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
            XCTAssertTrue(companion.isEmpty, fixture.name)
        }

        let path = "audio/null-in-draft.m4a"
        let id = try await saveCompanionDraft(path: path, text: "Visible prefix.", flags: native)
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET text=text || char(0) || 'hidden suffix' WHERE id=?", [.integer(id)])
        let truncated = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertTrue(truncated.isEmpty, "A truncated prefix cannot stand in for the saved text")
    }

    func testCompanionFirstPassFallsBackOnlyForAnUncontestedOriginal() async throws {
        let path = "audio/contested.m4a"
        let flags = AudioPreparationMetadata.reviewedWindowedExcerpt
        let draft = try await saveCompanionDraft(path: path, text: "Keep the original words.", flags: flags)
        _ = try await saveCompanionDraft(path: "audio/contested.m4a.other", text: "This belongs to another file.", flags: flags)
        let original = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertEqual(original.map(\.id), [draft])
        let row = try XCTUnwrap(original.first)

        for link: String? in [nil, ""] {
            let competing = try await queries.insertTranscription(sessionID: nil, text: "Competing original.",
                startTime: row.startTime, endTime: row.endTime, source: .system, confidence: nil, words: [],
                audioPath: path, batchAudioPath: link, transcriptStatus: "legacy_unclassified")
            let contested = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
            XCTAssertTrue(contested.isEmpty, "A second original contests the path even with a legacy status or empty batch link")
            try await queries.deleteTranscription(id: competing)
        }

        _ = try await queries.insertTranscription(sessionID: nil, text: "A later pass already exists.",
            startTime: row.startTime, endTime: row.endTime, source: row.source, confidence: 0.9, words: [],
            audioPath: path, transcriptionPass: 2, batchAudioPath: path)
        let laterPass = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertTrue(laterPass.isEmpty, "A linked later pass disqualifies the fallback without becoming first-pass evidence")

        let linked = try await queries.insertTranscription(sessionID: nil, text: "The linked first-pass sentence.",
            startTime: row.startTime, endTime: row.endTime, source: row.source, confidence: 0.9, words: [],
            audioPath: path, batchAudioPath: path)
        let companion = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
        let context = try await queries.getContextBatchEntries(batchAudioPath: path)
        XCTAssertEqual(companion.map(\.id), [linked])
        XCTAssertEqual(context, companion)
    }

    func testPreparationMetricsFollowCommittedOutcomesWithoutRecordingContent() async throws {
        _ = try await queries.insertRawBatch(startTime: Date(timeIntervalSince1970: 1_000),
            endTime: Date(timeIntervalSince1970: 1_010), source: .microphone,
            audioPath: "audio/batch_private.m4a", audioSize: 100, deferForLowEnergy: true)
        let rawRows = try await queries.getUntranscribedBatches(limit: 1)
        let raw = try XCTUnwrap(rawRows.first)
        _ = try await queries.updatePendingRawBatchOutcome(raw, text: "Private provisional text.",
            transcriptStatus: "needs_repair", detectedLanguage: "nn", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        let selected = try await queries.getOldestUntranscribedBatch()
        let repair = try XCTUnwrap(selected)
        let token = BackgroundProcessingCancellation()
        await queries.setPendingTransactionWillCommitForTesting { token.cancel() }
        do {
            _ = try await queries.completePendingRawBatch(repair, with: [record(repair)], cancellation: token)
            XCTFail("Cancelled outcome must not be counted as completed")
        } catch is CancellationError {}
        await queries.setPendingTransactionWillCommitForTesting(nil)
        XCTAssertEqual(try preparationMetrics(), [
            "{\"outcome\":\"saved_low_energy\",\"source\":\"microphone\"}",
            "{\"outcome\":\"repair_queued\",\"source\":\"microphone\"}"
        ])
        _ = try await queries.completePendingRawBatch(repair, with: [record(repair)])
        XCTAssertEqual(try preparationMetrics().last,
            "{\"outcome\":\"repair_completed\",\"source\":\"microphone\"}")
        XCTAssertEqual(try preparationMetrics().count, 3)
    }

    func testRawInsertIsVisibleToAnotherConnectionBeforeHistoryCursorCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.db").path
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
        let writer = try XCTUnwrap(handle)
        defer { XCTAssertEqual(sqlite3_close(writer), SQLITE_OK) }
        let backup = try XCTUnwrap(sqlite3_backup_init(writer, "main", connection, "main"))
        XCTAssertEqual(sqlite3_backup_step(backup, -1), SQLITE_DONE)
        XCTAssertEqual(sqlite3_backup_finish(backup), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=WAL", nil, nil, nil), SQLITE_OK)
        var second: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &second, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        let independent = try XCTUnwrap(second)
        defer { XCTAssertEqual(sqlite3_close(independent), SQLITE_OK) }
        let add = AudioTranscriptionQueries(db: writer)
        let start = Date(timeIntervalSince1970: 1_000)
        try await add.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(15),
                                     source: .microphone, audioPath: "audio/first.m4a", audioSize: 200)
        var cursor: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(writer, "SELECT id FROM audio_captures", -1, &cursor, nil), SQLITE_OK)
        defer { sqlite3_finalize(cursor) }
        XCTAssertEqual(sqlite3_step(cursor), SQLITE_ROW)
        XCTAssertEqual(sqlite3_get_autocommit(writer), 1)
        XCTAssertEqual(sqlite3_txn_state(writer, "main"), SQLITE_TXN_READ)
        let id = try await add.insertRawBatch(startTime: start.addingTimeInterval(10), endTime: start.addingTimeInterval(25),
                                              source: .microphone, audioPath: "audio/second.m4a", audioSize: 200)
        XCTAssertEqual(sqlite3_stmt_busy(cursor), 1)
        XCTAssertEqual(try PipelineSQL.integers(independent,
            "SELECT id FROM audio_captures WHERE audio_path='audio/second.m4a' AND transcript_status='pending'"), [id])
    }

    func testPrecancelledRawWriteDoesNotInsertOrRecordASave() async throws {
        let add = try XCTUnwrap(queries)
        let writer = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await add.insertRawBatch(startTime: Date(timeIntervalSince1970: 1_000),
                endTime: Date(timeIntervalSince1970: 1_001), source: .microphone,
                audioPath: "audio/batch_cancelled.m4a", audioSize: 200)
        }
        do {
            _ = try await writer.value
            XCTFail("A cancelled caller should withdraw before starting a write")
        } catch is CancellationError {}
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures"), [0])
        XCTAssertEqual(try preparationMetrics(), [])
    }

    func testRawInsertRetriesAfterForeignTransactionRollsBack() async throws {
        try PipelineSQL.execute(connection, "BEGIN IMMEDIATE")
        defer { if sqlite3_get_autocommit(connection) == 0 { try? PipelineSQL.execute(connection, "ROLLBACK") } }

        let queries = try XCTUnwrap(self.queries)
        let started = expectation(description: "Raw audio writer starts")
        let returnedWhileHeld = expectation(description: "Raw audio writer returns while the foreign transaction is open")
        returnedWhileHeld.isInverted = true
        let releasing = PendingAudioCompletionFlag()
        let start = ContinuousClock.now
        let writer = Task {
            started.fulfill()
            defer { if !releasing.value { returnedWhileHeld.fulfill() } }
            return try await queries.insertRawBatch(startTime: Date(timeIntervalSince1970: 2_000),
                endTime: Date(timeIntervalSince1970: 2_001), source: .microphone,
                audioPath: "audio/batch_retry.m4a", audioSize: 200)
        }
        await fulfillment(of: [started], timeout: 1)
        await fulfillment(of: [returnedWhileHeld], timeout: 0.1)
        XCTAssertEqual(sqlite3_get_autocommit(connection), 0)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures"), [0])
        XCTAssertEqual(try preparationMetrics(), [])
        releasing.set()
        XCTAssertEqual(sqlite3_exec(connection, "ROLLBACK", nil, nil, nil), SQLITE_OK)

        let id = try await writer.value
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(1_500))
        let saved = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(saved.map(\.id), [id])
        XCTAssertEqual(saved.first?.audioPath, "audio/batch_retry.m4a")
        XCTAssertEqual(try preparationMetrics(),
            ["{\"outcome\":\"saved_unclassified\",\"source\":\"microphone\"}"])
    }

    func testRawInsertCannotTakeOverForeignTransactionThatStaysOpen() async throws {
        try PipelineSQL.execute(connection, "CREATE TEMP TABLE transaction_owner (marker INTEGER)")
        try PipelineSQL.execute(connection, "BEGIN IMMEDIATE")
        defer { if sqlite3_get_autocommit(connection) == 0 { try? PipelineSQL.execute(connection, "ROLLBACK") } }
        try PipelineSQL.execute(connection, "INSERT INTO transaction_owner VALUES (42)")

        let start = ContinuousClock.now
        do {
            _ = try await queries.insertRawBatch(startTime: Date(timeIntervalSince1970: 3_000),
                endTime: Date(timeIntervalSince1970: 3_001), source: .microphone,
                audioPath: "audio/batch_busy.m4a", audioSize: 200)
            XCTFail("A raw insert cannot return a receipt while another writer owns the transaction")
        } catch {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(sqlite3_get_autocommit(connection), 0)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT marker FROM transaction_owner"), [42])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures"), [0])
        XCTAssertEqual(try preparationMetrics(), [])

        try PipelineSQL.execute(connection, "ROLLBACK")
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT marker FROM transaction_owner"), [])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures"), [0])
        XCTAssertEqual(try preparationMetrics(), [])
    }

    func testFailedRawCommitDoesNotClaimASaveAndReleasesTheConnection() async throws {
        try PipelineSQL.execute(connection, "PRAGMA foreign_keys=ON")
        try PipelineSQL.execute(connection, "CREATE TABLE required_parent (id INTEGER PRIMARY KEY)")
        try PipelineSQL.execute(connection, """
            CREATE TABLE deferred_child (parent_id INTEGER REFERENCES required_parent(id) DEFERRABLE INITIALLY DEFERRED)
            """)
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER fail_raw_commit AFTER INSERT ON audio_captures
            BEGIN INSERT INTO deferred_child(parent_id) VALUES (1); END
            """)
        do {
            _ = try await makePending()
            XCTFail("A deferred constraint should reject this recording at commit")
        } catch DatabaseError.queryExecutionFailed {}
        XCTAssertEqual(sqlite3_get_autocommit(connection), 1)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT COUNT(*) FROM audio_captures"), [0])
        XCTAssertEqual(try preparationMetrics(), [])
        try PipelineSQL.execute(connection, "DROP TRIGGER fail_raw_commit")
        _ = try await makePending()
        XCTAssertEqual(try preparationMetrics().count, 1)
    }

    func testIgnoredRawInsertCannotReportAnOlderRowOrAddASavedMetric() async throws {
        let pending = try await makePending()
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER ignore_raw_insert BEFORE INSERT ON audio_captures
            WHEN NEW.audio_path = 'audio/batch_ignored.m4a'
            BEGIN
                SELECT RAISE(IGNORE);
            END
            """)
        let before = try preparationMetrics()
        XCTAssertEqual(before, ["{\"outcome\":\"saved_unclassified\",\"source\":\"microphone\"}"])
        sqlite3_set_last_insert_rowid(connection, pending.id)

        do {
            let id = try await queries.insertRawBatch(startTime: Date(timeIntervalSince1970: 4_000),
                endTime: Date(timeIntervalSince1970: 4_001), source: .microphone,
                audioPath: "audio/batch_ignored.m4a", audioSize: 200)
            XCTFail("An ignored insert returned row \(id) without saving a recording")
        } catch {}
        let remaining = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(remaining.map(\.id), [pending.id])
        XCTAssertEqual(try preparationMetrics(), before)
    }

    private func preparationMetrics() throws -> [String] {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(connection,
            "SELECT metadata FROM daily_metrics WHERE metricType = 'audio_preparation' ORDER BY id", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(String(cString: sqlite3_column_text(statement, 0)))
        }
        return result
    }

    func testPendingIdentityRetainsSQLiteMillisecondsWithoutDateRoundTrip() async throws {
        let pending = try await makePending()
        // NSDate's internal reference epoch can lose a fraction when reconstructing this date.
        XCTAssertEqual(sqlite3_exec(connection, "UPDATE audio_captures SET start_time = 10000002, end_time = 10001004;", nil, nil, nil), SQLITE_OK)
        let fetched = try await queries.getUntranscribedBatches(limit: 1)
        let exact = try XCTUnwrap(fetched.first)
        XCTAssertEqual(exact.id, pending.id)
        XCTAssertEqual(exact.startTimeMilliseconds, 10_000_002)
        XCTAssertEqual(exact.endTimeMilliseconds, 10_001_004)
        let completed = try await queries.completePendingRawBatch(exact, with: [record(exact)])
        XCTAssertTrue(completed)
    }

    func testCancellationRollbackCannotEraseAnotherActorsSuccessfulWrite() async throws {
        let pending = try await makePending()
        let token = BackgroundProcessingCancellation()
        let held = expectation(description: "Pending transaction reaches precommit")
        let writerStarted = expectation(description: "Other actor attempts write")
        let otherCompletedWhileHeld = expectation(description: "Other write must wait for transaction mutex")
        otherCompletedWhileHeld.isInverted = true
        let release = DispatchSemaphore(value: 0)
        let completed = PendingAudioCompletionFlag()
        let released = PendingAudioCompletionFlag()
        await queries.setPendingTransactionWillCommitForTesting {
            held.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        let queries = try XCTUnwrap(self.queries)
        let rows = [record(pending)]
        let first = Task {
            try await queries.completePendingRawBatch(pending, with: rows, cancellation: token)
        }
        await fulfillment(of: [held], timeout: 3)
        let mutex = try XCTUnwrap(sqlite3_db_mutex(connection))
        let probe = sqlite3_mutex_try(mutex)
        if probe == SQLITE_OK { sqlite3_mutex_leave(mutex) }
        XCTAssertEqual(probe, SQLITE_BUSY, "Other connection owners must be excluded for the complete transaction")
        let other = AudioTranscriptionQueries(db: connection)
        let second = Task {
            writerStarted.fulfill()
            let id = try await other.insertRawBatch(startTime: Date(timeIntervalSince1970: 2_000),
                endTime: Date(timeIntervalSince1970: 2_001), source: .microphone,
                audioPath: "audio/batch_concurrent.m4a", audioSize: 200)
            completed.set()
            if !released.value { otherCompletedWhileHeld.fulfill() }
            return id
        }
        await fulfillment(of: [writerStarted], timeout: 1)
        await fulfillment(of: [otherCompletedWhileHeld], timeout: 0.15)
        XCTAssertFalse(completed.value)
        token.cancel()
        released.set()
        release.signal()
        do {
            _ = try await first.value
            XCTFail("Revoked transaction must roll back")
        } catch is CancellationError {}
        let otherID = try await second.value
        await queries.setPendingTransactionWillCommitForTesting(nil)
        let remaining = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(Set(remaining.map(\.id)), Set([pending.id, otherID]),
            "An already successful write from another actor must survive cancellation rollback")
    }

    private func makePending() async throws -> UntranscribedBatch {
        _ = try await queries.insertRawBatch(startTime: Date(timeIntervalSince1970: 1_000),
            endTime: Date(timeIntervalSince1970: 1_010), source: .microphone,
            audioPath: "audio/batch_1000.m4a", audioSize: 100)
        let rows = try await queries.getUntranscribedBatches(limit: 1)
        return try XCTUnwrap(rows.first)
    }

    private func saveCompanionDraft(path: String, text: String, flags: String, language: String? = nil,
                                    source: AudioSource = .microphone) async throws -> Int64 {
        let id = try await queries.insertRawBatch(startTime: Date(timeIntervalSince1970: 1_000),
            endTime: Date(timeIntervalSince1970: 1_010), source: source, audioPath: path, audioSize: 100)
        try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_review",
            detectedLanguage: language, audioVariant: "raw", qualityFlags: flags)
        return id
    }

    private func record(_ batch: UntranscribedBatch, text: String = "The invoice total is twelve dollars.") -> AudioTranscriptionQueries.TranscriptionBatchRecord {
        (sessionID: nil, text: text, startTime: batch.startTime, endTime: batch.endTime,
         source: batch.source, confidence: 0.9, words: [], audioPath: batch.audioPath,
         transcriptionPass: 1, batchAudioPath: batch.audioPath, transcriptStatus: "transcribed",
         detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
    }
}

private final class PendingAudioCompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return storage }
    func set() { lock.lock(); storage = true; lock.unlock() }
}
