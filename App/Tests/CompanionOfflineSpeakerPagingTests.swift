import Database
import Foundation
import Shared
import Storage
import XCTest
@testable import App

final class CompanionOfflineSpeakerPagingTests: XCTestCase {
    func testLiveAllHistoryPagesRetainedTurnsWhileDisconnected() async throws {
        let fixture = try await Fixture.make()
        let older = try await fixture.publish(offset: 0, text: "An earlier conversation")
        let newer = try await fixture.publish(offset: 10, text: "A later conversation")
        try await fixture.indexAndRemoveLegacyFiles([older.jobID, newer.jobID])
        try await fixture.owner.configure(nil)

        let to = fixture.time.addingTimeInterval(20)
        let first = try await fixture.owner.speakerHistory(from: .distantPast, to: to, limit: 1)
        XCTAssertEqual(first.items.map(\.jobID), [newer.jobID])
        let next = try XCTUnwrap(first.nextCursor)
        let second = try await fixture.owner.speakerHistory(from: .distantPast, to: to, before: next, limit: 1)
        XCTAssertEqual(second.items.map(\.jobID), [older.jobID])
        XCTAssertNil(second.nextCursor)

        let empty = try await fixture.owner.speakerHistory(from: .distantPast, to: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertFalse(empty.incomplete)
        do {
            _ = try await fixture.owner.speakerPresentations(from: .distantPast, to: to)
            XCTFail("External speaker queries still require valid timestamps")
        } catch CompanionError.invalidPayload {}
        try await fixture.close()
    }

    func testSpeakerHistoryIntersectsTheExactTimestampDomain() throws {
        let epoch = Date(timeIntervalSince1970: 0)
        let upper = Date(timeIntervalSince1970: 253_402_300_000)
        let range = try XCTUnwrap(CompanionBounds.speakerHistoryInterval(from: epoch, to: upper))
        XCTAssertEqual(range.lowerBound.timeIntervalSinceReferenceDate, epoch.timeIntervalSinceReferenceDate.nextUp)
        XCTAssertEqual(range.upperBound.timeIntervalSinceReferenceDate, upper.timeIntervalSinceReferenceDate.nextDown)
        XCTAssertNoThrow(try CompanionBounds.date(range.lowerBound))
        XCTAssertNoThrow(try CompanionBounds.date(range.upperBound))
        XCTAssertNil(try CompanionBounds.speakerHistoryInterval(from: upper, to: upper))
        XCTAssertThrowsError(try CompanionBounds.speakerHistoryInterval(from: upper, to: epoch))
        XCTAssertThrowsError(try CompanionBounds.speakerHistoryInterval(from: Date(timeIntervalSinceReferenceDate: .infinity), to: upper))
        let precise = Date(timeIntervalSinceReferenceDate: 0.123456789)
        XCTAssertEqual(try CompanionBounds.speakerHistoryInterval(from: .distantPast, to: precise)?.upperBound, precise)
    }

    func testDisconnectedCompletedEnrichmentOwnsRepairButQueuedWorkDoesNot() async throws {
        let fixture = try await Fixture.make()
        let completed = try await fixture.publish(offset: 0, text: "Retained completed recording")
        let pending = try await fixture.publish(offset: 10, text: "Pending recording")
        try await fixture.indexAndRemoveLegacyFiles([completed.jobID], queuedIDs: [pending.jobID])
        try await fixture.owner.configure(nil)
        let completeOwned = await fixture.owner.ownsFirstPassRepair(rowID: completed.rowID)
        let pendingOwned = await fixture.owner.ownsFirstPassRepair(rowID: pending.rowID)
        XCTAssertTrue(completeOwned)
        XCTAssertFalse(pendingOwned)
        _ = try await fixture.audio.deleteTranscription(id: completed.rowID)
        fixture.owner.sourceChanged(refreshContext: false)
        let deletedOwned = await fixture.owner.ownsFirstPassRepair(rowID: completed.rowID)
        XCTAssertFalse(deletedOwned, "Retained ownership still requires the current exact source")
        try await fixture.close()
    }

    func testDeletedFirstImportedJobCannotStarveValidSpeakerHistoryAfterDisconnect() async throws {
        try await exerciseDeletedFirst(indexed: false)
    }

    func testIndexedRetainedSpeakerHistoryWorksAfterLegacyFilesAreRemovedAndTransportDisconnects() async throws {
        try await exerciseDeletedFirst(indexed: true)
    }

    func testAutomaticQualityCannotDropNegationFromAggregateOrTurnAcrossIndexAndReconnect() async throws {
        let fixture = try await Fixture.make()
        let original = "Please do not approve the payment."
        let reversed = "Please do approve the payment."
        let aggregate = try await fixture.publish(offset: 0, text: original, enhancedText: reversed, turnText: reversed)
        let turn = try await fixture.publish(offset: 10, text: original, turnText: reversed)
        let safe = try await fixture.publish(offset: 20, text: "Please do not approve the invoice.")
        let from = fixture.time.addingTimeInterval(-1), to = fixture.time.addingTimeInterval(30)
        let legacy = try await fixture.owner.speakerHistory(from: from, to: to)
        XCTAssertEqual(legacy.items.map(\.jobID), [safe.jobID])
        try await fixture.indexAndRemoveLegacyFiles([aggregate.jobID, turn.jobID, safe.jobID])

        let firstPassRows = try await fixture.audio.getContextPage(from: from, to: to).entries
        let originals = firstPassRows.filter { $0.id == aggregate.rowID || $0.id == turn.rowID }
        XCTAssertEqual(originals.map(\.text), [original, original])

        func assertSavedResults(_ owner: CompanionController, disconnected: Bool) async throws {
            let history = try await owner.speakerHistory(from: from, to: to)
            XCTAssertEqual(history.items.map(\.jobID), [safe.jobID])
            let originalPhrase = try await owner.searchSpeakerPresentations(query: "do not approve")
            XCTAssertEqual(originalPhrase.items.map(\.jobID), [safe.jobID])
            let reversedPhrase = try await owner.searchSpeakerPresentations(query: "do approve")
            XCTAssertTrue(reversedPhrase.items.isEmpty)
            let preferred = try await owner.preferredRevisions(for: firstPassRows)
            XCTAssertEqual(preferred.mapValues(\.jobID), [safe.rowID: safe.jobID])
            if disconnected {
                let aggregateOwned = await owner.ownsFirstPassRepair(rowID: aggregate.rowID)
                let turnOwned = await owner.ownsFirstPassRepair(rowID: turn.rowID)
                let safeOwned = await owner.ownsFirstPassRepair(rowID: safe.rowID)
                XCTAssertFalse(aggregateOwned)
                XCTAssertFalse(turnOwned)
                XCTAssertTrue(safeOwned)
            }
        }

        try await fixture.owner.configure(nil)
        try await assertSavedResults(fixture.owner, disconnected: true)
        try await fixture.owner.configure(.init(endpoint: URL(string: "https://companion.invalid")!,
            bearerToken: String(repeating: "a", count: 32)))
        try await assertSavedResults(fixture.owner, disconnected: false)
        try await fixture.owner.close()
        let reopened = fixture.makeOwner()
        try await assertSavedResults(reopened, disconnected: true)
        try await reopened.close()
        try await fixture.close()
    }

    func testWorkerAcceptedRepairCannotDisplaceAgreeingNativePassTwoOrSafeQuality() async throws {
        let fixture = try await Fixture.make()
        let original = "Please do not approve the payment."
        let passTwo = "Please, do not approve the payment."
        let reversed = "Please do approve the payment."
        let evidence = String(repeating: "f", count: 64)
        let quality = try await fixture.publish(offset: 0, text: original, reviewEvidence: evidence)
        let firstPass = try await fixture.audio.getRetainedFirstPassEntry(id: quality.rowID)
        let native = try XCTUnwrap(firstPass)
        let passTwoID = try await fixture.audio.insertTranscription(sessionID: nil, text: passTwo,
            startTime: native.startTime, endTime: native.endTime, source: native.source, confidence: nil, words: [],
            audioPath: native.audioPath, transcriptionPass: 2, batchAudioPath: native.batchAudioPath)
        let repairID = try await fixture.indexAcceptedRepair(qualityID: quality.jobID, reversedText: reversed, evidence: evidence)

        let from = fixture.time.addingTimeInterval(-1), to = fixture.time.addingTimeInterval(10)
        let companionHistory = try await fixture.owner.speakerHistory(from: from, to: to)
        XCTAssertEqual(companionHistory.items.map(\.jobID), [quality.jobID])
        XCTAssertEqual(companionHistory.items.first?.enhancement.turns.map(\.text), [original])
        let compatible = try await fixture.owner.searchSpeakerPresentations(query: "do not approve")
        XCTAssertEqual(compatible.items.map(\.jobID), [quality.jobID])
        let incompatible = try await fixture.owner.searchSpeakerPresentations(query: "do approve")
        XCTAssertTrue(incompatible.items.isEmpty, "Worker attestation must not publish \(repairID)")
        let editor = try await fixture.owner.speakerProposalsForEditing(from: from, to: to)
        XCTAssertEqual(Set(editor.items.map(\.jobID)), [quality.jobID, repairID],
            "An explicit comparison must keep the safer reading even when the worker voted to replace it")
        XCTAssertEqual(editor.items.count, 2)
        let superseded = try await fixture.owner.speakerProposalsForEditing(for: native)
        XCTAssertTrue(superseded.isEmpty, "The original is retained as evidence, but its old Live row is no longer current")
        let selected = try await fixture.audio.getContextEntry(id: passTwoID)
        let specific = try await fixture.owner.speakerProposalsForEditing(for: XCTUnwrap(selected))
        XCTAssertEqual(Set(specific.map(\.jobID)), [quality.jobID, repairID])
        XCTAssertEqual(specific.count, 2)
        let originalTurn = try XCTUnwrap(specific.first { $0.jobID == quality.jobID }?.turnReferences.first)
        let proposedTurn = try XCTUnwrap(specific.first { $0.jobID == repairID }?.turnReferences.first)
        let safe = try await fixture.owner.resolveTurn(originalTurn)
        let alternative = try await fixture.owner.resolveTurn(proposedTurn)
        XCTAssertEqual(safe.sourceIdentity, alternative.sourceIdentity)
        XCTAssertEqual(safe.turn.text, original)
        XCTAssertEqual(alternative.turn.text, reversed)
        let preferred = try await fixture.owner.preferredRevisions(for: [native])
        XCTAssertEqual(preferred[quality.rowID]?.jobID, quality.jobID)

        let nativeHistory = try await fixture.audio.getContextPage(from: from, to: to)
        XCTAssertEqual(nativeHistory.entries.map(\.id), [passTwoID])
        XCTAssertEqual(nativeHistory.entries.map(\.text), [passTwo])
        let visible = try XCTUnwrap(nativeHistory.entries.first)
        let offered = try await fixture.owner.speakerProposalsForEditing(for: visible)
        XCTAssertEqual(Set(offered.map(\.jobID)), [quality.jobID, repairID],
                       "Open the original and its challenger from the pass the recorder actually shows")
        let nativeSearch = try await fixture.adapter.searchAudio(query: .init(text: "\"do not approve\""))
        XCTAssertEqual(nativeSearch.hits.map(\.record.id), [passTwoID])
        XCTAssertEqual(nativeSearch.hits.map(\.record.text), [passTwo])
        try await fixture.close()
    }

    func testFragmentCannotRepublishWholeRecordingTextAgainstItsLastSecond() async throws {
        let fixture = try await Fixture.make()
        let held = try await fixture.publish(offset: 0, text: "The opening words belong to the original.", suffixOnly: true)
        try await fixture.indexAndRemoveLegacyFiles([held.jobID])
        let reference = try await fixture.owner.speakerPresentation(jobID: held.jobID)
        XCTAssertEqual(reference?.enhancement.sourceIdentity.sampleCount, 16_000)
        XCTAssertEqual(reference?.firstPassSourceIdentity.sampleCount, 32_000)
        let retained = try await fixture.audio.getRetainedFirstPassEntry(id: held.rowID)
        let proposals = try await fixture.owner.speakerProposalsForEditing(for: XCTUnwrap(retained))
        XCTAssertTrue(proposals.isEmpty, "A suffix must never be offered as a review of the full recording")
        let from = fixture.time.addingTimeInterval(-1), to = fixture.time.addingTimeInterval(5)
        let page = try await fixture.owner.speakerHistory(from: from, to: to)
        XCTAssertTrue(page.items.isEmpty)
        let hits = try await fixture.owner.searchSpeakerPresentations(query: "opening words")
        XCTAssertTrue(hits.items.isEmpty)
        let firstPass = try await fixture.audio.getContextPage(from: from, to: to)
        XCTAssertEqual(firstPass.entries.map(\.id), [held.rowID])
        try await fixture.close()
    }

    func testEditorChecksDisplayedNativeRevisionAndWholeSourceAfterPromotion() async throws {
        let fixture = try await Fixture.make()
        let saved = try await fixture.publish(offset: 0, text: "We discussed reflection by the drops.",
            enhancedText: "We discussed refraction by the drops.", turnText: "We discussed refraction by the drops.")
        try await fixture.indexAndRemoveLegacyFiles([saved.jobID])
        let retained = try await fixture.audio.getRetainedFirstPassEntry(id: saved.rowID)
        let original = try XCTUnwrap(retained)
        func insert(_ pass: Int, shifted: Bool = false) async throws -> AudioTranscription {
            let id = try await fixture.audio.insertTranscription(sessionID: nil, text: "Saved revision \(pass).",
                startTime: original.startTime, endTime: original.endTime.addingTimeInterval(shifted ? 10 : 0),
                source: original.source, confidence: nil, words: [], audioPath: original.audioPath,
                transcriptionPass: pass, batchAudioPath: original.batchAudioPath)
            let entry = try await fixture.audio.getContextEntry(id: id)
            return try XCTUnwrap(entry)
        }
        let second = try await insert(2)
        let options = try await fixture.owner.speakerProposalsForEditing(for: second)
        XCTAssertEqual(options.map(\.jobID), [saved.jobID])
        let later = try await insert(3)
        let stale = try await fixture.owner.speakerProposalsForEditing(for: second)
        XCTAssertTrue(stale.isEmpty, "A superseded saved sentence cannot open a fresh edit")
        let latest = try await fixture.owner.speakerProposalsForEditing(for: later)
        XCTAssertEqual(latest.map(\.jobID), [saved.jobID])
        let mismatch = try await insert(3, shifted: true)
        let wrong = try await fixture.owner.speakerProposalsForEditing(for: mismatch)
        XCTAssertTrue(wrong.isEmpty, "A shared path does not prove sample coverage")
        let option = try XCTUnwrap(latest.first)
        let turn = try XCTUnwrap(option.enhancement.turns.first)
        let fence = NativeMutationFence()
        fence.invalidate()
        do {
            _ = try await fixture.owner.correctSpeaker(.init(jobID: saved.jobID, speakerID: turn.speakerID,
                displayName: "Ari", expectedRevision: nil), mutationFence: fence)
            XCTFail("A revoked editor cannot change the speaker")
        } catch is CancellationError {}
        let afterClose = try await fixture.owner.speakerPresentation(jobID: saved.jobID)
        XCTAssertTrue(try XCTUnwrap(afterClose).corrections.isEmpty)
        try await fixture.close()
    }

    func testReviewUsesTheOriginalRevisionOnFirstOpenAndRechecksAfterAnEdit() async throws {
        let fixture = try await Fixture.make()
        let saved = try await fixture.publish(offset: 0, text: "We discussed reflection by the drops.",
            enhancedText: "We discussed refraction by the drops.", turnText: "We discussed refraction by the drops.")
        let neighbour = try await fixture.publish(offset: 2, text: "A different conversation.")
        try await fixture.indexAndRemoveLegacyFiles([saved.jobID, neighbour.jobID])
        let firstPass = try await fixture.audio.getRetainedFirstPassEntry(id: saved.rowID)
        let draft = try XCTUnwrap(firstPass)
        let hidden = try await fixture.owner.searchSpeakerPresentations(query: "refraction")
        XCTAssertTrue(hidden.items.isEmpty)
        let options = try await fixture.owner.speakerProposalsForEditing(for: draft)
        XCTAssertEqual(options.map(\.jobID), [saved.jobID])
        let option = try XCTUnwrap(options.first)
        let turn = try XCTUnwrap(option.turnReferences.first)
        let rendered = try await fixture.owner.resolveTurn(turn)
        XCTAssertEqual(rendered.sourceIdentity, option.firstPassSourceIdentity)
        let proposal = "We discussed refraction by the drops."
        XCTAssertEqual(rendered.turn.text, proposal)
        for (text, source, pass) in [("Another saved revision.", AudioSource.microphone, 1),
                                     (draft.text, .system, 1), (draft.text, .microphone, 2)] {
            let unrelated = AudioTranscription(id: draft.id, sessionID: draft.sessionID, text: text, startTime: draft.startTime,
                endTime: draft.endTime, source: source, confidence: draft.confidence, createdAt: draft.createdAt,
                audioPath: draft.audioPath, batchAudioPath: draft.batchAudioPath, transcriptionPass: pass)
            let unauthorized = try await fixture.owner.speakerProposalsForEditing(for: unrelated)
            XCTAssertTrue(unauthorized.isEmpty, "Matching row ID and time alone do not identify a draft")
        }
        _ = try await fixture.owner.correctTranscriptWording(turn, text: proposal)
        let adopted = try await fixture.owner.searchSpeakerPresentations(query: "refraction")
        XCTAssertEqual(adopted.items.map(\.jobID), [saved.jobID])
        let edited = try await fixture.owner.speakerProposalsForEditing(for: draft)
        let replacement = try XCTUnwrap(edited.first?.turnReferences.first)
        XCTAssertNotEqual(replacement, turn)
        do {
            _ = try await fixture.owner.resolveTurn(turn)
            XCTFail("Old playback reference survived a manual revision")
        } catch CompanionError.staleEvidence {}
        _ = try await fixture.owner.correctTranscriptWording(replacement, text: nil)
        let afterUndo = try await fixture.owner.searchSpeakerPresentations(query: "refraction")
        XCTAssertTrue(afterUndo.items.isEmpty)
        let again = try await fixture.owner.speakerProposalsForEditing(for: draft)
        XCTAssertEqual(again.map(\.jobID), [saved.jobID])
        try await fixture.close()
    }

    func testHeldProposalStaysEditableAndAWholeTurnManualCorrectionWinsUntilUndone() async throws {
        let fixture = try await Fixture.make()
        let saved = try await fixture.publish(offset: 0, text: "Please do not approve this transfer.",
            enhancedText: "Please do approve this transfer.", turnText: "Please do approve this transfer.")
        try await fixture.indexAndRemoveLegacyFiles([saved.jobID])
        let from = fixture.time.addingTimeInterval(-1), to = fixture.time.addingTimeInterval(5)
        let held = try await fixture.owner.currentSpeakerPresentation(jobID: saved.jobID)
        XCTAssertNil(held)
        let editor = try await fixture.owner.speakerProposalsForEditing(from: from, to: to)
        let turn = try XCTUnwrap(editor.items.first?.turnReferences.first)
        let correction = "Please hold this transfer."
        _ = try await fixture.owner.correctTranscriptWording(turn, text: correction)
        let visible = try await fixture.owner.currentSpeakerPresentation(jobID: saved.jobID)
        XCTAssertEqual(visible?.enhancement.enhancedText, correction)
        let results = try await fixture.owner.searchSpeakerPresentations(query: "hold this")
        XCTAssertEqual(results.items.map(\.jobID), [saved.jobID])
        _ = try await fixture.owner.correctTranscriptWording(XCTUnwrap(visible?.turnReferences.first), text: nil)
        let undone = try await fixture.owner.currentSpeakerPresentation(jobID: saved.jobID)
        XCTAssertNil(undone)
        let stale = try await fixture.owner.searchSpeakerPresentations(query: "hold this")
        XCTAssertTrue(stale.items.isEmpty)
        try await fixture.close()
    }

    func testExactManualCorrectionPublishesAlongsideAnUnchangedTurnOnly() async throws {
        let fixture = try await Fixture.make()
        let baseline = "Please do not approve this transfer. Check the envelope first."
        let first = "Please do approve this transfer."
        let safe = "Check the envelope first."
        let unsafe = "Check the envelope last."
        let allowed = try await fixture.publish(offset: 0, text: baseline, enhancedText: "\(first) \(safe)",
            turnText: first, secondTurn: safe)
        let blocked = try await fixture.publish(offset: 6, text: baseline, enhancedText: "\(first) \(unsafe)",
            turnText: first, secondTurn: unsafe)
        try await fixture.indexAndRemoveLegacyFiles([allowed.jobID, blocked.jobID])
        let replacement = "Hold the transfer until Monday."
        for job in [allowed, blocked] {
            let prior = try await fixture.owner.currentSpeakerPresentation(jobID: job.jobID)
            XCTAssertNil(prior)
            let editor = try await fixture.owner.speakerPresentation(jobID: job.jobID)
            _ = try await fixture.owner.correctTranscriptWording(XCTUnwrap(editor?.turnReferences.first), text: replacement)
        }
        let page = try await fixture.owner.speakerHistory(from: fixture.time.addingTimeInterval(-1),
                                                         to: fixture.time.addingTimeInterval(10))
        XCTAssertEqual(page.items.map(\.jobID), [allowed.jobID])
        let result = try await fixture.owner.searchSpeakerPresentations(query: "until Monday")
        XCTAssertEqual(result.items.map(\.jobID), [allowed.jobID])
        let visible = try XCTUnwrap(result.items.first)
        XCTAssertEqual(visible.enhancement.turns.map(\.text), [replacement, safe])
        XCTAssertEqual(visible.turnSamples[0]?.sampleCount, 16_000)
        XCTAssertEqual(visible.turnSamples[1]?.startSample, 16_000)
        let leaked = try await fixture.owner.searchSpeakerPresentations(query: "envelope last")
        XCTAssertTrue(leaked.items.isEmpty)
        _ = try await fixture.owner.correctTranscriptWording(XCTUnwrap(visible.turnReferences.first), text: nil)
        let undone = try await fixture.owner.searchSpeakerPresentations(query: "until Monday")
        XCTAssertTrue(undone.items.isEmpty)
        try await fixture.close()
    }

    func testEditedWordsAppearInExactTurnSearchAndRejectStalePlaybackWhenCompanionIsOffline() async throws {
        let fixture = try await Fixture.make()
        let saved = try await fixture.publish(offset: 0, text: "Authored first pass")
        try await fixture.indexAndRemoveLegacyFiles([saved.jobID])
        let before = try await fixture.owner.speakerPresentation(jobID: saved.jobID)
        let reference = try XCTUnwrap(before?.turnReferences.first)
        let original = try await fixture.owner.resolveTurn(reference)
        let revision = try await fixture.owner.correctTranscriptWording(reference, text: "Exact corrected words")
        let after = try await fixture.owner.speakerPresentation(jobID: saved.jobID)
        let correctedRef = try XCTUnwrap(after?.turnReferences.first)
        let corrected = try await fixture.owner.resolveTurn(correctedRef)
        XCTAssertNotEqual(reference, correctedRef)
        XCTAssertEqual(after?.wordingRevisions[0], revision)
        XCTAssertEqual(corrected.turn.text, "Exact corrected words")
        XCTAssertEqual(original.sourceIdentity, corrected.sourceIdentity)
        XCTAssertEqual(corrected.firstPassText, "Authored first pass")
        do { _ = try await fixture.owner.resolveTurn(reference); XCTFail("Stale editor may not play a different turn") }
        catch { XCTAssertEqual(error as? CompanionError, .staleEvidence) }
        let result = try await fixture.owner.searchSpeakerPresentations(query: "corrected words")
        XCTAssertEqual(result.items.map(\.jobID), [saved.jobID])
        _ = try await fixture.audio.deleteTranscription(id: saved.rowID)
        fixture.owner.sourceChanged(refreshContext: false)
        let hidden = try await fixture.owner.searchSpeakerPresentations(query: "corrected words")
        XCTAssertTrue(hidden.items.isEmpty)
        try await fixture.close()
    }

    func testExplicitVoiceLinksFollowProvenVoicesAcrossRecordingsAndUndoAfterRestart() async throws {
        let fixture = try await Fixture.make(), clock = (UUID(), UUID())
        let a = try await fixture.publish(offset: 0, text: "First voice", tracked: "A", clock: clock)
        let b = try await fixture.publish(offset: 10, text: "Second voice", tracked: "B", clock: clock)
        let later = try await fixture.publish(offset: 20, text: "Continuing voice", tracked: "A", clock: clock)
        let unrelated = try await fixture.publish(offset: 30, text: "Other voice", tracked: "A")
        let unknown = try await fixture.publish(offset: 35, text: "Uncertain identity")
        try await fixture.indexAndRemoveLegacyFiles([a.jobID,b.jobID,later.jobID,unrelated.jobID,unknown.jobID])
        func ref(_ owner: CompanionController, _ id: String) async throws -> CompanionTurnReference {
            let row = try await owner.speakerPresentation(jobID: id)
            return try XCTUnwrap(row?.turnReferences.first)
        }
        let first = try await ref(fixture.owner,a.jobID), second = try await ref(fixture.owner,b.jobID)
        let uncertain = try await ref(fixture.owner,unknown.jobID)
        do { _ = try await fixture.owner.changeVoiceLink(first, change: .link(with: uncertain, displayName: "Authored name")); XCTFail("Unknown voice") }
        catch { XCTAssertEqual(error as? CompanionError, .invalidPayload) }
        let request = UUID(), change = CompanionVoiceLinkChange.link(with: second, displayName: "Authored name")
        let id = try await fixture.owner.changeVoiceLink(first, change: change, request: request)
        let replay = try await fixture.owner.changeVoiceLink(first, change: change, request: request)
        XCTAssertEqual(id,replay)
        let continuing = try await fixture.owner.resolveTurn(ref(fixture.owner,later.jobID))
        XCTAssertEqual(continuing.displayLabel,"Authored name")
        XCTAssertEqual(continuing.speakerStatus,.manualName)
        let other = try await fixture.owner.resolveTurn(ref(fixture.owner,unrelated.jobID))
        XCTAssertEqual(other.displayLabel,"Speaker A")
        do { _ = try await fixture.owner.resolveTurn(first); XCTFail("Stale mapping") }
        catch { XCTAssertEqual(error as? CompanionError,.staleEvidence) }
        let fixed = CompanionSpeakerCorrectionCommand(jobID: later.jobID, speakerID: continuing.turn.speakerID, displayName: "Recording-specific name", expectedRevision: nil)
        _ = try await fixture.owner.correctSpeaker(fixed)
        let specific = try await fixture.owner.resolveTurn(ref(fixture.owner,later.jobID))
        XCTAssertEqual(specific.displayLabel,"Recording-specific name")
        try await fixture.owner.close()
        let recall = ProgressiveRecallService(database: fixture.database, adapter: fixture.adapter, configuration: { Shared.CaptureConfig() },
            imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
        let restarted = CompanionController(storageRoot: fixture.root.appendingPathComponent("companion"), nativeStoreID: fixture.native,
            databasePath: fixture.root.appendingPathComponent("recording.db").path, adapter: fixture.adapter, recall: recall, markers: fixture.markers,
            verifiedBytes: { try await fixture.media.verifiedBytes(for: $0) }, policy: {})
        let current = try await ref(restarted,a.jobID)
        let readBack = try await restarted.resolveTurn(current)
        XCTAssertEqual(readBack.displayLabel,"Authored name")
        _ = try await restarted.changeVoiceLink(current, change: .unlink(id: id))
        let restored = try await restarted.resolveTurn(ref(restarted,b.jobID))
        XCTAssertEqual(restored.displayLabel,"Speaker B")
        let preserved = try await restarted.resolveTurn(ref(restarted,later.jobID))
        XCTAssertEqual(preserved.displayLabel,"Recording-specific name")
        try await restarted.close()
        try await fixture.close()
    }

    private func exerciseDeletedFirst(indexed: Bool) async throws {
        let fixture = try await Fixture.make()
        let older = try await fixture.publish(offset: 0, text: "Retained older recording")
        let newer = try await fixture.publish(offset: 10, text: "Deleted newer recording")
        if indexed { try await fixture.indexAndRemoveLegacyFiles([older.jobID, newer.jobID]) }
        let first = try await fixture.owner.speakerPresentations(from: fixture.time.addingTimeInterval(-1),
            to: fixture.time.addingTimeInterval(20), limit: 1)
        XCTAssertEqual(first.items.map(\.jobID), [newer.jobID])
        XCTAssertNotNil(first.nextCursor)
        _ = try await fixture.audio.deleteTranscription(id: newer.rowID)
        fixture.owner.sourceChanged(refreshContext: false)
        try await fixture.owner.configure(nil)
        let offline = try await fixture.owner.speakerPresentations(from: fixture.time.addingTimeInterval(-1),
            to: fixture.time.addingTimeInterval(20), limit: 1)
        XCTAssertEqual(offline.items.map(\.jobID), [older.jobID])
        XCTAssertEqual(offline.items.first?.firstPassText, "Retained older recording")
        XCTAssertTrue(offline.incomplete)
        XCTAssertNil(offline.nextCursor, "The deleted request must advance the bounded cursor")
        let resumed = try await fixture.owner.speakerPresentations(from: fixture.time.addingTimeInterval(-1),
            to: fixture.time.addingTimeInterval(20), before: first.nextCursor, limit: 1)
        XCTAssertEqual(resumed.items.map(\.jobID), [older.jobID])
        let state = await fixture.owner.status()
        XCTAssertEqual(state.state, .unconfigured)
        try await fixture.close()
    }

    private struct Fixture {
        let root: URL
        let database: DatabaseManager
        let adapter: DataAdapter
        let audio: AudioTranscriptionQueries
        let markers: TimelineMarkerService
        let media: MarkerAudioMediaService
        let owner: CompanionController
        let native: UUID
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        static func make() async throws -> Self {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let path = root.appendingPathComponent("recording.db").path
            let database = DatabaseManager(databasePath: path)
            try await database.initialize()
            let pointer = await database.getConnection()
            let audio = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
            let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
                retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
                retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
            try await adapter.initialize()
            let native = try await adapter.evidenceStoreID(source: .native)
            let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { native })
            let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { native })
            let owner = makeOwner(root: root, database: database, adapter: adapter, markers: markers, media: media, native: native)
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            try spool.initialize()
            return .init(root: root, database: database, adapter: adapter, audio: audio, markers: markers, media: media, owner: owner, native: native)
        }
        func makeOwner() -> CompanionController {
            Self.makeOwner(root: root, database: database, adapter: adapter, markers: markers, media: media, native: native)
        }
        private static func makeOwner(root: URL, database: DatabaseManager, adapter: DataAdapter,
                                      markers: TimelineMarkerService, media: MarkerAudioMediaService, native: UUID) -> CompanionController {
            let recall = ProgressiveRecallService(database: database, adapter: adapter, configuration: { Shared.CaptureConfig() },
                imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
            return CompanionController(storageRoot: root.appendingPathComponent("companion"), nativeStoreID: native,
                databasePath: root.appendingPathComponent("recording.db").path, adapter: adapter, recall: recall, markers: markers,
                verifiedBytes: { try await media.verifiedBytes(for: $0) }, policy: {},
                transportWrapper: { _ in PagingFixtureTransport() })
        }
        func publish(offset: TimeInterval, text: String, tracked: String? = nil, clock: (UUID, UUID)? = nil,
                     enhancedText: String? = nil, turnText: String? = nil, reviewEvidence: String? = nil,
                     suffixOnly: Bool = false, secondTurn: String? = nil) async throws -> (jobID: String, rowID: Int64) {
            let start = time.addingTimeInterval(offset)
            let samples = (0..<32000).map { Int16(sin(Double($0) * 2 * .pi * 220 / 16000) * 4000) }
            let pcm = samples.withUnsafeBytes { Data($0) }
            let saved = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: pcm, timestamp: start, source: .microphone)
            let rowID = try await audio.insertTranscription(sessionID: nil, text: text, startTime: start,
                endTime: start.addingTimeInterval(2), source: .microphone, confidence: nil, words: [],
                audioPath: saved.filePath, transcriptionPass: 1, batchAudioPath: saved.filePath)
            let sample = clock == nil ? 0 : Int64(offset * 16000)
            let identity = LiveAudioSampleIdentity(recordingGeneration: clock?.0 ?? UUID(), continuityID: clock?.1 ?? UUID(),
                startSample: sample, sampleCount: 32000, sampleRate: 16000, approximateOrigin: clock == nil ? start : time)
            let manifest = try await media.registerAuthoredBatch(.init(rawBatchID: rowID, relativePath: saved.filePath,
                fileURL: root.appendingPathComponent(saved.filePath), fileSize: saved.fileSize, frameCount: 32000,
                sampleRate: 16000, channels: 1, source: .microphone, startTimestamp: start,
                endTimestamp: start.addingTimeInterval(2), sourceRanges: [.init(source: identity, batchStartSample: 0)]))
            let rows = try await audio.getContextBatchEntries(batchAudioPath: saved.filePath)
            let skip: Int64 = suffixOnly ? 16000 : 0
            let window = LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration,
                continuityID: identity.continuityID, startSample: sample + skip, sampleCount: 32000 - skip,
                sampleRate: 16000, approximateOrigin: identity.approximateOrigin)
            let request = CompanionJobRequest(sourceStoreID: native, observedAt: start.addingTimeInterval(Double(skip) / 16000),
                speaker: .init(sourceIdentity: window, firstPassText: text,
                    media: [.init(sha256: manifest.sha256, byteCount: Int(saved.fileSize),
                        mediaID: CompanionWire.digest(Data(manifest.id.uuidString.lowercased().utf8)),
                        offsetSamples: skip, countSamples: 32000 - skip, sourceStartSample: sample + skip)],
                    firstPassReferences: try CompanionTranscriptSnapshot.firstPassReferences(for: rows, nativeStoreID: native),
                    firstPassSourceIdentity: suffixOnly ? identity : nil))
            let bytes = try CompanionWire.encode(request), id = CompanionWire.digest(bytes)
            let resultBytes = try resultPayload(request: request, id: id, enhancedText: enhancedText ?? text,
                turnText: turnText ?? text, tracked: tracked, reviewEvidence: reviewEvidence, secondTurn: secondTurn)
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            try spool.publish(bytes, to: spool.path("requests", id))
            try spool.publish(resultBytes, to: spool.path("results", id))
            try spool.publish(Data(CompanionWire.digest(resultBytes).utf8), to: spool.path("receipts", id, suffix: ".imported"))
            return (id, rowID)
        }
        private func resultPayload(request: CompanionJobRequest, id: String, enhancedText: String, turnText: String,
                                   tracked: String? = nil, reviewEvidence: String? = nil, secondTurn: String? = nil) throws -> Data {
            let speaker = try XCTUnwrap(request.speaker)
            let sourceObject = try JSONSerialization.jsonObject(with: CompanionWire.encode(speaker.sourceIdentity))
            var turn: [String: Any] = ["start": 0, "end": Double(speaker.sourceIdentity.sampleCount) / 16000,
                                       "text": turnText, "speakerID": id + ":state:unknown",
                                       "speakerLabel": "Unknown speaker", "speakerStatus": "unknown"]
            if let tracked {
                turn["speakerID"] = id + ":cluster:" + tracked
                turn["speakerLabel"] = "Speaker " + tracked
                turn["continuitySpeakerID"] = CompanionWire.digest(Data(tracked.utf8))
                turn["continuitySpeakerLabel"] = "Speaker " + tracked
            }
            var turns = [turn]
            if let secondTurn {
                var second = turn
                turns[0]["end"] = 1.0
                second["start"] = 1.0
                second["text"] = secondTurn
                turns.append(second)
            }
            var enrichment: [String: Any] = ["sourceIdentity": sourceObject,
                "firstPassSHA256": CompanionWire.digest(Data(speaker.firstPassText.utf8)), "enhancedText": enhancedText,
                "automaticNamesCalibrated": false, "modelFingerprint": String(repeating: "a", count: 64), "turns": turns]
            if let reviewEvidence {
                enrichment["qualityEvidenceSHA256"] = reviewEvidence
                enrichment["reviewReasons"] = [CompanionReviewReason.faint.rawValue]
            }
            if let evidence = request.repairQualityEvidenceSHA256 {
                enrichment["qualityEvidenceSHA256"] = evidence
                enrichment["repairDisposition"] = CompanionRepairDisposition.accepted.rawValue
            }
            let result: [String: Any] = ["version": 1, "jobID": id, "kind": "speaker", "sourceStoreID": native.uuidString,
                "speakerEnrichment": enrichment]
            return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        }
        func indexAcceptedRepair(qualityID: String, reversedText: String, evidence: String) async throws -> String {
            try await indexAndRemoveLegacyFiles([qualityID])
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            let index = CompanionDeliveryDatabase(databasePath: spool.root.appendingPathComponent("delivery.db").path, nativeStoreID: native)
            try await index.initialize()
            let record = try await index.record(jobID: qualityID)
            let quality = try XCTUnwrap(record)
            let result = try CompanionWire.decode(CompanionResult.self, data: XCTUnwrap(quality.resultPayload), limit: 2 * 1024 * 1024)
            let original = try XCTUnwrap(result.speakerEnrichment?.enhancedText)
            var repair = try CompanionWire.decode(CompanionJobRequest.self, data: quality.requestPayload, limit: 768 * 1024)
            repair.processingStage = .repair
            repair.repairBaselineSHA256 = CompanionWire.digest(Data(original.utf8))
            repair.repairQualityEvidenceSHA256 = evidence
            let bytes = try CompanionWire.encode(repair), id = CompanionWire.digest(bytes)
            try await index.acknowledgeWithRepair(qualityID: qualityID, payload: bytes)
            let repaired = try resultPayload(request: repair, id: id, enhancedText: reversedText, turnText: reversedText)
            let attestation = try CompanionWire.decode(CompanionResult.self, data: repaired, limit: 2 * 1024 * 1024)
            try CompanionWire.validate(attestation, request: repair, id: id)
            XCTAssertEqual(attestation.speakerEnrichment?.publishedStage(for: repair), .repair)
            try await index.importLegacy(requestPayload: bytes, resultPayload: repaired, stage: .acknowledged)
            try await index.close()
            return id
        }
        func indexAndRemoveLegacyFiles(_ ids: [String], queuedIDs: [String] = []) async throws {
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            let index = CompanionDeliveryDatabase(databasePath: spool.root.appendingPathComponent("delivery.db").path, nativeStoreID: native)
            try await index.initialize()
            for id in ids {
                try await index.importLegacy(requestPayload: spool.read(spool.path("requests", id), limit: 768 * 1024),
                    resultPayload: spool.read(spool.path("results", id), limit: 2 * 1024 * 1024), stage: .imported)
            }
            for id in queuedIDs {
                try await index.importLegacy(requestPayload: spool.read(spool.path("requests", id), limit: 768 * 1024),
                    resultPayload: nil, stage: .queued)
            }
            try await index.completeLegacyMigration(); try await index.close()
            for id in ids {
                try FileManager.default.removeItem(at: spool.path("requests", id))
                try FileManager.default.removeItem(at: spool.path("results", id))
                try FileManager.default.removeItem(at: spool.path("receipts", id, suffix: ".imported"))
            }
        }
        func close() async throws {
            try await owner.close(); try await markers.close(); await adapter.shutdown(); try await database.close()
            try FileManager.default.removeItem(at: root)
        }
    }
}

private struct PagingFixtureTransport: CompanionTransport {
    func publishObject(sha256: String, data: Data) async throws {}
    func publishJob(id: String, data: Data) async throws {}
    func result(id: String) async throws -> Data? { nil }
    func acknowledge(id: String, resultSHA256: String) async throws {}
    func close() async {}
}
