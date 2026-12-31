import Database
import Darwin
import Foundation
import Shared
import Storage
import XCTest
@testable import App
@testable import Retrace

@MainActor
final class CompanionWorkspaceModelTests: XCTestCase {
    func testUnconfiguredAndDisconnectedCatalogRetainsValidatedLabelsAndManualCorrection() async throws {
        let fixture = try await Fixture.make()
        let model = CompanionWorkspaceModel(service: { fixture.owner })
        await model.open(.history(fixture.interval)).value
        XCTAssertEqual(model.presentations.map(\.jobID), [fixture.jobID])
        XCTAssertEqual(model.title, "Companion not configured")
        let presentation = try XCTUnwrap(model.presentations.first)
        XCTAssertEqual(presentation.firstPassText, fixture.row.text)
        let legacyTurn = try XCTUnwrap(presentation.turnReferences.first)
        XCTAssertEqual(model.wordingEditIssue(for: legacyTurn), .legacy)
        model.correctWords(legacyTurn, text: "This legacy recording has no correction index.")
        XCTAssertFalse(model.isSaving)

        let speakerID = try XCTUnwrap(presentation.enhancement.turns.first?.speakerID)
        let before = model.savedRevision
        model.correct(presentation, speakerID: speakerID, name: "Alex (authored fixture)")
        await model.finishPendingWrite()
        XCTAssertNotNil(model.editingScope)
        XCTAssertNotEqual(model.savedRevision, before)
        XCTAssertEqual(model.presentations.first?.corrections.first?.displayName, "Alex (authored fixture)")
        XCTAssertNotNil(model.message)
        try await fixture.owner.configure(nil)
        await model.open(.job(fixture.jobID, fixture.interval)).value
        XCTAssertEqual(model.presentations.map(\.jobID), [fixture.jobID])
        XCTAssertEqual(model.presentations.first?.corrections.first?.displayName, "Alex (authored fixture)")
        XCTAssertEqual(model.presentations.first?.firstPassText, fixture.row.text)
        let state = await fixture.owner.status()
        XCTAssertEqual(state.state, .unconfigured, "Reading retained labels must not configure a transport")

        _ = try await fixture.audio.deleteTranscription(id: fixture.row.id)
        fixture.owner.sourceChanged(.init(.init(targets: [.audioRow(fixture.row.id)])))
        XCTAssertNil(model.editingScope, "Source invalidation closes admission before the MainActor dismissal runs")
        XCTAssertTrue(model.presentations.isEmpty)
        await model.open(.recording(fixture.row)).value
        XCTAssertTrue(model.presentations.isEmpty, "Disconnection cannot bypass current canonical source validation")
        model.hide()
        try await fixture.close()
    }

    func testHeldWordingCanBeAuditionedSavedAsShownAndUndone() async throws {
        try await exerciseHeldWording(for: .microphone)
    }

    func testSystemRecordingOffersHeldWordingAndUndoPreservesOriginal() async throws {
        try await exerciseHeldWording(for: .system)
    }

    private func exerciseHeldWording(for source: AudioSource) async throws {
        let suggested = "Please do approve the payment."
        let fixture = try await Fixture.make(suggested: suggested, indexed: true, source: source)
        let model = CompanionWorkspaceModel(service: { fixture.owner }, playbackService: { fixture.playback })
        XCTAssertTrue(CompanionWorkspaceModel.canReviewWording(fixture.row))
        let preferred = try await fixture.owner.speakerHistory(from: fixture.interval.start, to: fixture.interval.end)
        XCTAssertTrue(preferred.items.isEmpty)
        XCTAssertTrue(model.presentations.isEmpty)

        await model.open(.history(fixture.interval)).value
        XCTAssertEqual(model.presentations.map(\.jobID), [fixture.jobID], "First open must read proposals independently from the preferred history")
        XCTAssertEqual(model.heldJobIDs, [fixture.jobID], "Global review must label the held wording too")
        model.hide()

        await model.open(.recording(fixture.row)).value
        let proposal = try XCTUnwrap(model.presentations.first)
        XCTAssertEqual(model.presentations.map(\.jobID), [fixture.jobID])
        XCTAssertEqual(model.heldJobIDs, [fixture.jobID])
        XCTAssertEqual(proposal.firstPassText, fixture.row.text)
        XCTAssertEqual(proposal.enhancement.enhancedText, suggested)
        let originalReference = try XCTUnwrap(model.playableReference(proposal, index: 0))
        model.toggleEditorPlayback(originalReference)
        try await waitUntil { model.playingTurn == originalReference }
        let playing = await fixture.playback.snapshot()
        XCTAssertEqual(playing.reference, originalReference)
        XCTAssertTrue(playing.isPlaying)
        model.toggleEditorPlayback(originalReference)
        await model.stopPlayback()?.value
        let stopped = await fixture.playback.snapshot()
        XCTAssertFalse(stopped.isPlaying)
        XCTAssertNil(model.playingTurn)

        model.correctWords(originalReference, text: String(repeating: "界", count: 2731))
        XCTAssertEqual(model.message, CompanionWorkspaceModel.WordingEditIssue.tooLong.message)
        XCTAssertFalse(model.isSaving)
        XCTAssertEqual(model.presentations.first?.turnReferences.first, originalReference, "Invalid input leaves the editor and draft available")

        let previous = model.savedRevision
        model.correctWords(originalReference, text: suggested)
        await model.finishPendingWrite()
        XCTAssertNotNil(model.editingScope)
        XCTAssertNotEqual(previous, model.savedRevision)
        XCTAssertNotNil(model.message, "A successful edit acknowledges the save and refreshes its own sheet")
        let saved = try XCTUnwrap(model.presentations.first)
        XCTAssertEqual(saved.enhancement.turns.first?.text, suggested)
        XCTAssertNotNil(saved.wordingRevisions[0], "Saving unchanged suggestion text explicitly records the user's approval")
        XCTAssertTrue(model.heldJobIDs.isEmpty)
        let savedReference = try XCTUnwrap(model.playableReference(saved, index: 0))
        XCTAssertNotEqual(savedReference, originalReference)
        model.toggleEditorPlayback(originalReference)
        XCTAssertNil(model.loadingTurn, "An older turn reference cannot start playback from the new editor")
        let beforeUndo = model.savedRevision
        model.correctWords(savedReference, text: nil)
        await model.finishPendingWrite()
        XCTAssertNotNil(model.editingScope)
        XCTAssertNotEqual(beforeUndo, model.savedRevision)
        XCTAssertEqual(model.heldJobIDs, [fixture.jobID], "Undo restores the held status and leaves the original draft current")
        let undone = try XCTUnwrap(model.presentations.first)
        XCTAssertTrue(undone.wordingRevisions.isEmpty)
        XCTAssertEqual(undone.firstPassText, fixture.row.text)
        XCTAssertEqual(undone.enhancement.captureTrack, source)
        let original = try await fixture.audio.getRetainedFirstPassEntry(id: fixture.row.id)
        XCTAssertEqual(original, fixture.row)
        let status = await fixture.owner.status()
        XCTAssertEqual(status.state, .unconfigured)

        _ = try await fixture.audio.deleteTranscription(id: fixture.row.id)
        fixture.owner.sourceChanged(.init(.init(targets: [.audioRow(fixture.row.id)])))
        XCTAssertNil(model.editingScope)
        XCTAssertTrue(model.presentations.isEmpty)
        await model.open(.recording(fixture.row)).value
        XCTAssertTrue(model.presentations.isEmpty, "Opening a deleted recording cannot bring its held wording back")

        model.hide()
        XCTAssertTrue(model.presentations.isEmpty)
        XCTAssertTrue(model.heldJobIDs.isEmpty)
        try await fixture.close()
    }

    func testLateOpenDoesNotReplaceAnotherEditorScope() async throws {
        let fixture = try await Fixture.make()
        let hold = CompanionEditorReadHold()
        let entered = expectation(description: "First editor's owner lookup is held")
        let model = CompanionWorkspaceModel(service: {
            await hold.pauseFirst { entered.fulfill() }
            return fixture.owner
        })

        let superseded = model.open(.history(fixture.interval))
        await fulfillment(of: [entered], timeout: 3)
        model.hide()
        let later = DateInterval(start: fixture.interval.end.addingTimeInterval(100), duration: 5)
        await model.open(.history(later)).value
        await hold.release()
        await superseded.value

        guard case .history(let actual) = model.editingScope else { return XCTFail("The newer editor must stay open") }
        XCTAssertEqual(actual, later)
        XCTAssertTrue(model.presentations.isEmpty)
        XCTAssertTrue(model.heldJobIDs.isEmpty)
        XCTAssertFalse(model.isLoading)
        model.hide()
        try await fixture.close()
    }

    func testPrivacyRevocationPreventsPublicationOfAnInFlightProposal() async throws {
        let hold = CompanionEditorReadHold()
        let entered = XCTestExpectation(description: "The proposal read has reached the App completion boundary")
        let fixture = try await Fixture.make(metric: { action, _ in
            if action == "operation" { await hold.pauseFirst { entered.fulfill() } }
        })
        let privacy = NativeMutationFence()
        let model = CompanionWorkspaceModel(service: { fixture.owner }, privacyFence: { privacy })
        let read = model.open(.history(fixture.interval))
        await fulfillment(of: [entered], timeout: 3)
        privacy.invalidate()
        XCTAssertNil(model.editingScope)
        await hold.release()
        await read.value
        XCTAssertTrue(model.presentations.isEmpty)
        XCTAssertTrue(model.heldJobIDs.isEmpty)
        XCTAssertFalse(model.isLoading)
        model.hide()
        try await fixture.close()
    }

    func testDismissedEditorCannotCommitQueuedWording() async throws {
        let fixture = try await Fixture.make(suggested: "Please do approve the payment.", indexed: true)
        let hold = CompanionEditorReadHold(after: 1)
        let entered = expectation(description: "The save is held before acquiring its App owner")
        let model = CompanionWorkspaceModel(service: {
            await hold.pauseFirst { entered.fulfill() }
            return fixture.owner
        })
        await model.open(.recording(fixture.row)).value
        let reference = try XCTUnwrap(model.presentations.first?.turnReferences.first)
        model.correctWords(reference, text: "An edit that must never be committed.")
        await fulfillment(of: [entered], timeout: 3)
        model.hide()
        await hold.release()
        await model.finishPendingWrite()
        let current = try await fixture.owner.speakerPresentation(jobID: fixture.jobID)
        XCTAssertTrue(try XCTUnwrap(current).wordingRevisions.isEmpty)
        XCTAssertNil(model.editingScope)
        XCTAssertTrue(model.presentations.isEmpty)
        try await fixture.close()
    }

    func testLaterMicrophonePassesCanOpenReviewForSpokenWords() {
        func recording(pass: Int, source: AudioSource = .microphone, text: String = "Saved words") -> AudioTranscription {
            let time = Date(timeIntervalSince1970: 1_800_000_000)
            return .init(id: 1, sessionID: nil, text: text, startTime: time, endTime: time.addingTimeInterval(1),
                         source: source, confidence: nil, createdAt: time, transcriptionPass: pass)
        }
        for pass in 1...3 { XCTAssertTrue(CompanionWorkspaceModel.canReviewWording(recording(pass: pass))) }
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(recording(pass: 0)))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(recording(pass: 2, source: .system)))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(recording(pass: 2, text: "[silence]")))
    }

    func testSystemCompanionReviewRequiresARecordingLocatorForThatTrack() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let batch = "audio/2027/01/15/batch_1800000000000_system_DD99_01234567.m4a"
        func row(pass: Int = 2, source: AudioSource = .system, batchPath: String? = nil, audioPath: String? = nil,
                 status: String = "transcribed", flags: String? = nil) -> AudioTranscription {
            .init(id: 1, sessionID: nil, text: "Saved words", startTime: time, endTime: time.addingTimeInterval(1),
                  source: source, confidence: nil, createdAt: time, audioPath: audioPath, batchAudioPath: batchPath,
                  transcriptStatus: status, qualityFlags: flags, transcriptionPass: pass)
        }

        for pass in 1...3 {
            XCTAssertTrue(CompanionWorkspaceModel.canReviewWording(row(pass: pass, batchPath: batch)))
        }
        let recovery = "audio/2027/01/15/batch_1800000000000_system_0d0d095a-51dc-4d86-855c-af92c340152b_recovery.wav"
        // Recovery WAV has a separate local review route. The companion decodes a MOV container.
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: recovery)))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: recovery.replacingOccurrences(of: "_system_", with: "_microphone_"))))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: recovery.replacingOccurrences(of: "_recovery.wav", with: ".wav"))))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: batch.replacingOccurrences(of: "1800000000000", with: "+1800000000000"))))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: batch.replacingOccurrences(of: "/2027/", with: "/20\\27/"))))
        let retained = row(pass: 1, audioPath: batch, status: "needs_review", flags: AudioPreparationMetadata.retainedLocalDraft)
        XCTAssertTrue(CompanionWorkspaceModel.canReviewWording(retained))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(audioPath: batch)))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: "/" + batch)))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: batch.replacingOccurrences(of: "_system_", with: "_microphone_"))))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: batch.replacingOccurrences(of: "batch_", with: "sentence_"))))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(batchPath: batch, flags: AudioPreparationMetadata.speechWithCaption)))
        XCTAssertFalse(CompanionWorkspaceModel.canReviewWording(row(source: .zoom, batchPath: batch)))
    }

    func testWordingEditsUseExactOverlapBoundariesAndUTF8Limit() {
        let origin = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 64_000, sampleRate: 16_000, approximateOrigin: Date(timeIntervalSince1970: 1_800_000_000))
        let turns = [
            CompanionSpeakerTurn(start: 0, end: 1, text: "First", speakerID: "first", speakerLabel: "First", speakerStatus: .unknown),
            CompanionSpeakerTurn(start: 0.5, end: 1.5, text: "Second", speakerID: "second", speakerLabel: "Second", speakerStatus: .unknown),
            CompanionSpeakerTurn(start: 1.5, end: 2, text: "Adjacent", speakerID: "first", speakerLabel: "First", speakerStatus: .unknown),
            CompanionSpeakerTurn(start: 2, end: 3, text: "Flagged", speakerID: "first", speakerLabel: "First", speakerStatus: .overlap),
            CompanionSpeakerTurn(start: 3, end: 4, text: "Retimed", speakerID: "first", speakerLabel: "First", speakerStatus: .unknown)
        ]
        let retimed = LiveAudioSampleIdentity(recordingGeneration: origin.recordingGeneration, continuityID: origin.continuityID,
            startSample: 47_999, sampleCount: 16_001, sampleRate: origin.sampleRate, approximateOrigin: origin.approximateOrigin)
        let enhancement = CompanionSpeakerEnrichment(sourceIdentity: origin, firstPassSHA256: "", enhancedText: "",
            turns: turns, automaticNamesCalibrated: false, modelFingerprint: "")
        let presentation = CompanionSpeakerPresentation(jobID: "fixture", nativeStoreID: UUID(), firstPassText: "",
            enhancement: enhancement, corrections: [], turnSamples: [4: retimed], supportsTurnEdits: true)
        XCTAssertEqual(CompanionWorkspaceModel.wordingEditIssues(in: presentation), [0: .overlap, 1: .overlap, 3: .overlap, 4: .overlap])
        XCTAssertNil(CompanionWorkspaceModel.wordingInputIssue(" " + String(repeating: "é", count: 4096) + " "))
        XCTAssertEqual(CompanionWorkspaceModel.wordingInputIssue(String(repeating: "é", count: 4097)), .tooLong)
        XCTAssertEqual(CompanionWorkspaceModel.wordingInputIssue("  "), .empty)
        XCTAssertEqual(CompanionWorkspaceModel.wordingInputIssue("word\0word"), .unsupportedCharacter)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private struct Fixture {
        let root: URL
        let database: DatabaseManager
        let audio: AudioTranscriptionQueries
        let adapter: DataAdapter
        let markers: TimelineMarkerService
        let owner: CompanionController
        let playback: CompanionTurnPlayback
        let row: AudioTranscription
        let jobID: String
        let interval: DateInterval

        static func make(suggested: String? = nil, indexed: Bool = false, source: AudioSource = .microphone,
                         metric: @escaping CompanionController.Metric = { _, _ in }) async throws -> Fixture {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("companion-workspace-ui-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let path = root.appendingPathComponent("recordings.db").path
            let database = DatabaseManager(databasePath: path)
            try await database.initialize()
            let connection = await database.getConnection()
            let audio = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
                retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
                retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
            try await adapter.initialize()
            let native = try await adapter.evidenceStoreID(source: .native)
            let recall = ProgressiveRecallService(database: database, adapter: adapter, configuration: { CaptureConfig() },
                imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
            let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { native })
            let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { native })
            let time = Date(timeIntervalSince1970: 1_800_000_000)
            // The pinned AAC contains 171,707 valid mono frames, excluding encoder priming and remainder.
            let validFrames: Int64 = 171_707
            let end = time.addingTimeInterval(Double(validFrames) / 16_000)
            let original = "Please do not approve the payment."
            let resultWords = suggested ?? original
            // The companion accepts AAC only. A runtime encode can return a local recovery WAV instead.
            let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let bytes = try Data(contentsOf: project.appendingPathComponent(
                "docs/fixtures/responsiveness/2026-09-28/authored-codec-output/existing-quality-based.m4a"))
            guard CompanionWire.digest(bytes) == "56006cfef72a014ceaaf2753340e972291d43a2b62a37b15107dff0aeddf891c" else {
                throw CompanionError.unsafeStorage
            }
            let relative = "audio/2027/01/15/batch_1800000000000_\(source.rawValue)_DD99_01234567.m4a"
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
                startSample: 0, sampleCount: validFrames, sampleRate: 16_000, approximateOrigin: time)
            let rowID = try await audio.insertTranscription(sessionID: nil, text: original, startTime: time,
                endTime: end, source: source, confidence: nil, words: [],
                audioPath: relative, transcriptionPass: 1, batchAudioPath: relative)
            let manifest = try await media.register(.init(rawBatchID: rowID, relativePath: relative,
                fileURL: url, fileSize: Int64(bytes.count), frameCount: validFrames,
                sampleRate: 16_000, channels: 1, source: source, startTimestamp: time, endTimestamp: end,
                sourceRanges: [.init(source: identity, batchStartSample: 0)]))
            let rows = try await audio.getContextBatchEntries(batchAudioPath: relative)
            let row = try XCTUnwrap(rows.first { $0.id == rowID })
            let request = CompanionJobRequest(sourceStoreID: native, observedAt: time,
                speaker: .init(sourceIdentity: identity, firstPassText: original,
                    media: [.init(sha256: manifest.sha256, byteCount: bytes.count,
                        mediaID: CompanionController.mediaID(manifest), offsetSamples: 0, countSamples: validFrames, sourceStartSample: 0)],
                    firstPassReferences: try CompanionTranscriptSnapshot.firstPassReferences(for: rows, nativeStoreID: native, source: source),
                    source: source))
            let requestData = try CompanionWire.encode(request)
            let jobID = CompanionWire.digest(requestData)
            let sourceObject = try JSONSerialization.jsonObject(with: CompanionWire.encode(identity))
            var enrichment: [String: Any] = ["sourceIdentity": sourceObject,
                    "firstPassSHA256": CompanionWire.digest(Data(original.utf8)), "enhancedText": resultWords,
                    "automaticNamesCalibrated": false, "modelFingerprint": String(repeating: "c", count: 64),
                    "turns": [["start": 0, "end": 2, "text": resultWords, "speakerID": jobID + ":state:unknown",
                               "speakerLabel": "Unknown speaker", "speakerStatus": "unknown"]]]
            if source == .system { enrichment["source"] = source.rawValue }
            let result: [String: Any] = ["version": 1, "jobID": jobID, "kind": "speaker", "sourceStoreID": native.uuidString,
                "speakerEnrichment": enrichment]
            let resultData = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            let companionRoot = root.appendingPathComponent("companion")
            let spool = CompanionSpool(root: companionRoot.appendingPathComponent("delivery"), nativeStoreID: native)
            try spool.initialize()
            if indexed {
                let index = CompanionDeliveryDatabase(databasePath: spool.root.appendingPathComponent("delivery.db").path,
                                                      nativeStoreID: native)
                try await index.initialize()
                try await index.importLegacy(requestPayload: requestData, resultPayload: resultData, stage: .imported)
                try await index.completeLegacyMigration()
                try await index.close()
            } else {
                let writer = try spool.acquire()
                defer { Darwin.close(writer) }
                try spool.publish(requestData, to: spool.path("requests", jobID))
                try spool.publish(resultData, to: spool.path("results", jobID))
                try spool.publish(Data(CompanionWire.digest(resultData).utf8), to: spool.path("receipts", jobID, suffix: ".imported"))
            }
            let owner = CompanionController(storageRoot: companionRoot, nativeStoreID: native, databasePath: path,
                adapter: adapter, recall: recall, markers: markers, verifiedBytes: { manifest in
                    guard !manifest.hasRecoveryPCMOrigin else { throw CompanionError.unsafeStorage }
                    return try await media.verifiedBytes(for: manifest)
                },
                policy: {}, metric: metric)
            let playback = CompanionTurnPlayback(controller: owner, media: media, gate: RetracePlaybackGate(), mutedForTesting: true)
            return .init(root: root, database: database, audio: audio, adapter: adapter, markers: markers,
                         owner: owner, playback: playback, row: row, jobID: jobID, interval: .init(start: time, end: end))
        }

        func close() async throws {
            await playback.close()
            try await owner.close()
            try await markers.close()
            await adapter.shutdown()
            try await database.close()
            try FileManager.default.removeItem(at: root)
        }
    }
}

private actor CompanionEditorReadHold {
    private var remaining: Int
    private var continuation: CheckedContinuation<Void, Never>?

    init(after calls: Int = 0) { remaining = calls }

    func pauseFirst(entered: @Sendable () -> Void) async {
        let hold = remaining == 0
        remaining -= 1
        guard hold else { return }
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
