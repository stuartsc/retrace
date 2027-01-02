import AVFoundation
@testable import Database
import Foundation
import os
@testable import Processing
import Shared
import SQLCipher
import Storage
import XCTest
@testable import App

final class WindowedExcerptAudioTests: XCTestCase {
    private enum Route: CaseIterable { case automatic, manual }
    private enum Change { case none, beforeRead, duringInference, atCommit, blankAtCommit, deletion, hold, stop }
    private static let deliveryDraft = "the approved delivery for tomorrow"

    func testPrefixLinkRequiresTheExactUnexpiredTailFromTheSameGrants() throws {
        enum Scenario: CaseIterable { case exact, changedPCM, changedStart, changedLane, changedOutput, disabled, expired }
        for scenario in Scenario.allCases {
            let fixture = PrefixFixture()
            let earlier = try fixture.recording(1, samples: 0..<240)
            try fixture.submit(30..<60)(fixture.result(30..<60, "Other words."))
            try fixture.submit(100..<200)(fixture.result(100..<200, "The green"))
            let first = try XCTUnwrap(fixture.ledger.take(for: earlier, originalPCM: fixture.pcm(0..<240)))
            let prior = try XCTUnwrap(first.excerptLink)
            XCTAssertEqual(first.sourceWindows, [30..<60, 100..<200])
            XCTAssertNil(prior.extendsInputID)

            let laterSamples: Range<Int64> = 80..<40_080
            let later = try fixture.recording(2, samples: laterSamples)
            let opening: Range<Int64> = (scenario == .changedStart ? 200 : 100)..<32_100
            var pcm = fixture.pcm(laterSamples)
            if scenario == .changedPCM { pcm[pcm.startIndex + 40] = 8 }
            if scenario == .disabled {
                fixture.ledger.setEnabled(false)
                fixture.ledger.setEnabled(true)
            }
            let now = fixture.origin.addingTimeInterval(scenario == .expired ? 61 : 0)
            let finish = try fixture.submit(opening, pcm: Data(pcm[(Int(opening.lowerBound - 80) * 2)..<(Int(opening.upperBound - 80) * 2)]),
                lane: scenario == .changedLane ? NativeMutationFence() : fixture.lane,
                output: scenario == .changedOutput ? NativeMutationFence() : fixture.output, now: now)
            finish(fixture.result(opening, "The green leaves are growing."))
            let next = try XCTUnwrap(fixture.ledger.take(for: later, originalPCM: pcm, now: now), "\(scenario)")
            let link = try XCTUnwrap(next.excerptLink)
            XCTAssertEqual(next.sourceWindows, [opening])
            XCTAssertNotEqual(link.lastInputID, prior.lastInputID)
            XCTAssertEqual(link.extendsInputID, scenario == .exact ? prior.lastInputID : nil, "\(scenario)")
        }
    }

    func testDelayedPrefixLinkStaysWithTheOpeningInputAndExpiresWhenAnotherRecordingPublishes() async throws {
        enum Supersession: CaseIterable { case never, beforeOpening, afterOpening }
        for supersession in Supersession.allCases {
            let fixture = PrefixFixture()
            let earlier = try fixture.recording(1, samples: 0..<240)
            try fixture.submit(100..<200)(fixture.result(100..<200, "The green"))
            let first = try XCTUnwrap(fixture.ledger.take(for: earlier, originalPCM: fixture.pcm(0..<240)))
            let prior = try XCTUnwrap(first.excerptLink)

            let laterSamples: Range<Int64> = 80..<300
            let later = try fixture.recording(2, samples: laterSamples)
            let finishOpening = try fixture.submit(100..<250)
            let finishExpansion = try fixture.submit(100..<255)
            let finishOther = try fixture.submit(260..<290)
            let arrival = try XCTUnwrap(fixture.ledger.awaitWindow(for: later, originalPCM: fixture.pcm(laterSamples)))
            func publishIndependent() throws {
                let independentSamples: Range<Int64> = 300..<420
                let independent = try fixture.recording(3, samples: independentSamples)
                try fixture.submit(340..<380)(fixture.result(340..<380, "Some other conversation."))
                XCTAssertNotNil(fixture.ledger.take(for: independent, originalPCM: fixture.pcm(independentSamples)))
            }

            if supersession == .beforeOpening { try publishIndependent() }
            finishOpening(fixture.result(100..<250, "The green leaves."))
            if supersession == .afterOpening { try publishIndependent() }
            var updates: [WindowedRecordingExcerpt] = []
            await arrival.withResults { stream in
                for await excerpt in stream {
                    updates.append(excerpt)
                    if updates.count == 1 {
                        finishExpansion(fixture.result(100..<255, "The green leaves are growing."))
                    } else if updates.count == 2 {
                        finishOther(fixture.result(260..<290, "More words after a pause."))
                    }
                }
            }
            XCTAssertEqual(updates.map(\.sourceWindows), [[100..<250], [100..<255], [100..<255, 260..<290]])
            let opening = try XCTUnwrap(updates.first?.excerptLink)
            let expanded = try XCTUnwrap(updates.dropFirst().first?.excerptLink)
            let revised = try XCTUnwrap(updates.last?.excerptLink)
            if supersession == .never {
                XCTAssertEqual(opening.lastInputID, expanded.lastInputID)
            } else {
                XCTAssertNotEqual(opening.lastInputID, expanded.lastInputID)
            }
            XCTAssertNotEqual(expanded.lastInputID, revised.lastInputID)
            XCTAssertEqual(opening.extendsInputID, supersession == .beforeOpening ? nil : prior.lastInputID)
            XCTAssertEqual(expanded.extendsInputID, supersession == .never ? prior.lastInputID : nil)
            XCTAssertEqual(revised.extendsInputID, expanded.extendsInputID)
        }
    }

    func testADeclinedTailRevisionKeepsTheSavedIdentityAndRequiresTheLongerPCMPrefix() async throws {
        enum Scenario: CaseIterable { case completePrefix, shorterPrefixOnly, equalBounds, reservedBeforeExpansion }
        for scenario in Scenario.allCases {
            let fixture = PrefixFixture()
            let earlierSamples: Range<Int64> = 0..<230
            let earlier = try fixture.recording(1, samples: earlierSamples)
            let finishSaved = try fixture.submit(100..<170)
            let finishDeclined = try fixture.submit(100..<210)
            let first = try XCTUnwrap(fixture.ledger.awaitWindow(for: earlier, originalPCM: fixture.pcm(earlierSamples)))
            finishSaved(fixture.result(100..<170, "Send"))

            let nextSamples: Range<Int64> = 80..<300
            let next = try fixture.recording(2, samples: nextSamples)
            var raw = fixture.pcm(nextSamples)
            if scenario == .shorterPrefixOnly { raw[(180 - 80) * 2] = 8 }
            let opening: Range<Int64> = 100..<(scenario == .equalBounds ? 210 : 250)
            let finishNext = try fixture.submit(opening, pcm: Data(raw[40..<(Int(opening.upperBound - 80) * 2)]))
            let pending: WindowedExcerptArrival?
            if scenario == .reservedBeforeExpansion {
                pending = try XCTUnwrap(fixture.ledger.awaitWindow(for: next, originalPCM: raw))
            } else { pending = nil }
            var offered: [WindowedRecordingExcerpt] = []
            await first.withResults { stream in
                for await excerpt in stream {
                    offered.append(excerpt)
                    if offered.count == 1 { finishDeclined(fixture.result(100..<210, "Don't send")) }
                }
            }
            XCTAssertEqual(offered.map(\.sourceWindows), [[100..<170], [100..<210]])
            let saved = try XCTUnwrap(offered.first)
            let declined = try XCTUnwrap(offered.last)
            XCTAssertFalse(TranscriptRevisionQuality.evaluate(stage: .preview, saved: saved.text, candidate: declined.text,
                confidence: nil, candidateIsClean: true).accept)
            let savedLink = try XCTUnwrap(saved.excerptLink)
            XCTAssertEqual(declined.excerptLink?.lastInputID, savedLink.lastInputID)

            finishNext(fixture.result(opening, "Send the map."))
            let nextExcerpt: WindowedRecordingExcerpt?
            if let pending { nextExcerpt = await pending.result() }
            else { nextExcerpt = fixture.ledger.take(for: next, originalPCM: raw) }
            if scenario == .equalBounds {
                XCTAssertNil(nextExcerpt)
            } else {
                let link = try XCTUnwrap(nextExcerpt?.excerptLink)
                XCTAssertNotEqual(link.lastInputID, savedLink.lastInputID)
                XCTAssertEqual(link.extendsInputID, scenario == .completePrefix ? savedLink.lastInputID : nil)
            }
        }
    }

    func testOnlyTheCurrentInMemoryOriginalRowsExposeTheirPrefixLink() async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        addTeardownBlock { try await store.close() }
        let preview = WindowedRecordingExcerpts(storeID: store.storeID)
        let lane = NativeMutationFence()
        let firstText = "the green"
        let first = try await store.write(source: .microphone, frequency: 440, draft: firstText,
            liveFragments: [(24_000..<28_000, firstText)], preview: preview, lane: lane)
        try await store.queries.updateBatchOutcome(id: first.receipt.rawBatchID, text: firstText,
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let nextText = "the green leaves are growing"
        let next = try await store.write(source: .microphone, frequency: 440, draft: nextText,
            liveFragments: [(8_000..<20_000, nextText)], startSample: 16_000, preview: preview, lane: lane)
        let earlier = try await store.queries.getContextEntry(id: first.receipt.rawBatchID)
        let later = try await store.queries.getContextEntry(id: next.receipt.rawBatchID)
        let oldRow = try XCTUnwrap(earlier)
        let nextRow = try XCTUnwrap(later)
        let anchors = store.lineage.anchors(for: [oldRow, nextRow], storeID: store.storeID)
        let prior = try XCTUnwrap(anchors[oldRow.id]?.excerptLink)
        XCTAssertEqual(anchors[nextRow.id]?.excerptLink?.extendsInputID, prior.lastInputID)

        let restored = ConversationAudioLineage()
        let registered = try await store.markers.audioManifest(relativePath: next.receipt.relativePath)
        let manifest = try XCTUnwrap(registered)
        restored.register(manifest, rawID: nextRow.id)
        XCTAssertNil(restored.anchors(for: [nextRow], storeID: store.storeID)[nextRow.id]?.excerptLink)
        let batches = try await store.queries.getUntranscribedBatches()
        let pending = try XCTUnwrap(batches.first { $0.id == nextRow.id })
        XCTAssertTrue(store.queries.hasLinkedOpening(pending))
        let registeredFirst = try await store.markers.audioManifest(relativePath: first.receipt.relativePath)
        let firstManifest = try XCTUnwrap(registeredFirst)
        // An ambiguous predecessor can no longer be used for a join.
        store.lineage.register(firstManifest, rawID: nextRow.id)
        XCTAssertFalse(store.queries.hasLinkedOpening(pending))

        try await store.queries.updateTranscriptionText(id: nextRow.id, text: "An edited reading.")
        let edited = try await store.queries.getContextEntry(id: nextRow.id)
        let editedRow = try XCTUnwrap(edited)
        XCTAssertNil(store.lineage.anchors(for: [editedRow], storeID: store.storeID)[editedRow.id])
    }

    func testAutomaticFirstPassKeepsTheLinkedLiveOpeningAfterAnUntimedPrefixExtension() async throws {
        try await verifyLinkedLiveOpening(route: .automatic, reading: .untimedPrefix)
    }

    func testManualFirstPassKeepsTheLinkedLiveOpeningAfterAnUntimedPrefixExtension() async throws {
        try await verifyLinkedLiveOpening(route: .manual, reading: .untimedPrefix)
    }

    func testInvalidFirstPassTimingDoesNotDisplaceTheLinkedLiveOpening() async throws {
        for route in Route.allCases {
            try await verifyLinkedLiveOpening(route: route, reading: .overlappingPrefixTiming)
            try await verifyLinkedLiveOpening(route: route, reading: .outOfBoundsPrefixTiming)
        }
    }

    func testFirstPassCanSaveANewSuffixAfterTheLinkedLiveOpeningWithoutAnIndependentReader() async throws {
        for route in Route.allCases {
            try await verifyLinkedLiveOpening(route: route, reading: .untimedSuffix)
        }
    }

    func testAutomaticFirstPassHoldsAnUntimedPrefixAtTheUnlinkedPreviewBoundary() async throws {
        try await verifyUntimedOverlap(route: .automatic, edge: .opening)
    }

    func testManualFirstPassAndRawRetryHoldAnUntimedPrefixAtTheUnlinkedPreviewBoundary() async throws {
        try await verifyUntimedOverlap(route: .manual, edge: .opening)
    }

    func testFirstPassHoldsUntimedWordsFromTheLinkedSuccessor() async throws {
        for route in Route.allCases {
            try await verifyUntimedOverlap(route: route, edge: .ending)
        }
    }

    func testSavedSentencesKeepTheNeighbouringSpeechGuardForQualityReview() async throws {
        for overlapsNeighbour in [true, false] {
            let root = try temporaryRoot()
            addTeardownBlock { try FileManager.default.removeItem(at: root) }
            let store = try await Store(root, origin: Date().addingTimeInterval(-40))
            addTeardownBlock { try await store.close() }
            let preview = WindowedRecordingExcerpts(storeID: store.storeID)
            let lane = NativeMutationFence()
            let earlierText = "The only people left were Annie and I."
            let earlier = try await store.write(source: .microphone, draft: earlierText,
                liveFragments: [(164_000..<180_000, earlierText)], frameCount: 240_000,
                preview: preview, lane: lane).receipt
            try await store.queries.updateBatchOutcome(id: earlier.rawBatchID, text: earlierText,
                transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
                qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
            let saved = "Packed the green jackets near the stairs."
            let target = try await store.write(source: .microphone, draft: saved,
                liveFragments: [(32_000..<68_000, saved)], frameCount: 240_000,
                startSample: 160_000, preview: preview, lane: lane).receipt
            let pending = try await store.queries.getOldestUntranscribedBatch()
            let batch = try XCTUnwrap(pending)
            XCTAssertEqual(batch.id, target.rawBatchID)
            let expectedEdge = NeighbouringSpeech(sampleRate: 16_000, sampleCount: 240_000,
                opening: [4_000..<20_000], ending: [])
            XCTAssertEqual(store.queries.neighbouringSpeech(for: batch), expectedEdge)

            _ = await runFirstPass(in: store, text: saved, architecture: .small, availability: .ready)
            let raw = try await store.queries.getContextEntry(id: target.rawBatchID)
            XCTAssertNil(raw)
            let first = try await store.queries.recordingForRefinement(batchAudioPath: target.relativePath, inputPass: 1)
            let firstReading = try XCTUnwrap(first)
            XCTAssertNil(firstReading.retainedWindowedExcerptID)
            XCTAssertEqual(firstReading.inputText, saved)
            XCTAssertEqual(store.queries.neighbouringSpeech(for: firstReading), expectedEdge)

            // The same added word is supportable after the earlier recording's
            // speech. The reading inside its window must keep the saved words.
            let candidate = "I packed the green jackets near the stairs."
            let added = overlapsNeighbour ? 0.5..<0.6875 : 1.5..<1.6875
            let retainedTiming = (0..<7).map { index in
                let start = 2.125 + Double(index) * 0.25
                return start..<(start + 0.1875)
            }
            let model = QualityFixtureModel(text: candidate, response: .timed, architecture: .largeV3Turbo,
                timing: [added] + retainedTiming) {}
            let liveReader = LiveAudioContextReader(database: store.database)
            addTeardownBlock { await liveReader.close() }
            let quality = AudioRefinementManager(transcriptionService: model, transcriptionQueries: store.queries,
                audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root,
                mediaReader: store.registeredReviewReader(), automaticReader: { liveReader })
            let stats = await quality.processAllPendingRefinements(maxBatches: 1,
                recentSince: target.startTimestamp.addingTimeInterval(-1))
            XCTAssertEqual(stats.attemptedCount, 1)
            XCTAssertEqual(stats.failedCount, 0)
            XCTAssertEqual(stats.keptCount, overlapsNeighbour ? 1 : 0)
            XCTAssertEqual(stats.refinedCount, overlapsNeighbour ? 0 : 1)
            let hits = try await store.queries.searchTranscriptions(query: "jackets")
            XCTAssertEqual(hits.map(\.text), [overlapsNeighbour ? saved : candidate])
            XCTAssertEqual(hits.map(\.transcriptionPass), [overlapsNeighbour ? 1 : 2])
            XCTAssertEqual(hits.map(\.audioPath), [target.relativePath])
            if !overlapsNeighbour {
                let second = try await store.queries.recordingForRefinement(batchAudioPath: target.relativePath, inputPass: 2)
                let secondReading = try XCTUnwrap(second)
                XCTAssertEqual(secondReading.inputText, candidate)
                XCTAssertEqual(store.queries.neighbouringSpeech(for: secondReading), expectedEdge)
            }
        }
    }

    private enum OverlapEdge { case opening, ending }

    private func verifyUntimedOverlap(route: Route, edge: OverlapEdge) async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root, origin: Date().addingTimeInterval(-40))
        addTeardownBlock { try await store.close() }
        let preview = WindowedRecordingExcerpts(storeID: store.storeID)
        let lane = NativeMutationFence()

        func markReviewed(_ recording: PersistedAudioBatchReceipt, text: String) async throws -> AudioTranscription {
            try await store.queries.updateBatchOutcome(id: recording.rawBatchID, text: text,
                transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
                qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
            let row = try await store.queries.getContextEntry(id: recording.rawBatchID)
            return try XCTUnwrap(row)
        }

        let earlierText = "We walked past the flowering jacarnda."
        let earlier = try await store.write(source: .microphone, draft: earlierText,
            liveFragments: [(150_000..<215_000, earlierText)], frameCount: 240_000,
            preview: preview, lane: lane).receipt
        var neighbours = [try await markReviewed(earlier, text: earlierText)]

        let opening = "Robins landed softly beside tall grasses."
        let ending = "Cool winds moved gently across open fields."
        let draft = "\(opening) \(ending)"
        let target = try await store.write(source: .microphone, draft: draft,
            liveFragments: [(55_000..<132_000, opening), (192_000..<219_000, ending)],
            frameCount: 240_000, startSample: 160_000, preview: preview, lane: lane).receipt

        let candidate: String
        if edge == .opening {
            candidate = "Flowering jacaranda. \(draft)"
        } else {
            let pending = try await store.queries.getOldestUntranscribedBatch()
            let batch = try XCTUnwrap(pending)
            XCTAssertEqual(batch.id, target.rawBatchID)
            let verified = try await store.registeredQualityReader().decode(batch, at: target.fileURL)
            let edges = FirstPassOverlap(batch, queries: store.queries)
            let before = try XCTUnwrap(edges.rechecking(verified.media, for: batch, queries: store.queries))
            XCTAssertTrue(before.isCurrent())
            let expandedEnding = "Cool winds moved gently across open fields beneath violet clouds"
            let successorText = "\(expandedEnding) as dusk fell."
            let successor = try await store.write(source: .microphone, draft: successorText,
                liveFragments: [(32_000..<104_000, successorText)], frameCount: 240_000,
                startSample: 320_000, preview: preview, lane: lane).receipt
            neighbours.append(try await markReviewed(successor, text: successorText))
            candidate = "\(opening) \(expandedEnding)."
            // Another excerpt arrived between assessment and the write. The
            // media itself is still sound. The earlier approval is stale.
            XCTAssertTrue(verified.media.isCurrent())
            XCTAssertFalse(before.isCurrent())
            do {
                try await edges.complete(batch, with: [(
                    nil, candidate, batch.startTime, batch.endTime, batch.source, nil, [],
                    batch.audioPath, 1, batch.audioPath, "transcribed", "en", "raw", nil
                )], media: verified.media, queries: store.queries)
                XCTFail("A stale overlap snapshot must not commit")
            } catch is CancellationError {
                // The automatic worker reschedules cancellations without
                // counting them as a failed attempt against this recording.
                XCTAssertFalse(Task.isCancelled)
            }
        }

        let pendingTarget = try await store.queries.getContextEntry(id: target.rawBatchID)
        let original = try XCTUnwrap(pendingTarget)
        XCTAssertEqual(original.transcriptStatus, "pending")
        let anchors = store.lineage.anchors(for: neighbours + [original], storeID: store.storeID)
        let targetAnchor = try XCTUnwrap(anchors[target.rawBatchID])
        let targetLink = try XCTUnwrap(targetAnchor.excerptLink)
        XCTAssertEqual(anchors[earlier.rawBatchID]?.recognisedRanges, [150_000..<215_000])
        XCTAssertEqual(targetAnchor.identity.startSample, 160_000)
        XCTAssertEqual(targetAnchor.recognisedRanges, [215_000..<292_000, 352_000..<379_000])
        XCTAssertNil(targetLink.extendsInputID)
        if edge == .ending {
            let successor = try XCTUnwrap(neighbours.last)
            let successorAnchor = try XCTUnwrap(anchors[successor.id])
            XCTAssertEqual(successorAnchor.recognisedRanges, [352_000..<424_000])
            XCTAssertEqual(successorAnchor.excerptLink?.extendsInputID, targetLink.lastInputID)
        }

        let bytes = try Data(contentsOf: target.fileURL)
        let pcm = try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: target.frameCount)
        let model = QualityFixtureModel(text: candidate, architecture: .small,
            expectedWordLevel: route == .manual) {}

        func assertDraft(status: String, flags: String) async throws {
            let retained = try await store.queries.getContextEntry(id: target.rawBatchID)
            XCTAssertEqual(retained?.text, draft, "\(route), \(edge)")
            XCTAssertEqual(retained?.transcriptStatus, status, "\(route), \(edge)")
            XCTAssertEqual(retained?.qualityFlags, flags, "\(route), \(edge)")
            XCTAssertEqual(retained?.audioPath, original.audioPath)
            XCTAssertEqual(retained?.startTime, original.startTime)
            XCTAssertEqual(retained?.endTime, original.endTime)
            let replacements = try await store.queries.getContextBatchEntries(batchAudioPath: target.relativePath)
            XCTAssertTrue(replacements.isEmpty, "\(route), \(edge)")
            if let retained {
                XCTAssertEqual(store.lineage.anchors(for: [retained], storeID: store.storeID)[retained.id], targetAnchor)
            }
            for neighbour in neighbours {
                let after = try await store.queries.getContextEntry(id: neighbour.id)
                XCTAssertEqual(after, neighbour)
            }
        }

        switch route {
        case .automatic:
            await runFirstPass(in: store, model: model, availability: .ready)
        case .manual:
            let backfill = store.manualReader(model)
            let firstPass = await backfill.processAllPendingBatches(maxBatches: 1)
            XCTAssertEqual(firstPass.keptCount, 1, "\(edge)")
            XCTAssertEqual(firstPass.processedCount, 0, "\(edge)")
            XCTAssertEqual(firstPass.failedCount, 0, "\(edge)")
            try await assertDraft(status: "needs_repair", flags: AudioPreparationMetadata.windowedExcerpt)
            let pending = try await store.queries.getUntranscribedBatches()
            XCTAssertEqual(pending.map(\.id), [target.rawBatchID])
            XCTAssertEqual(pending.first?.windowedExcerpt?.rawAttempted, true)
            let retry = await backfill.processAllPendingBatches(maxBatches: 1)
            XCTAssertEqual(retry.keptCount, 1, "\(edge)")
            XCTAssertEqual(retry.processedCount, 0, "\(edge)")
            XCTAssertEqual(retry.failedCount, 0, "\(edge)")
        }
        let inputs = await model.inputs
        XCTAssertEqual(inputs, route == .automatic ? [pcm] : [pcm, pcm], "\(edge)")
        try await assertDraft(status: "needs_review", flags: AudioPreparationMetadata.reviewedWindowedExcerpt)

        let reader = LiveAudioContextReader(database: store.database)
        addTeardownBlock { await reader.close() }
        let selection = try await reader.selectAutomaticRefinement(inputPass: 1,
            scope: .newestSince(target.startTimestamp.addingTimeInterval(-1)), cursor: nil,
            excluding: neighbours.compactMap(\.audioPath), requireNearbyContext: false)
        guard case .candidate(let independent) = selection else {
            return XCTFail("The original never became eligible for independent review: \(route), \(edge)")
        }
        XCTAssertEqual(independent.path, target.relativePath)
    }

    private enum LinkedReading { case untimedPrefix, overlappingPrefixTiming, outOfBoundsPrefixTiming, untimedSuffix }

    private func verifyLinkedLiveOpening(route: Route, reading: LinkedReading) async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root, origin: Date().addingTimeInterval(-40))
        addTeardownBlock { try await store.close() }
        let preview = WindowedRecordingExcerpts(storeID: store.storeID)
        let lane = NativeMutationFence()
        let earlierOpening = "We checked the tide then"
        let earlierTail = "We planned to visit the b..."
        let earlierText = "\(earlierOpening) \(earlierTail)"
        let earlier = try await store.write(source: .microphone, draft: earlierText,
            liveFragments: [(160_500..<193_400, earlierOpening), (193_400..<228_060, earlierTail)],
            frameCount: 240_000, preview: preview, lane: lane).receipt
        try await store.queries.updateBatchOutcome(id: earlier.rawBatchID, text: earlierText,
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)

        let joinedOpening = "We planned to visit the beach together yesterday."
        let candidate = reading == .untimedSuffix ? "We planned to visit the beach together yesterday morning."
            : "Then we planned to visit the beach together yesterday."
        var timing: [Range<Double>]? = nil
        if reading == .overlappingPrefixTiming || reading == .outOfBoundsPrefixTiming {
            // Return every word, but supply either overlapping intervals or
            // a last word that exceeds the fifteen-second recording.
            var ranges = [1.92..<2.08, 2.12..<2.26, 2.30..<2.53, 2.57..<2.73, 2.78..<3.02,
                          3.06..<3.21, 3.25..<3.61, 3.65..<3.94, 4.02..<4.26]
            if reading == .overlappingPrefixTiming {
                ranges[0] = 1.92..<2.18
            } else {
                ranges[8] = 14.90..<15.15
            }
            timing = ranges
        }
        let later = try await store.write(source: .microphone, draft: joinedOpening,
            liveFragments: [(33_400..<112_000, joinedOpening)], frameCount: 240_000,
            startSample: 160_000, preview: preview, lane: lane).receipt
        let first = try await store.queries.getContextEntry(id: earlier.rawBatchID)
        let second = try await store.queries.getContextEntry(id: later.rawBatchID)
        let originalEarlier = try XCTUnwrap(first)
        let originalLater = try XCTUnwrap(second)
        let anchors = store.lineage.anchors(for: [originalEarlier, originalLater], storeID: store.storeID)
        let earlierLink = try XCTUnwrap(anchors[earlier.rawBatchID]?.excerptLink)
        let laterLink = try XCTUnwrap(anchors[later.rawBatchID]?.excerptLink)
        XCTAssertEqual(laterLink.extendsInputID, earlierLink.lastInputID)
        XCTAssertEqual(originalLater.transcriptStatus, "pending")

        let bytes = try Data(contentsOf: later.fileURL)
        let pcm = try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: later.frameCount)
        let response: QualityFixtureModel.Response = timing == nil ? .untimed : .timed
        let model = QualityFixtureModel(text: candidate, response: response, architecture: .small, timing: timing,
                                        expectedWordLevel: true) {}
        let backfill: AudioBackfillManager?
        switch route {
        case .automatic:
            await runFirstPass(in: store, model: model, availability: reading == .untimedSuffix ? .unavailable : .ready,
                               authority: LocalReviewAuthority(.standalone).admission)
            backfill = nil
        case .manual:
            let owner = AudioBackfillManager(transcriptionService: model, transcriptionQueries: store.queries,
                audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root,
                windowedQualityReader: store.registeredQualityReader())
            backfill = owner
            let result = await owner.processAllPendingBatches(maxBatches: 1)
            XCTAssertEqual(result.keptCount, reading == .untimedSuffix ? 0 : 1, "\(reading)")
            XCTAssertEqual(result.processedCount, reading == .untimedSuffix ? 1 : 0, "\(reading)")
            XCTAssertEqual(result.failedCount, 0, "\(reading)")
        }
        let inputs = await model.inputs
        XCTAssertEqual(inputs, [pcm])

        let earlierAfterReading = try await store.queries.getContextEntry(id: earlier.rawBatchID)
        XCTAssertEqual(earlierAfterReading, originalEarlier)
        if reading == .untimedSuffix {
            let saved = try await store.queries.getContextBatchEntries(batchAudioPath: later.relativePath)
            XCTAssertEqual(saved.map(\.text), [candidate], "\(route)")
            XCTAssertEqual(saved.map(\.transcriptionPass), [1], "\(route)")
            return
        }

        func assertStillLinked() async throws -> AudioTranscription? {
            let laterAfterReading = try await store.queries.getContextEntry(id: later.rawBatchID)
            XCTAssertEqual(laterAfterReading?.text, joinedOpening, "\(route), \(reading)")
            let current = [earlierAfterReading, laterAfterReading].compactMap { $0 }
            let currentAnchors = store.lineage.anchors(for: current, storeID: store.storeID)
            XCTAssertEqual(currentAnchors[earlier.rawBatchID]?.excerptLink, earlierLink)
            XCTAssertEqual(currentAnchors[later.rawBatchID]?.excerptLink, laterLink)
            let replacements = try await store.queries.getContextBatchEntries(batchAudioPath: later.relativePath)
            XCTAssertTrue(replacements.isEmpty, "An untimed reading must not displace the linked original row")
            return laterAfterReading
        }

        let retained = try await assertStillLinked()
        if let backfill, retained?.transcriptStatus == "needs_repair" {
            let pending = try await store.queries.getUntranscribedBatches()
            XCTAssertEqual(pending.map(\.id), [later.rawBatchID])
            let retry = await backfill.processAllPendingBatches(maxBatches: 1)
            XCTAssertEqual(retry.keptCount, 1)
            XCTAssertEqual(retry.failedCount, 0)
            let retryInputs = await model.inputs
            XCTAssertEqual(retryInputs, [pcm, pcm])
            let afterRetry = try await assertStillLinked()
            XCTAssertEqual(afterRetry?.transcriptStatus, "needs_review")
        }

        let reader = LiveAudioContextReader(database: store.database)
        addTeardownBlock { await reader.close() }
        let selection = try await reader.selectAutomaticRefinement(inputPass: 1,
            scope: .newestSince(later.startTimestamp.addingTimeInterval(-1)), cursor: nil,
            excluding: [], requireNearbyContext: false)
        guard case .candidate(let independent) = selection else {
            return XCTFail("The linked original never became eligible for independent review: \(route), \(reading)")
        }
        XCTAssertEqual(independent.path, later.relativePath)
    }

    private struct PrefixFixture {
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let lane = NativeMutationFence(), output = NativeMutationFence()
        let origin = Date(), generation = UUID(), continuity = UUID()

        func pcm(_ samples: Range<Int64>) -> Data { Data(repeating: 7, count: samples.count * 2) }

        private func identity(_ samples: Range<Int64>) -> LiveAudioSampleIdentity {
            .init(recordingGeneration: generation, continuityID: continuity, startSample: samples.lowerBound,
                sampleCount: Int64(samples.count), sampleRate: 16_000, approximateOrigin: origin)
        }

        func recording(_ id: Int64, samples: Range<Int64>) throws -> NativeFirstPassBatch {
            try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: "audio/prefix_\(id).m4a",
                encodedSHA256: String(repeating: "a", count: 64), frameCount: Int64(samples.count), source: .system,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: identity(samples), batchStartSample: 0)],
                mappingIncomplete: false))
        }

        func submit(_ samples: Range<Int64>, pcm: Data? = nil, lane: NativeMutationFence? = nil,
                    output: NativeMutationFence? = nil, now: Date? = nil) throws -> WindowedRecordingExcerpts.Completion {
            try XCTUnwrap(ledger.submit(identity: identity(samples), samples: samples, pcm: pcm ?? self.pcm(samples),
                source: .system, lane: lane ?? self.lane, output: output ?? self.output, now: now ?? origin))
        }

        func result(_ samples: Range<Int64>, _ text: String) -> VoiceRecognitionUpdate {
            .init(source: identity(samples), startSample: samples.lowerBound, endSample: samples.upperBound,
                text: text, tokens: [], isFinal: false)
        }
    }

    func testAutomaticAndManualQualityUseOnlyTheRegisteredAudioAfterRestart() async throws {
        for route in Route.allCases {
            try await quality(route, change: .beforeRead)
            try await quality(route, change: .none)
        }
    }

    func testSelectedRecordingProcessesOnlyTheOlderQuietRowAndRejectsDuplicateClicks() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root, origin: Date().addingTimeInterval(-172_800))
        let older = try await store.rawRecording(start: 0, lowEnergy: true)
        let other = try await store.rawRecording(start: 160_000)
        XCTAssertTrue(AppCoordinator.canRequestTranscription(for: older))
        let unavailable = AppCoordinator(services: ServiceContainer(inMemory: true))
        let refusedModel = await unavailable.transcribeSelectedRecording(older)
        XCTAssertEqual(refusedModel, .modelUnavailable)
        let model = QualityFixtureModel(response: .timed) {}
        let manager = store.manualReader(model)
        let refused = await manager.processSelectedRecording(older, storeID: store.storeID)
        XCTAssertEqual(refused, .busy)
        let results = await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                let wrong = await manager.processSelectedRecording(older, storeID: UUID())
                let first = await manager.processSelectedRecording(older, storeID: store.storeID)
                let stale = await manager.processSelectedRecording(older, storeID: store.storeID)
                return [wrong, first, stale]
            }
        }
        XCTAssertEqual(results, [.changed, .saved, .changed])
        let inputs = await model.inputs
        XCTAssertEqual(inputs.count, 1)
        let untouched = try await store.queries.getContextEntry(id: other.id)
        XCTAssertEqual(untouched, other)
        let found = try await store.queries.searchTranscriptions(query: "approved")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.batchAudioPath, older.audioPath)
        if let result = found.first { XCTAssertFalse(AppCoordinator.canRequestTranscription(for: result)) }
        try await store.close()
    }

    func testSelectedRecordingSavesSpokenWordsAndQueuesCaptionForAnotherPass() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        let row = try await store.rawRecording(start: 0, expectsManifest: true)
        let path = try XCTUnwrap(row.audioPath)
        if path.hasSuffix(".m4a") { XCTAssertTrue(RegisteredAACPath.requiresManifest(path)) }
        let model = QualityFixtureModel(text: "(door closes) Can you bring the blue book?", response: .timed) {}
        let manager = store.manualReader(model)
        let result = await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                await manager.processSelectedRecording(row, storeID: store.storeID)
            }
        }
        XCTAssertEqual(result, .reviewQueued)
        let queued = try await store.queries.getOldestRepairBatch()
        XCTAssertEqual(queued?.id, row.id)
        let saved = try await store.queries.getContextEntry(id: row.id)
        XCTAssertEqual(saved?.audioPath, row.audioPath)
        XCTAssertEqual(saved?.transcriptStatus, "needs_repair")
        XCTAssertTrue(saved?.text.contains("bring the blue book") == true)
        let inputs = await model.inputs
        XCTAssertEqual(inputs.count, 1)
        try await store.close()
    }

    func testSelectedRecordingCannotGuessUnregisteredAudioOrCommitAfterStop() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        let unregistered = try await store.rawRecording(start: 0, register: false)
        let target = try await store.rawRecording(start: 48_000)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let model = QualityFixtureModel(response: .timed) { permit.cancellation.cancel() }
        let manager = store.manualReader(model)
        let outcomes = await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            await BackgroundProcessingContext.$permit.withValue(permit) {
                let unverified = await manager.processSelectedRecording(unregistered, storeID: store.storeID)
                let stopped = await manager.processSelectedRecording(target, storeID: store.storeID)
                return [unverified, stopped]
            }
        }
        XCTAssertEqual(outcomes, [.verificationUnavailable, .cancelled])
        let inputs = await model.inputs
        XCTAssertEqual(inputs.count, 1)
        for expected in [unregistered, target] {
            let row = try await store.queries.getContextEntry(id: expected.id)
            XCTAssertEqual(row, expected)
        }
        try await store.close()
    }

    func testRawAACWaitsForRegistrationAcrossRestartThenSavesTheExactRecording() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await Store(root)
        let picked = try await first.write(source: .microphone, expectsManifest: true)
        guard !AudioRecoveryPath.isRecording(picked.receipt.relativePath) else {
            try await first.close()
            throw XCTSkip("AAC encoding unavailable. Recovery PCM has a separate durable journal.")
        }
        XCTAssertTrue(RegisteredAACPath.requiresManifest(picked.receipt.relativePath))
        try await first.queries.updateBatchOutcome(id: picked.selection.rowID, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
        let before = try await first.queries.getContextEntry(id: picked.selection.rowID)
        try await first.close()

        let store = try await Store(root)
        let model = QualityFixtureModel(response: .timed) {}
        let manager = AudioBackfillManager(transcriptionService: model, transcriptionQueries: store.queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root,
            windowedQualityReader: store.registeredQualityReader())
        _ = await manager.processRecentSpeechBatches()
        let stillWaiting = try await store.queries.getContextEntry(id: picked.selection.rowID)
        let earlyInputs = await model.inputs
        XCTAssertEqual(stillWaiting, before)
        XCTAssertTrue(earlyInputs.isEmpty)

        try await store.media.registerAuthoredBatch(picked.receipt)
        let second = await manager.processRecentSpeechBatches()
        let registeredInputs = await model.inputs
        XCTAssertEqual(second.processedCount, 1)
        XCTAssertEqual(registeredInputs.count, 1)
        let saved = try await store.queries.searchTranscriptions(query: "approved")
        XCTAssertEqual(saved.map(\.batchAudioPath), [picked.receipt.relativePath])
        try await store.close()
    }

    func testRecentRefreshMovesPastUnavailableRecordingsAndRetriesThemAfterRegistration() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let store = try await Store(root, origin: now.addingTimeInterval(-120))
        let oldest = try await store.rawRecording(start: 0, expectsManifest: true)
        let older = try await store.rawRecording(start: 160_000, expectsManifest: true)
        let previous = try await store.rawRecording(start: 320_000, expectsManifest: true)
        var waiting: [PersistedAudioBatchReceipt] = []
        for start in [480_000, 640_000, 800_000] as [Int64] {
            let picked = try await store.write(source: .microphone, startSample: start, expectsManifest: true)
            guard RegisteredAACPath.requiresManifest(picked.receipt.relativePath) else {
                try await store.close()
                throw XCTSkip("AAC encoding unavailable for registration test")
            }
            try await store.queries.updateBatchOutcome(id: picked.selection.rowID, text: "", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
            waiting.append(picked.receipt)
        }
        let model = QualityFixtureModel(response: .timed) {}
        let manager = store.manualReader(model)

        let initial = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(initial.attemptedCount, 3)
        XCTAssertEqual(initial.failedCount, 3)
        let initialInputs = await model.inputs
        XCTAssertTrue(initialInputs.isEmpty)

        let incoming = try await store.rawRecording(start: 960_000, expectsManifest: true)
        let next = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(next.attemptedCount, 3)
        XCTAssertEqual(next.processedCount, 3)
        XCTAssertEqual(next.failedCount, 0)
        let secondSearch = try await store.queries.searchTranscriptions(query: "approved")
        XCTAssertEqual(Set(secondSearch.compactMap(\.batchAudioPath)),
                       Set([incoming, previous, older].compactMap(\.audioPath)))
        let stillPending = try await store.queries.getContextEntry(id: oldest.id)
        XCTAssertEqual(stillPending, oldest)

        for receipt in waiting { try await store.media.registerAuthoredBatch(receipt) }
        let recovered = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(recovered.attemptedCount, 3)
        XCTAssertEqual(recovered.processedCount, 3)
        XCTAssertEqual(recovered.failedCount, 0)
        let finalSearch = try await store.queries.searchTranscriptions(query: "approved")
        XCTAssertEqual(Set(finalSearch.compactMap(\.batchAudioPath)),
                       Set(secondSearch.compactMap(\.batchAudioPath)).union(waiting.map(\.relativePath)))
        try await store.close()
    }

    func testRecentRefreshDoesNotSkipAnUntriedArrivalBetweenBlockedPages() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let store = try await Store(root, origin: now.addingTimeInterval(-180))
        for i in 0..<3 {
            _ = try await store.rawRecording(start: Int64(i) * 160_000, expectsManifest: true)
        }
        let manager = store.manualReader(QualityFixtureModel(response: .timed) {})
        var incoming: AudioTranscription?
        for group in [3, 7] {
            if group == 7 {
                incoming = try await store.rawRecording(start: 6 * 160_000, expectsManifest: true)
            }
            for i in group..<(group + 3) {
                let row = try await store.rawRecording(start: Int64(i) * 160_000,
                    register: false, expectsManifest: true)
                guard let path = row.audioPath, RegisteredAACPath.requiresManifest(path) else {
                    try await store.close()
                    throw XCTSkip("AAC encoding unavailable for registration test")
                }
            }
            let full = await manager.processRecentSpeechBatches(now: now)
            XCTAssertEqual(full.failedCount, 3)
        }
        let progress = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(progress.processedCount, 3)
        let saved = try await store.queries.searchTranscriptions(query: "approved")
        let path = try XCTUnwrap(incoming?.audioPath)
        XCTAssertTrue(saved.contains { $0.batchAudioPath == path })
        try await store.close()
    }

    func testRecentRefreshAdvancesPastBlockedPairWhileNewSpeechKeepsArriving() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let store = try await Store(root, origin: now.addingTimeInterval(-120))
        for index in 0..<4 {
            let row = try await store.rawRecording(start: Int64(index) * 160_000,
                register: index < 2, expectsManifest: true)
            guard let path = row.audioPath, RegisteredAACPath.requiresManifest(path) else {
                try await store.close()
                throw XCTSkip("AAC encoding unavailable for registration test")
            }
        }
        let manager = store.manualReader(QualityFixtureModel(response: .timed) {})
        _ = try await store.rawRecording(start: 640_000, expectsManifest: true)
        let first = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(first.processedCount, 1)
        XCTAssertEqual(first.failedCount, 2)
        _ = try await store.rawRecording(start: 800_000, expectsManifest: true)
        let next = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(next.processedCount, 3)
        XCTAssertEqual(next.failedCount, 0)
        try await store.close()
    }

    func testRecentRefreshPassesMixedAccessAndRecognitionFailures() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let store = try await Store(root, origin: now.addingTimeInterval(-120))
        for index in 0..<6 {
            let row = try await store.rawRecording(start: Int64(index) * 160_000,
                register: index < 4, expectsManifest: true)
            guard let path = row.audioPath, RegisteredAACPath.requiresManifest(path) else {
                try await store.close()
                throw XCTSkip("AAC encoding unavailable for registration test")
            }
        }
        let model = QualityFixtureModel(response: .failed) {}
        let manager = store.manualReader(model)
        let first = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(first.failedCount, 3)
        let count = await model.inputs.count
        XCTAssertGreaterThan(count, 0)
        let next = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(next.failedCount, 3)
        // One readable recording in the failed page, three in the next.
        let attempted = await model.inputs.count
        XCTAssertEqual(attempted, 4 * count)
        try await store.close()
    }

    func testRecentRefreshMovesThroughLongUnreadableRunAndWrapsOnlyOnce() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let store = try await Store(root, origin: now.addingTimeInterval(-360))
        let older = try await store.rawRecording(start: 0, expectsManifest: true)
        var blocked: [AudioTranscription] = []
        // A bounded FIFO of the last 24 failures loops back to the head at
        // this point. The next still-recent recording must remain reachable.
        for offset in 1...27 {
            let row = try await store.rawRecording(start: Int64(offset) * 160_000,
                register: false, expectsManifest: true)
            guard let path = row.audioPath, RegisteredAACPath.requiresManifest(path) else {
                try await store.close()
                throw XCTSkip("AAC encoding unavailable for registration test")
            }
            blocked.append(row)
        }
        let model = QualityFixtureModel(response: .timed) {}
        let manager = store.manualReader(model)

        for _ in 0..<9 {
            let full = await manager.processRecentSpeechBatches(now: now)
            XCTAssertEqual(full.attemptedCount, 3)
            XCTAssertEqual(full.failedCount, 3)
        }
        let progress = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(progress.attemptedCount, 3)
        XCTAssertEqual(progress.processedCount, 1)
        XCTAssertEqual(progress.failedCount, 2)
        let saved = try await store.queries.searchTranscriptions(query: "approved")
        XCTAssertEqual(saved.map(\.batchAudioPath), [older.audioPath])

        let blockedAgain = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(blockedAgain.attemptedCount, 3)
        XCTAssertEqual(blockedAgain.failedCount, 3)
        for row in blocked.dropLast() {
            try await store.queries.updateBatchOutcome(id: row.id, text: "A draft is already available",
                transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
        }
        let wrapped = await manager.processRecentSpeechBatches(now: now)
        XCTAssertEqual(wrapped.attemptedCount, 1)
        XCTAssertEqual(wrapped.failedCount, 1)
        let inputs = await model.inputs
        XCTAssertEqual(inputs.count, 1)
        try await store.close()
    }

    func testRawFirstPassReadsOnlyTheRegisteredAACAndKeepsFailedReadsPending() async throws {
        for route in Route.allCases {
            for change in [Change.none, .beforeRead, .duringInference, .atCommit, .blankAtCommit, .hold] {
                try await quality(route, change: change, raw: true)
            }
        }
    }

    func testNeitherQualityRoutePublishesAfterReplacementDeletionPrivacyOrStop() async throws {
        for route in Route.allCases {
            for change in [Change.duringInference, .atCommit, .blankAtCommit, .deletion, .hold, .stop] {
                try await quality(route, change: change)
            }
        }
    }

    func testRejectedCleanRawDraftSurvivesReviewerFailureAndLaterBecomesSearchableWithTiming() async throws {
        try await rejectedFirstPass(text: "We settled the monthly budget before lunch.", availability: .ready,
                                    expectedStatus: "needs_review")
    }

    func testSmallLossRejectionQueuesReviewWithNoRawRetryWhileTurboWarmsOrIsDisabled() async throws {
        try await verifySmallRejection(text: "The approved delivery.", reason: "loss")
    }

    func testSmallProtectedTermRejectionQueuesReviewWithNoRawRetryWhileTurboWarmsOrIsDisabled() async throws {
        try await verifySmallRejection(text: "The approved delivery for Monday.", reason: "protectedTerm")
    }

    func testDisabledReviewAndUncertainOrBlankRawOutputKeepOrdinaryRepair() async throws {
        try await rejectedFirstPass(text: "We settled the monthly budget before lunch.", availability: .unavailable,
                                    expectedStatus: "needs_repair")
        for text in ["Unclear", "", "[music]"] {
            try await rejectedFirstPass(text: text, availability: .ready, expectedStatus: "needs_repair")
            try await rejectedFirstPass(text: text, availability: .ready, expectedStatus: "needs_repair",
                                        architecture: .small)
        }
    }

    func testDirectReviewHandoffDoesNotCommitAfterVerifiedAudioChanges() async throws {
        try await rejectedFirstPass(text: "We settled the monthly budget before lunch.", availability: .ready,
                                    expectedStatus: "pending", replaceAtCommit: true)
        try await rejectedFirstPass(text: "The approved delivery for Monday.", availability: .warming,
                                    expectedStatus: "pending", architecture: .small, replaceAtCommit: true)
    }

    func testCompanionCanPlanRetainedLiveWordsAfterLossySmallWithoutStandaloneReview() async throws {
        try await verifyCompanionHandoff(replaceAtCommit: false)
    }

    func testCompanionCannotPlanPendingLiveWordsWhenSavedAudioChangesAtCommit() async throws {
        try await verifyCompanionHandoff(replaceAtCommit: true)
    }

    private func verifyCompanionHandoff(replaceAtCommit: Bool) async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        addTeardownBlock { try await store.close() }
        let activeEnrollment = try await store.markers.setCompanionEnrollment(enabled: true)
        let enrollment = try XCTUnwrap(activeEnrollment)

        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let speech = try AVAudioFile(forReading: package.appendingPathComponent("docs/fixtures/live-preview-onset/conversation.wav"),
                                     commonFormat: .pcmFormatInt16, interleaved: false)
        XCTAssertEqual(speech.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(speech.processingFormat.channelCount, 2)
        // The authored fixture's second microphone utterance occupies frames 57,694..<93,113.
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: speech.processingFormat, frameCapacity: 44_000))
        speech.framePosition = 52_000
        try speech.read(into: buffer)
        XCTAssertEqual(buffer.frameLength, 44_000)
        let microphone = try XCTUnwrap(buffer.int16ChannelData)[0]
        let pcm = Data(bytes: microphone, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
        let frameCount = Int64(buffer.frameLength)
        let draft = "purple banana, remember the courier."
        let lossy = "Remember the courier."
        let verdict = TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: draft, candidate: lossy,
                                                         confidence: nil, candidateIsClean: true)
        XCTAssertFalse(verdict.accept)
        XCTAssertTrue(verdict.diagnostic.contains("reason=loss "), verdict.diagnostic)
        let recording = try await store.write(source: .microphone, draft: draft,
            liveFragments: [(0..<frameCount, draft)], frameCount: frameCount, fixturePCM: pcm)
        let path = recording.receipt.relativePath
        XCTAssertTrue(path.hasSuffix(".m4a"))
        let bytes = try Data(contentsOf: recording.receipt.fileURL)
        let expectedPCM = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: frameCount)
        let savedManifest = try await store.markers.audioManifest(relativePath: path)
        let manifest = try XCTUnwrap(savedManifest)
        let enrolledCandidate = try await store.markers.companionBatchCandidate(manifestID: manifest.id)
        XCTAssertEqual(enrolledCandidate?.enrollmentID, enrollment.id)

        let initialRow = try await store.queries.getRetainedFirstPassEntry(id: recording.receipt.rawBatchID)
        let provisional = try XCTUnwrap(initialRow)
        XCTAssertEqual(provisional.transcriptStatus, "pending")
        XCTAssertEqual(provisional.text, draft)
        XCTAssertThrowsError(try CompanionTranscriptSnapshot.firstPassReferences(for: [provisional],
            nativeStoreID: store.storeID, source: .microphone))
        let initialCompanion = try await store.queries.getCompanionFirstPassEntries(batchAudioPath: path)
        let initialContext = try await store.queries.getContextBatchEntries(batchAudioPath: path)
        XCTAssertTrue(initialCompanion.isEmpty)
        XCTAssertTrue(initialContext.isEmpty)

        let didReplace = OSAllocatedUnfairLock(initialState: false)
        if replaceAtCommit {
            await store.queries.setPendingTransactionWillCommitForTesting {
                do {
                    try bytes.write(to: recording.receipt.fileURL, options: .atomic)
                    didReplace.withLock { $0 = true }
                }
                catch { XCTFail("The fixture audio replacement failed: \(error)") }
            }
        }
        let model = await runFirstPass(in: store, text: lossy, architecture: .small, availability: .unavailable)
        let inputs = await model.inputs
        XCTAssertEqual(inputs, [expectedPCM])
        XCTAssertEqual(try Data(contentsOf: recording.receipt.fileURL), bytes)
        let finalRow = try await store.queries.getRetainedFirstPassEntry(id: provisional.id)
        let finalContext = try await store.queries.getContextBatchEntries(batchAudioPath: path)
        let finalCompanion = try await store.queries.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertTrue(finalContext.isEmpty)
        if replaceAtCommit {
            XCTAssertTrue(didReplace.withLock { $0 })
            XCTAssertEqual(finalRow, provisional)
            XCTAssertTrue(finalCompanion.isEmpty)
            return
        }

        let retained = try XCTUnwrap(finalRow)
        XCTAssertEqual(retained.transcriptStatus, "needs_review")
        XCTAssertEqual(retained.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        XCTAssertEqual(retained.text, draft)
        XCTAssertEqual(retained.audioPath, path)
        XCTAssertNil(retained.batchAudioPath)
        XCTAssertEqual(retained.transcriptionPass, 1)
        XCTAssertEqual(finalCompanion, [retained])
        let verifiedBytes = try await store.media.verifiedBytes(for: manifest)
        XCTAssertEqual(verifiedBytes, bytes)
        let references = try CompanionTranscriptSnapshot.firstPassReferences(for: finalCompanion,
            nativeStoreID: store.storeID, source: manifest.source)
        XCTAssertEqual(references, [try CompanionTranscriptSnapshot.recordingReference(for: retained, nativeStoreID: store.storeID)])
        let plan = try CompanionBatchPlan(manifest: manifest, records: finalCompanion, nativeStoreID: store.storeID,
                                          enrollmentID: enrollment.id)
        XCTAssertEqual(plan.identity, manifest.sourceRanges.first?.source)
        let request = plan.request(window: plan.identity, byteCount: verifiedBytes.count)
        try request.validate()
        XCTAssertEqual(request.speaker?.firstPassReferences, references)
        XCTAssertEqual(request.speaker?.firstPassText, draft)
        XCTAssertEqual(request.speaker?.media.map(\.sha256), [manifest.sha256])

        try await store.queries.updateTranscriptionText(id: retained.id, text: "purple banana, remember the courier today.")
        let editedRow = try await store.queries.getRetainedFirstPassEntry(id: retained.id)
        let edited = try XCTUnwrap(editedRow)
        let reference = try XCTUnwrap(references.first)
        XCTAssertFalse(try CompanionTranscriptSnapshot.matchesRecording(reference, record: edited, nativeStoreID: store.storeID))
    }

    private func verifySmallRejection(text: String, reason: String) async throws {
        let verdict = TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: Self.deliveryDraft,
            candidate: text, confidence: nil, candidateIsClean: true)
        XCTAssertFalse(verdict.accept)
        XCTAssertTrue(verdict.diagnostic.contains("reason=\(reason) "), verdict.diagnostic)
        for availability in [StandaloneExcerptReviewAvailability.warming, .unavailable] {
            try await rejectedFirstPass(text: text, availability: availability, expectedStatus: "needs_review",
                                        architecture: .small)
        }
    }

    func testInteriorRepairRequiresThreeIndependentTimedReadingsOfTheSameCurrentFragment() async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        addTeardownBlock { try await store.close() }
        let original = "A late start. We all saw the candle by the window. Bring it home."
        let fragments: [(Range<Int64>, String)] = [
            (0..<12_800, "A late start."),
            (12_800..<57_600, "We all saw the candle by the window."),
            (57_600..<76_800, "Bring it home.")
        ]
        let item = try await store.write(source: .microphone, draft: original, liveFragments: fragments, frameCount: 80_000)
        let path = item.receipt.relativePath, id = item.receipt.rawBatchID
        let registered = try await store.markers.audioManifest(relativePath: path)
        let manifest = try XCTUnwrap(registered)
        let windows = try XCTUnwrap(store.queries.excerptWindows(rowID: id, manifest: manifest, saved: original))
        let privacy = NativeMutationFence()
        let media = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: manifest, privacyFence: privacy, isCurrent: { true })
        let gate = CompanionAdmissionGate()
        try gate.establishLocalReview(.standalone, reservation: gate.replace(allowed: false))
        let firstAuthority = try XCTUnwrap(gate.reviewAuthority).admission
        let start = item.receipt.startTimestamp
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let cache = ExcerptReadingAgreement(now: { clock.withLock { $0 } })
        func read(_ architecture: WhisperModelArchitecture, startDelta: Double = 0,
                  word: String = "castle", timed: Bool = true, confidence: Double = 0.98) -> DetailedTranscriptionResult {
            let full = "Earlier words changed. We all saw the \(word) by the window. Another ending."
            let positions = full.split(separator: " ").enumerated().map { offset, token in
                let a = Double(offset) * 0.3 + startDelta
                return TranscriptionWord(word: String(token), start: a, end: a + 0.26, confidence: confidence)
            }
            return .init(text: full, words: timed ? positions : [], language: "en", duration: 5,
                         whisperArchitecture: architecture)
        }
        func remember(_ result: DetailedTranscriptionResult, grant: NativeMutationFence? = nil) {
            cache.clear()
            cache.remember(media: media, start: start, saved: original, windows: windows, reading: result,
                           interiorReading: result, reviewAuthority: grant ?? firstAuthority)
        }
        func second(_ result: DetailedTranscriptionResult, grant: NativeMutationFence? = nil)
            -> ExcerptReadingAgreement.PartialTiming? {
            AudioTranscriptionQueries.$automaticReviewAdmission.withValue(grant ?? firstAuthority) {
                cache.spellingTiming(rowID: id, start: start, saved: original, manifest: manifest,
                    privacyFence: privacy, reading: result, windows: windows)
            }
        }
        func retain(_ receipt: ExcerptReadingAgreement.PartialTiming, grant: NativeMutationFence? = nil) {
            AudioTranscriptionQueries.$automaticReviewAdmission.withValue(grant ?? firstAuthority) {
                cache.didRetain(receipt)
            }
        }
        func final(_ result: DetailedTranscriptionResult, prompt: String = "Earlier notes",
                   grant: NativeMutationFence? = nil) -> String? {
            AudioTranscriptionQueries.$automaticReviewAdmission.withValue(grant ?? firstAuthority) {
                cache.spelling(rowID: id, start: start, saved: original, manifest: manifest,
                    privacyFence: privacy, reading: result, prompt: prompt, queries: store.queries)?.text
            }
        }
        let first = read(.small), quality = read(.largeV3Turbo)
        for invalid in [quality, read(.small, timed: false), read(.small, startDelta: 0.22),
                        read(.small, word: "candle"), read(.small, confidence: 0.4)] {
            remember(invalid)
            XCTAssertNil(second(quality))
        }
        remember(first)
        XCTAssertNil(second(first))
        XCTAssertNil(second(read(.largeV3Turbo, startDelta: 0.22)))
        let proof = try XCTUnwrap(second(quality))
        XCTAssertNil(final(quality))
        retain(proof, grant: NativeMutationFence())
        XCTAssertNil(final(quality))
        retain(proof)
        XCTAssertNil(final(first))
        XCTAssertNil(final(quality, prompt: "Castle"))
        XCTAssertNil(final(read(.largeV3Turbo, confidence: 0.4)))
        XCTAssertNil(final(read(.largeV3Turbo, startDelta: 0.22)))
        XCTAssertNil(final(read(.largeV3Turbo, word: "candle")))
        let expected = original.replacingOccurrences(of: "candle", with: "castle")
        XCTAssertEqual(final(read(.largeV3Turbo, startDelta: 0.025)), expected)
        // Whisper can emit a zero-width function word. Only the clean,
        // unprompted second reader can use the extra preceding anchor.
        func omitting(_ result: DetailedTranscriptionResult, _ offsets: [Int],
                      delayAfter: Double = 0, extraDifference: Bool = false) -> DetailedTranscriptionResult {
            let words = result.words.enumerated().compactMap { index, word -> TranscriptionWord? in
                guard !offsets.contains(index) else { return nil }
                let shift = index > 8 ? delayAfter : 0
                return TranscriptionWord(word: index == 3 && extraDifference ? "You" : word.word,
                    start: word.start + shift, end: word.end + shift, confidence: word.confidence)
            }
            return .init(text: result.text, words: words, language: result.language, duration: result.duration,
                         wordTimingCoverage: .partial, whisperArchitecture: result.whisperArchitecture)
        }
        let gap = omitting(quality, [8])
        remember(omitting(first, [8]))
        XCTAssertNil(second(quality))
        remember(first)
        XCTAssertNil(second(omitting(quality, [7])))
        XCTAssertNil(second(omitting(quality, [8, 11])))
        XCTAssertNil(second(omitting(quality, [8], delayAfter: 0.18)))
        XCTAssertNil(second(omitting(quality, [8], extraDifference: true)))
        XCTAssertNil(second(omitting(read(.largeV3Turbo, confidence: 0.53), [8])))
        retain(try XCTUnwrap(second(gap)))
        XCTAssertNil(final(gap))
        XCTAssertNil(final(quality, prompt: "castle"))
        XCTAssertEqual(final(quality), expected)
        clock.withLock { $0 = $0.advanced(by: .seconds(901)) }
        XCTAssertNil(final(quality))
        remember(first)
        retain(proof)
        XCTAssertNil(final(quality))
        retain(try XCTUnwrap(second(quality)))
        XCTAssertEqual(final(quality), expected)

        try gate.establishLocalReview(.recoveryOnly, reservation: gate.replace(allowed: true))
        let pairedAuthority = try XCTUnwrap(gate.reviewAuthority).admission
        try privacy.withAdmission {}
        XCTAssertTrue(media.isCurrent())
        XCTAssertNil(final(quality, grant: pairedAuthority))
        XCTAssertNil(final(quality))

        try gate.establishLocalReview(.standalone, reservation: gate.replace(allowed: false))
        let nextAuthority = try XCTUnwrap(gate.reviewAuthority).admission
        try privacy.withAdmission {}
        XCTAssertNil(final(quality, grant: nextAuthority))
        remember(first)
        XCTAssertNil(second(quality, grant: nextAuthority))
        XCTAssertNil(second(quality))
        remember(first, grant: nextAuthority)
        retain(try XCTUnwrap(second(quality, grant: nextAuthority)), grant: nextAuthority)
        XCTAssertEqual(final(quality, grant: nextAuthority), expected)
        privacy.invalidate()
        XCTAssertTrue(media.isCurrent())
        XCTAssertNil(final(quality, grant: nextAuthority))
        remember(first, grant: nextAuthority)
        XCTAssertNil(second(quality, grant: nextAuthority))
    }

    func testFirstPassTimingCannotTransferToAReplacementStandaloneGrant() async throws {
        for replacesGrant in [false, true] {
            let root = try temporaryRoot()
            addTeardownBlock { try FileManager.default.removeItem(at: root) }
            let store = try await Store(root)
            addTeardownBlock { try await store.close() }
            let draft = "A late start. We saw the candle by the window. Bring it home."
            let full = "Earlier words changed. We saw the castle by the window. Another ending."
            let receipt = try await store.write(source: .microphone, draft: draft, liveFragments: [
                (0..<12_800, "A late start."), (12_800..<57_600, "We saw the candle by the window."),
                (57_600..<76_800, "Bring it home.")
            ], frameCount: 80_000).receipt
            let gate = CompanionAdmissionGate()
            try gate.establishLocalReview(.standalone, reservation: gate.replace(allowed: false))
            let initial = try XCTUnwrap(gate.reviewAuthority).admission
            let privacy = AudioPrivacyOutput()
            let privacyFence = try privacy.permit()
            let ranges = full.split(separator: " ").indices.map { index in
                let start = Double(index) * 0.30
                return start..<(start + 0.26)
            }
            let model = QualityFixtureModel(text: full, response: .timed, architecture: .small, timing: ranges) {
                guard replacesGrant else { return }
                do {
                    try gate.establishLocalReview(.recoveryOnly, reservation: gate.replace(allowed: true))
                    try gate.establishLocalReview(.standalone, reservation: gate.replace(allowed: false))
                } catch {
                    XCTFail("The standalone grant could not be replaced during the first reading")
                }
            }
            let completed = expectation(description: "The original audio was read once")
            let manager = AudioProcessingManager(transcriptionService: model, transcriptionQueries: store.queries,
                audioWriter: AudioSegmentWriter(storageRoot: root), governor: LimitedQualityPermits(released: completed))
            await manager.setWindowedQualityReader(.init(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { batch in
                try await WindowedExcerptAudio.readRegistered(batch, storeID: store.storeID, queries: store.queries,
                    markers: store.markers, media: store.media)
            })
            await manager.setStandaloneExcerptReviewAccess { _ in
                guard let owner = gate.reviewAuthority, owner.route == .standalone else { return (.unavailable, nil) }
                return (.ready, owner.admission)
            }
            let input = AsyncStream<CapturedAudio>.makeStream()
            let worker = Task { await manager.startProcessing(audioStream: input.stream) }
            await fulfillment(of: [completed], timeout: 5)
            input.continuation.finish()
            await worker.value
            let calls = await model.inputs
            XCTAssertEqual(calls.count, 1)
            let retained = try await store.queries.getContextEntry(id: receipt.rawBatchID)
            XCTAssertEqual(retained?.text, draft)
            XCTAssertEqual(retained?.transcriptStatus, "needs_review")
            let registered = try await store.markers.audioManifest(relativePath: receipt.relativePath)
            let manifest = try XCTUnwrap(registered)
            let windows = try XCTUnwrap(store.queries.excerptWindows(rowID: receipt.rawBatchID, manifest: manifest, saved: draft))
            let current = try XCTUnwrap(gate.reviewAuthority).admission
            XCTAssertEqual(initial === current, !replacesGrant)
            XCTAssertTrue(try privacy.permit() === privacyFence)
            let words = zip(full.split(separator: " "), ranges).map { token, range in
                TranscriptionWord(word: String(token), start: range.lowerBound, end: range.upperBound, confidence: 0.98)
            }
            let quality = DetailedTranscriptionResult(text: full, words: words, language: "en", duration: 5,
                                                      whisperArchitecture: .largeV3Turbo)
            // Review reopens the persisted row. Its start is in whole
            // milliseconds, while the capture receipt can be submillisecond.
            let savedStart = try XCTUnwrap(retained).startTime
            XCTAssertEqual(savedStart.timeIntervalSince(receipt.startTimestamp), 0, accuracy: 0.001)
            let timing = AudioTranscriptionQueries.$automaticReviewAdmission.withValue(current) {
                privacy.readingAgreement.spellingTiming(rowID: receipt.rawBatchID, start: savedStart,
                    saved: draft, manifest: manifest, privacyFence: privacyFence, reading: quality, windows: windows)
            }
            XCTAssertEqual(timing != nil, !replacesGrant)
        }
    }

    func testAgreementRequiresTheSameDraftAudioAndPrivacyAndExpiresEvenAfterSleep() {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let cache = ExcerptReadingAgreement(now: { clock.withLock { $0 } })
        let permit = NativeMutationFence()
        let saved = "The worker packed the green blankets carefully"
        let full = "The worker packed the green jackets carefully"
        let manifest = AudioMediaManifest(nativeStoreID: UUID(), relativePath: "audio/batch.m4a",
            sha256: String(repeating: "0", count: 64), frameCount: 32_000, sourceRanges: [])
        let start = Date(timeIntervalSince1970: 100)
        let current = OSAllocatedUnfairLock(initialState: true)
        func remember(_ id: Int64, waiting: Bool = false, audio: AudioMediaManifest? = nil) {
            let media = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: audio ?? manifest, privacyFence: permit,
                isCurrent: { current.withLock { $0 } })
            cache.remember(media: media, start: start, saved: saved,
                windows: Array(repeating: Int64(0)..<32_000, count: 7),
                reading: .init(text: full, words: [], language: "en", whisperArchitecture: .small), waiting: waiting)
        }
        func matches(_ id: Int64 = 1, old: String? = nil, words: String? = nil, audio: AudioMediaManifest? = nil,
                     at: Date? = nil, privacy: NativeMutationFence? = nil) -> Bool {
            let timed = (words ?? full).split(separator: " ").enumerated().map { index, word in
                TranscriptionWord(word: String(word), start: Double(index) / 5, end: Double(index) / 5 + 0.1)
            }
            let windows = Array(repeating: Int64(0)..<32_000, count: 7)
            return cache.confirmation(rowID: id, start: at ?? start, saved: old ?? saved, manifest: audio ?? manifest,
                privacyFence: privacy ?? permit, reading: .init(text: words ?? full, words: timed, language: "en",
                    whisperArchitecture: .largeV3Turbo), windows: windows.map(Optional.some),
                currentWindows: { windows }) != nil
        }
        XCTAssertFalse(matches())
        func pending(text: String? = nil, windowEnd: Int64 = 32_000,
                     fence: NativeMutationFence? = nil) -> UUID? {
            let media = UntranscribedBatch.VerifiedMedia(rowID: 1, manifest: manifest, privacyFence: fence ?? permit,
                isCurrent: { current.withLock { $0 } })
            return cache.waitingID(media: media, start: start, saved: text ?? saved,
                                   windows: Array(repeating: 0..<windowEnd, count: 7))
        }
        remember(1, waiting: true)
        guard let stale = pending() else { return XCTFail("Missing deferred turn") }
        XCTAssertFalse(matches())
        XCTAssertNil(pending(text: saved + " "))
        XCTAssertNil(pending(windowEnd: 31_999))
        XCTAssertNil(pending(fence: NativeMutationFence()))
        current.withLock { $0 = false }
        XCTAssertNil(pending())
        current.withLock { $0 = true }
        remember(1, waiting: true)
        cache.activate(rowID: 1, waitingID: stale)
        XCTAssertFalse(matches())
        guard let latest = pending() else { return XCTFail("Replacement should still be waiting") }
        clock.withLock { $0 = $0.advanced(by: .seconds(899)) }
        cache.activate(rowID: 1, waitingID: latest)
        XCTAssertNil(pending())
        XCTAssertTrue(matches())
        clock.withLock { $0 = $0.advanced(by: .seconds(1)) }
        XCTAssertFalse(matches())
        remember(1, waiting: true)
        clock.withLock { $0 = $0.advanced(by: .seconds(900)) }
        XCTAssertNil(pending())
        remember(1)
        XCTAssertTrue(matches())
        XCTAssertFalse(matches(2))
        XCTAssertFalse(matches(old: saved + " now"))
        XCTAssertFalse(matches(words: full.uppercased()))
        XCTAssertFalse(matches(words: full + "?"))
        XCTAssertTrue(matches(words: "The worker packed the green Jackets, carefully."))
        XCTAssertFalse(matches(words: "The worker packed the green JACkets carefully"))
        XCTAssertFalse(matches(words: "The worker packed the green jackets carefully now"))
        XCTAssertFalse(matches(words: "The worker packed the green jackets carefully 37"))
        XCTAssertFalse(matches(privacy: NativeMutationFence()))
        XCTAssertFalse(matches(at: start.addingTimeInterval(0.001)))
        XCTAssertFalse(matches(audio: AudioMediaManifest(nativeStoreID: manifest.nativeStoreID, source: .system,
            relativePath: manifest.relativePath, sha256: manifest.sha256, frameCount: 32_000, sourceRanges: [])))
        current.withLock { $0 = false }
        XCTAssertFalse(matches())
        current.withLock { $0 = true }
        clock.withLock { $0 = $0.advanced(by: .seconds(899)) }
        XCTAssertTrue(matches())
        let systemAudio = AudioMediaManifest(nativeStoreID: manifest.nativeStoreID, source: .system,
            relativePath: "audio/system.m4a", sha256: manifest.sha256, frameCount: 32_000, sourceRanges: [])
        for id in 201...328 { remember(Int64(id), audio: systemAudio) }
        let legacyAudio = AudioMediaManifest(nativeStoreID: manifest.nativeStoreID, source: .zoom,
            relativePath: "audio/legacy.m4a", sha256: manifest.sha256, frameCount: 32_000, sourceRanges: [])
        remember(400, audio: legacyAudio)
        XCTAssertFalse(matches(400, audio: legacyAudio))
        XCTAssertTrue(matches())
        XCTAssertTrue(matches(328, audio: systemAudio))
        for id in 2...129 { remember(Int64(id)) }
        XCTAssertFalse(matches())
        XCTAssertTrue(matches(129))
        XCTAssertTrue(matches(328, audio: systemAudio))
        remember(129, audio: systemAudio)
        XCTAssertFalse(matches(129))
        XCTAssertTrue(matches(129, audio: systemAudio))
        clock.withLock { $0 = $0.advanced(by: .seconds(900)) }
        XCTAssertFalse(matches(129, audio: systemAudio))
        remember(1)
        XCTAssertTrue(matches())
        permit.invalidate()
        XCTAssertFalse(matches())
    }

    private enum AgreementScenario: CaseIterable, Sendable {
        case agree, differentWords, sameModel, changedPrivacy, revokeDuringRead, anotherUtterance, missingRanges
        case continuation, continuationWrongWindow, differentContinuation, prefixAndContinuation
        case reviewerBecomesReady, reviewerBecomesReadyAfterPrivacyChange, readyReviewerHasNoTiming
        case reviewerStillWarming, reviewWasDisabled, reviewWasDisabledWhileWaiting, reviewerStartsOnThisRow
        case evidenceLostAtCommit, protectedCorrectionLosesAgreementAtCommit, ordinaryCorrectionLosesAgreementAtCommit

        var clearsAgreementOnPassTwoInsert: Bool {
            self == .protectedCorrectionLosesAgreementAtCommit || self == .ordinaryCorrectionLosesAgreementAtCommit
        }
    }

    func testTwoFullReadingsCanCorroborateOneCorrectionOnlyForTheSameLiveAuthority() async throws {
        try await verifyTwoFullReadings(AgreementScenario.allCases.filter { !$0.clearsAgreementOnPassTwoInsert })
    }

    func testAutomaticPassTwoRequiresAgreementAtCommitOnlyForProtectedCorrection() async throws {
        try await verifyTwoFullReadings([.protectedCorrectionLosesAgreementAtCommit, .ordinaryCorrectionLosesAgreementAtCommit])
    }

    private func verifyTwoFullReadings(_ scenarios: [AgreementScenario]) async throws {
        for scenario in scenarios {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try await Store(root)
            let extends = [AgreementScenario.continuation, .continuationWrongWindow, .differentContinuation,
                           .prefixAndContinuation].contains(scenario)
            let prefix = scenario == .prefixAndContinuation
            let opening = prefix ? "the painter carried" : "The painter carried"
            let ordinary = scenario == .ordinaryCorrectionLosesAgreementAtCommit
            let saved = ordinary ? "\(opening) extra suplys safely towards camp" : "\(opening) suplys towards camp"
            let corrected = ordinary ? "\(opening) extra supplies safely towards camp" : "\(opening) supplies towards camp"
            let full = (prefix ? "Quietly " : "") + corrected + (extends ? " singing softly" : "")
            let fragments: [(samples: Range<Int64>, text: String)]
            let timing: [Range<Double>]?
            if extends {
                let shift: Int64 = prefix ? 3_200 : 0
                fragments = [
                    (shift..<(9_600 + shift), opening),
                    ((9_600 + shift)..<(12_800 + shift), "suplys"),
                    ((12_800 + shift)..<(19_200 + shift), "towards camp")
                ]
                // Move only the proposed correction into the next window. The
                // remaining saved words still fit their original individual windows.
                let correction = scenario == .continuationWrongWindow ? 0.81..<0.90 : 0.61..<0.78
                let wordTimes = [0.02..<0.17, 0.22..<0.37, 0.42..<0.57, correction,
                                 0.92..<1.04, 1.06..<1.18, 1.24..<1.39, 1.42..<1.57]
                let offset = Double(shift) / 16_000
                timing = (prefix ? [0.02..<0.17] : []) + wordTimes.map {
                    ($0.lowerBound + offset)..<($0.upperBound + offset)
                }
            } else {
                // The fourth word occurs at 0.60–0.78 s. The other utterance's
                // second fragment starts after 1.3 s in the same AAC.
                fragments = [(0..<9_600, opening),
                             ((scenario == .anotherUtterance ? 21_000 : 9_600)..<32_000,
                              ordinary ? "extra suplys safely towards camp" : "suplys towards camp")]
                timing = nil
            }
            let item = try await store.write(source: .microphone, frequency: 440, draft: saved,
                liveFragments: scenario == .missingRanges ? [] : fragments)
            let path = item.receipt.relativePath
            let registered = try await store.markers.audioManifest(relativePath: path)
            let manifest = try XCTUnwrap(registered)
            if extends {
                let expectedWindows = fragments.flatMap { fragment in
                    Array(repeating: fragment.samples, count: fragment.text.split(separator: " ").count)
                }
                XCTAssertEqual(store.queries.excerptWindows(rowID: item.selection.rowID, manifest: manifest, saved: saved),
                               expectedWindows, "\(scenario)")
            }
            let privacy = AudioPrivacyOutput()
            let original = try Data(contentsOf: item.receipt.fileURL)
            let expectedPCM = try ExactAudioDecoder.decode(aac: original, expectedFrames: item.receipt.frameCount)
            let first = QualityFixtureModel(text: scenario == .differentWords ? "The painter carried canvases towards camp" : full,
                                            architecture: .small) {}
            let qualityReader = WindowedExcerptQualityReader(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { batch in
                try await WindowedExcerptAudio.readQuality(batch, storeID: store.storeID, queries: store.queries,
                                                           markers: store.markers, media: store.media)
            }
            func runFirstPass(_ availability: StandaloneExcerptReviewAvailability) async {
                let complete = expectation(description: "Automatic turn released, reviewer: \(availability)")
                let manager = AudioProcessingManager(transcriptionService: first, transcriptionQueries: store.queries,
                    audioWriter: AudioSegmentWriter(storageRoot: root), governor: LimitedQualityPermits(released: complete))
                await manager.setWindowedQualityReader(qualityReader)
                await manager.setStandaloneExcerptReviewAvailability { _ in availability }
                let input = AsyncStream<CapturedAudio>.makeStream()
                let worker = Task { await manager.startProcessing(audioStream: input.stream) }
                await fulfillment(of: [complete], timeout: 5)
                input.continuation.finish()
                await worker.value
            }
            let mustRepeat = [AgreementScenario.reviewerBecomesReadyAfterPrivacyChange, .reviewerStillWarming,
                              .reviewWasDisabled, .reviewWasDisabledWhileWaiting, .evidenceLostAtCommit].contains(scenario)
            if [AgreementScenario.reviewerBecomesReady, .reviewerBecomesReadyAfterPrivacyChange,
                .readyReviewerHasNoTiming, .reviewerStillWarming, .reviewWasDisabled,
                .reviewWasDisabledWhileWaiting, .reviewerStartsOnThisRow, .evidenceLostAtCommit].contains(scenario) {
                await runFirstPass(scenario == .reviewWasDisabled ? .unavailable : .warming)
                let cold = try await store.queries.getContextEntry(id: item.selection.rowID)
                XCTAssertEqual(cold?.text, saved, "\(scenario)")
                XCTAssertEqual(cold?.transcriptStatus, "needs_repair", "\(scenario)")
                XCTAssertEqual(cold?.qualityFlags, AudioPreparationMetadata.windowedExcerpt, "\(scenario)")
                let coldCalls = await first.inputs
                XCTAssertEqual(coldCalls, [expectedPCM], "\(scenario)")
                let liveReader = LiveAudioContextReader(database: store.database)
                let scope = AudioTranscriptionQueries.AutomaticRefinementScope.newestSince(
                    item.receipt.startTimestamp.addingTimeInterval(-1))
                let coldSelection = try await liveReader.selectAutomaticRefinement(inputPass: 1, scope: scope,
                    cursor: nil, excluding: [], requireNearbyContext: false)
                await liveReader.close()
                switch coldSelection {
                case .exhausted: break
                case .candidate, .scanIncomplete: XCTFail("Cold refusal admitted independent review: \(scenario)")
                }
                if scenario == .reviewerBecomesReadyAfterPrivacyChange {
                    privacy.block()
                    privacy.allowCheckedReads()
                }
                if scenario == .evidenceLostAtCommit {
                    // Lose only the in-memory comparison while waiting for
                    // the SQLite writer. The audio and normal grant stay valid.
                    await store.queries.setPendingTransactionWillCommitForTesting {
                        privacy.readingAgreement.clear()
                    }
                }
                if mustRepeat {
                    // A disallowed or cold handoff cannot corroborate Turbo
                    // when the normal repair has since provided different words.
                    await first.setText("The painter carried canvases towards camp")
                }
            }
            switch scenario {
            case .reviewerStillWarming, .reviewerStartsOnThisRow: await runFirstPass(.warming)
            case .reviewWasDisabledWhileWaiting: await runFirstPass(.unavailable)
            default: await runFirstPass(.ready)
            }
            let before = try await store.queries.getContextEntry(id: item.selection.rowID)
            XCTAssertEqual(before?.text, saved)
            XCTAssertEqual(before?.transcriptStatus, "needs_review")
            let preview = try XCTUnwrap(before.flatMap(WindowedExcerptAudioSelection.init))
            let previewBytes = try await store.read(preview)
            XCTAssertEqual(previewBytes, original, "\(scenario)")
            if scenario == .changedPrivacy {
                privacy.block()
                privacy.allowCheckedReads()
            }
            let reader = AudioRefinementMediaReader(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { path, source in
                guard let manifest = try await store.markers.audioManifest(relativePath: path),
                      manifest.source == source else { throw MarkerAudioMediaError.invalidMedia }
                return (manifest, try await store.media.verifiedBytes(for: manifest))
            }
            let secondText = scenario == .differentContinuation ? "\(opening) supplies towards camp singing loudly" : full
            let second = QualityFixtureModel(text: secondText,
                                             response: scenario == .readyReviewerHasNoTiming ? .untimed : .timed,
                                             architecture: scenario == .sameModel ? .small : .largeV3Turbo,
                                             timing: timing) {
                if scenario == .revokeDuringRead {
                    privacy.block()
                    privacy.allowCheckedReads()
                }
            }
            let reviewer = AudioRefinementManager(transcriptionService: second, transcriptionQueries: store.queries,
                audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root, mediaReader: reader)
            let probe = AgreementCommitProbe(privacy.readingAgreement)
            if scenario.clearsAgreementOnPassTwoInsert {
                let connection = await store.database.getConnection()
                try probe.install(on: XCTUnwrap(connection))
            }
            let stats = await reviewer.processAllPendingRefinements(maxBatches: 1,
                recentSince: item.receipt.startTimestamp.addingTimeInterval(-1))
            if scenario.clearsAgreementOnPassTwoInsert {
                XCTAssertTrue(probe.didRevoke.withLock { $0 }, "\(scenario)")
            }
            let agreed = [AgreementScenario.agree, .continuation, .prefixAndContinuation, .reviewerBecomesReady,
                          .reviewerStartsOnThisRow, .ordinaryCorrectionLosesAgreementAtCommit].contains(scenario)
            XCTAssertEqual(stats.refinedCount, agreed ? 1 : 0, "\(scenario)")
            if scenario == .protectedCorrectionLosesAgreementAtCommit {
                XCTAssertEqual(stats.deferredCount, 1)
                XCTAssertEqual(stats.failedCount, 0)
                XCTAssertEqual(stats.keptCount, 0)
                let after = try await store.queries.getContextEntry(id: item.selection.rowID)
                XCTAssertEqual(after?.transcriptStatus, before?.transcriptStatus)
                XCTAssertEqual(after?.qualityFlags, before?.qualityFlags)
                let oldWords = try await store.queries.searchTranscriptions(query: "suplys")
                let newWords = try await store.queries.searchTranscriptions(query: "supplies")
                XCTAssertEqual(oldWords.map(\.id), [item.selection.rowID])
                XCTAssertTrue(newWords.isEmpty)
            }
            let hits = try await store.queries.searchTranscriptions(query: "painter")
            XCTAssertEqual(hits.map(\.text), [agreed ? full : saved], "\(scenario)")
            XCTAssertEqual(hits.map(\.audioPath), [item.receipt.relativePath])
            XCTAssertEqual(hits.map(\.transcriptionPass), [agreed ? 2 : 1], "\(scenario)")
            if extends {
                let corrected = try await store.queries.searchTranscriptions(query: "supplies")
                let continuation = try await store.queries.searchTranscriptions(query: "softly")
                let otherEnding = try await store.queries.searchTranscriptions(query: "loudly")
                XCTAssertEqual(corrected, agreed ? hits : [], "\(scenario)")
                XCTAssertEqual(continuation, agreed ? hits : [], "\(scenario)")
                XCTAssertTrue(otherEnding.isEmpty, "\(scenario)")
                if agreed {
                    let accepted = try XCTUnwrap(hits.first)
                    let anchor = try XCTUnwrap(store.lineage.anchors(for: hits, storeID: store.storeID)[accepted.id])
                    let samples: Range<Int64> = 320..<(prefix ? 28_320 : 25_120)
                    XCTAssertEqual(anchor.samples, samples)
                    XCTAssertEqual(anchor.recognisedRanges, [samples])
                    // SQLite stores civil times in integer milliseconds. The
                    // second reading starts from the committed first row.
                    let origin = try XCTUnwrap(before).startTime
                    func storedTime(_ offset: Double) -> Date {
                        Schema.timestampToDate(Schema.dateToTimestamp(origin.addingTimeInterval(offset)))
                    }
                    XCTAssertEqual(accepted.startTime, storedTime(0.02))
                    XCTAssertEqual(accepted.endTime, storedTime(prefix ? 1.77 : 1.57))
                    let positions = try XCTUnwrap(store.lineage.readingWindows(
                        ids: [accepted.id], pass: 2, manifest: manifest, saved: full))
                    let expected = try XCTUnwrap(timing).map { interval -> Range<Int64>? in
                        Int64(floor(interval.lowerBound * 16_000))..<Int64(ceil(interval.upperBound * 16_000))
                    }
                    XCTAssertEqual(positions, expected)
                }
            }
            if scenario == .revokeDuringRead {
                let after = try await store.queries.getContextEntry(id: item.selection.rowID)
                XCTAssertEqual(after?.qualityFlags, before?.qualityFlags)
                XCTAssertEqual(after?.transcriptStatus, before?.transcriptStatus)
            }
            let a = await first.inputs
            let b = await second.inputs
            let ordinaryRepair = mustRepeat || scenario == .reviewerStartsOnThisRow
            XCTAssertEqual(a, ordinaryRepair ? [expectedPCM, expectedPCM] : [expectedPCM], "\(scenario)")
            XCTAssertEqual(b, [expectedPCM], "\(scenario)")
            let playback = try await store.media.verifiedBytes(for: manifest)
            XCTAssertEqual(playback, original, "\(scenario)")
            XCTAssertEqual(try Data(contentsOf: item.receipt.fileURL), original)
            try await store.close()
        }
    }

    func testAutomaticQualitySubstitutionRequiresTheCorrectLiveExcerptWindow() async throws {
        for evidence in [ExcerptEvidence.aligned, .disjoint] {
            try await reviewExcerpt(evidence: evidence, contextual: false)
        }
    }

    func testAutomaticContextSubstitutionAfterQualityDisagreementRequiresTheCorrectLiveExcerptWindow() async throws {
        for evidence in [ExcerptEvidence.aligned, .disjoint] {
            try await reviewExcerpt(evidence: evidence, contextual: true)
        }
    }

    private struct CheckedContextFixture {
        let store: Store
        let liveReader: LiveAudioContextReader
        let writer: AudioSegmentWriter
        let privacy: AudioPrivacyOutput
        let mediaReader: AudioRefinementMediaReader
        let target: PersistedAudioBatchReceipt
        let opening: PersistedAudioBatchReceipt
        let verifiedWords: String
        let targetTiming: [Range<Double>]

        var since: Date { target.startTimestamp.addingTimeInterval(-1) }

        func review(using model: QualityFixtureModel, includeOpening: Bool = false) async
            -> AudioContextualRefinementManager.RefinementResult {
            let context = AudioContextualRefinementManager(transcriptionService: model,
                transcriptionQueries: store.queries, audioWriter: writer, storageRoot: store.root, mediaReader: mediaReader,
                automaticReader: { [liveReader] in liveReader }, power: { (true, false) })
            return await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                let cutoff = includeOpening ? opening.startTimestamp.addingTimeInterval(-1) : since
                return await context.processAllPendingRefinements(maxBatches: 1, recentSince: cutoff)
            }
        }
    }

    private enum CaptureTransition { case sameGrant, newLane, newFeature }

    private func makeCheckedContextFixture(transition: CaptureTransition = .sameGrant,
                                           followingStart: Int64? = nil,
                                           openingTail: String? = nil,
                                           reciprocal: Bool = false, repeatedHint: Bool = false) async throws -> CheckedContextFixture {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root, origin: Date().addingTimeInterval(-30))
        addTeardownBlock { try await store.close() }
        let liveReader = LiveAudioContextReader(database: store.database, conversationLineage: store.lineage)
        addTeardownBlock { await liveReader.close() }
        let writer = AudioSegmentWriter(storageRoot: root)
        let privacy = AudioPrivacyOutput()
        let mediaReader = AudioRefinementMediaReader(privacyPermit: { try privacy.permit() }) { path, source in
            guard let manifest = try await store.markers.audioManifest(relativePath: path),
                  manifest.source == source else { throw MarkerAudioMediaError.invalidMedia }
            return (manifest, try await store.media.verifiedBytes(for: manifest))
        }

        let preview = WindowedRecordingExcerpts(storeID: store.storeID)
        let lane = NativeMutationFence()
        func reviewDraft(_ fragments: [(samples: Range<Int64>, text: String)],
                         startSample: Int64, frameCount: Int64,
                         reading: String, timing: [Range<Double>]) async throws -> PersistedAudioBatchReceipt {
            let saved = fragments.map(\.text).joined(separator: " ")
            let item = try await store.write(source: .microphone, frequency: 440, draft: saved,
                liveFragments: fragments, frameCount: frameCount, startSample: startSample,
                preview: preview, lane: startSample > 0 && transition == .newLane ? NativeMutationFence() : lane)
            let audio = item.receipt
            try await store.queries.updateBatchOutcome(id: audio.rawBatchID, text: saved, transcriptStatus: "needs_review",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
            let unplaced = startSample == 0 ? openingTail : nil
            let model = QualityFixtureModel(text: unplaced.map { saved + " " + $0 } ?? reading,
                response: unplaced == nil ? .timed : .untimed, architecture: .largeV3Turbo, timing: timing) {}
            let quality = AudioRefinementManager(transcriptionService: model, transcriptionQueries: store.queries,
                audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: { liveReader })
            let stats = await quality.processAllPendingRefinements(maxBatches: 1,
                recentSince: audio.startTimestamp.addingTimeInterval(-1))
            XCTAssertEqual(stats.attemptedCount, 1)
            XCTAssertEqual(stats.keptCount, 1)
            XCTAssertEqual(stats.refinedCount, 0)
            XCTAssertEqual(stats.failedCount, 0)
            let expectedPCM = try ExactAudioDecoder.decode(aac: Data(contentsOf: audio.fileURL),
                expectedFrames: audio.frameCount)
            let inputs = await model.inputs
            XCTAssertEqual(inputs, [expectedPCM])
            let retained = try await store.queries.getContextEntry(id: audio.rawBatchID)
            XCTAssertEqual(retained?.text, saved)
            XCTAssertEqual(retained?.transcriptStatus, "needs_review")
            XCTAssertEqual(retained?.transcriptionPass, 1)
            XCTAssertTrue(retained?.qualityFlags?.contains(AudioPreparationMetadata.contextRequested) == true)
            return audio
        }

        func wordTimes(start: Double) -> [Range<Double>] {
            (0..<6).map { index in
                let onset = start + Double(index) * 0.2
                return onset..<(onset + 0.15)
            }
        }

        let verifiedWords = "bright silver branches followed careful footsteps"
        let overlapWords = "quiet hikers passed beside tall lanterns"
        let targetTiming = wordTimes(start: 0.55) + wordTimes(start: 2.1)
            + (repeatedHint ? wordTimes(start: 4.1) : [])
        let firstReading = followingStart == nil || reciprocal ? verifiedWords : "fresh green willows sheltered sleeping fawns"
        let repeated = repeatedHint ? verifiedWords + " " : ""
        let laterReading = followingStart == nil ? "\(overlapWords) small boats drifted through steady fog"
            : "tired workers stood around sheltered gardens " + repeated + "red sails crossed cloudy harbour water"
        let earlier = try await reviewDraft([
            (16_000..<48_000, verifiedWords),
            (64_000..<96_000, "brown sparrows carried seeds across fields"),
            (168_000..<190_000, overlapWords)
        ], startSample: 0, frameCount: 192_000,
            reading: "\(firstReading) yellow ducklings gathered stones near water \(overlapWords)",
            timing: wordTimes(start: 1.1) + wordTimes(start: 4.1) + wordTimes(start: 10.55))
        preview.discardWindows(source: .microphone)
        if transition == .newFeature {
            preview.setEnabled(false)
            preview.setEnabled(true)
        }
        var continuation: [(samples: Range<Int64>, text: String)] = [(8_000..<(followingStart ?? 32_000), overlapWords)]
        if repeatedHint { continuation.append((32_000..<64_000, verifiedWords)) }
        let lastStart: Int64 = repeatedHint ? 64_000 : (followingStart ?? 32_000)
        continuation.append((lastStart..<(lastStart + 32_000), "red sails crossed cloudy harbour water"))
        let target = try await reviewDraft(continuation, startSample: 160_000, frameCount: lastStart + 32_000,
            reading: laterReading,
            timing: targetTiming)
        XCTAssertGreaterThan(earlier.endTimestamp, target.startTimestamp)
        return .init(store: store, liveReader: liveReader, writer: writer, privacy: privacy, mediaReader: mediaReader,
                     target: target, opening: earlier, verifiedWords: verifiedWords, targetTiming: targetTiming)
    }

    func testFirstRecordingGetsOnlyTheVerifiedWordsAfterItsLastSample() async throws {
        let fixture = try await makeCheckedContextFixture(followingStart: 32_000)
        let opening = fixture.opening
        let reader = fixture.liveReader
        let selected = try await reader.selectAutomaticRefinement(inputPass: 2,
            scope: .newestSince(opening.startTimestamp.addingTimeInterval(-1)),
            cursor: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let candidate) = selected else {
            return XCTFail("The opening never reached the third pass")
        }
        XCTAssertEqual(candidate.path, opening.relativePath)
        let loaded = try await reader.automaticRecordingForRefinement(batchAudioPath: opening.relativePath, inputPass: 1)
        let record = try XCTUnwrap(loaded)
        let snapshot = try await reader.automaticRefinementContext(forBatchPath: opening.relativePath, recording: record)
        let proof = try XCTUnwrap(snapshot)
        XCTAssertEqual(proof.text, "red sails crossed cloudy harbour water")
        XCTAssertTrue(proof.admitsMedia())
        fixture.privacy.block()
        XCTAssertFalse(proof.admitsMedia())
    }

    func testFollowingContextCanOnlyPlaceTheOpeningRecordingsOwnUnpromptedWords() async throws {
        enum Scenario { case recovered, changedTail, revoked }
        for scenario in [Scenario.recovered, .changedTail, .revoked] {
            let fixture = try await makeCheckedContextFixture(followingStart: 32_000, openingTail: "near shore")
            let earlier = fixture.opening, later = fixture.target
            let before = try await fixture.store.queries.getContextEntry(id: earlier.rawBatchID)
            let original = try XCTUnwrap(before)
            let otherBefore = try await fixture.store.queries.getContextEntry(id: later.rawBatchID)
            let originalFile = try Data(contentsOf: earlier.fileURL)
            let expectedPCM = try ExactAudioDecoder.decode(aac: originalFile, expectedFrames: earlier.frameCount)
            let path = earlier.relativePath
            let selected = try await fixture.liveReader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
            let recording = try XCTUnwrap(selected)
            let issued = try await fixture.liveReader.automaticRefinementContext(forBatchPath: path, recording: recording)
            let proof = try XCTUnwrap(issued)
            XCTAssertTrue(proof.usesFollowingWords)
            XCTAssertEqual(proof.text, "red sails crossed cloudy harbour water")
            XCTAssertTrue(proof.supportsWording(original.text + " near shore"))
            XCTAssertFalse(proof.supportsWording(original.text + " near fields"))
            let text = original.text + (scenario == .changedTail ? " near trees" : " near shore")
            var timing: [Range<Double>] = []
            for offset in [1.1, 4.1, 10.55] {
                for i in 0..<6 {
                    let start = offset + 0.20 * Double(i)
                    timing.append(start..<(start + 0.15))
                }
            }
            timing += [11.72..<11.80, 11.82..<11.94]
            let privacy = fixture.privacy
            let model = QualityFixtureModel(text: text, response: .timed, architecture: .largeV3Turbo, timing: timing,
                expectedPrompt: proof.text) {
                if scenario == .revoked { privacy.block() }
            }
            let stats = await fixture.review(using: model, includeOpening: true)
            let inputs = await model.inputs
            XCTAssertEqual(inputs, [expectedPCM], "Only the opening file can reach the decoder")
            XCTAssertEqual(stats.attemptedCount, 1)
            XCTAssertEqual(stats.refinedCount, scenario == .recovered ? 1 : 0, "\(scenario)")
            XCTAssertEqual(stats.keptCount, scenario == .changedTail ? 1 : 0, "\(scenario)")
            XCTAssertEqual(try Data(contentsOf: earlier.fileURL), originalFile)
            let otherAfter = try await fixture.store.queries.getContextEntry(id: later.rawBatchID)
            XCTAssertEqual(otherAfter, otherBefore)
            let rows = try await fixture.store.queries.searchTranscriptions(query: "bright")
            XCTAssertEqual(rows.map(\.transcriptionPass), [scenario == .recovered ? 3 : 1])
            XCTAssertEqual(rows.map(\.audioPath), [path])
            let visible = try await fixture.store.queries.getTranscriptions(
                from: earlier.startTimestamp.addingTimeInterval(-1), to: later.endTimestamp.addingTimeInterval(1))
                .filter { $0.audioPath == path }.sorted { $0.startTime < $1.startTime }
            XCTAssertEqual(visible.map(\.text).joined(separator: " "), scenario == .recovered ? text : original.text)
            let recovered = try await fixture.store.queries.searchTranscriptions(query: "shore")
            XCTAssertEqual(recovered.map(\.audioPath), scenario == .recovered ? [path] : [])
            let unconfirmed = try await fixture.store.queries.searchTranscriptions(query: "trees")
            XCTAssertTrue(unconfirmed.isEmpty)
            if scenario == .revoked {
                XCTAssertFalse(proof.admitsMedia())
                let after = try await fixture.store.queries.getContextEntry(id: earlier.rawBatchID)
                XCTAssertEqual(after, original, "Revocation must also block the review receipt")
            }
        }
    }

    func testOpeningRetainsItsIndependentClueWhenTheNewerRecordingSettlesFirst() async throws {
        let fixture = try await makeCheckedContextFixture(followingStart: 32_000, reciprocal: true)
        let reader = fixture.liveReader
        let path = fixture.opening.relativePath
        let input = try await reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let recording = try XCTUnwrap(input)
        let issued = try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
        let before = try XCTUnwrap(issued)
        XCTAssertEqual(before.text, "red sails crossed cloudy harbour water")
        let other = try await fixture.store.queries.getContextEntry(id: fixture.target.rawBatchID)
        let laterText = try XCTUnwrap(other).text + " near shore"
        let timing = fixture.targetTiming + [3.46..<3.61, 3.70..<3.86]
        let model = QualityFixtureModel(text: laterText, response: .timed, architecture: .largeV3Turbo,
            timing: timing, expectedPrompt: fixture.verifiedWords) {}
        let stats = await fixture.review(using: model, includeOpening: true)
        XCTAssertEqual(stats.refinedCount, 1)
        let latest = try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
        let fresh = try XCTUnwrap(latest, "Settling the later recording must not strand its opening")
        XCTAssertEqual(fresh.text, before.text)
        XCTAssertTrue(fresh.admitsMedia())
        XCTAssertFalse(before.admitsMedia(), "The old proof cannot cross a revision")
        XCTAssertNotEqual(fresh, before)
        let selection = try await reader.selectAutomaticRefinement(inputPass: 2,
            scope: .newestSince(fixture.opening.startTimestamp.addingTimeInterval(-1)),
            cursor: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let result) = selection else { return XCTFail("The opening lost its turn") }
        XCTAssertEqual(result.path, path)

        // A revised sentence can keep the same row ID, path and clock.
        // Re-reading it must invalidate the certificate, even if the words
        // used by the hint themselves did not change.
        let settled = try await fixture.store.queries.getTranscriptions(
            from: fixture.target.startTimestamp, to: fixture.target.endTimestamp.addingTimeInterval(1))
            .filter { $0.audioPath == fixture.target.relativePath && $0.transcriptionPass == 3 }
        let edited = try XCTUnwrap(settled.first { $0.text.contains("shore") })
        try await fixture.store.queries.updateTranscriptionText(id: edited.id,
            text: edited.text.replacingOccurrences(of: "shore", with: "land"))
        let replacement = try await fixture.store.queries.getContextEntry(id: edited.id)
        XCTAssertTrue(replacement?.text.contains("land") == true)
        let invalid = try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
        XCTAssertNil(invalid)
        let rescan = try await reader.selectAutomaticRefinement(inputPass: 2,
            scope: .newestSince(fixture.opening.startTimestamp.addingTimeInterval(-1)),
            cursor: nil, excluding: [], requireNearbyContext: true)
        guard case .exhausted = rescan else { return XCTFail("A retired hint was queued again") }
    }

    func testFollowingContextSkipsARepeatedPhraseAndChecksTheNextIndependentRun() async throws {
        let fixture = try await makeCheckedContextFixture(followingStart: 32_000, repeatedHint: true)
        let path = fixture.opening.relativePath
        let reader = fixture.liveReader
        let loaded = try await reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let recording = try XCTUnwrap(loaded)
        let proof = try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
        XCTAssertEqual(proof?.text, "red sails crossed cloudy harbour water")
        XCTAssertTrue(proof?.usesFollowingWords == true)
    }

    func testLaterWordsAreUnusableAcrossOneSharedSampleOrAChangedGrant() async throws {
        for (change, start) in [(CaptureTransition.sameGrant, Int64(31_999)), (.newLane, 32_000), (.newFeature, 32_000)] {
            let fixture = try await makeCheckedContextFixture(transition: change, followingStart: start)
            let selected = try await fixture.liveReader.selectAutomaticRefinement(inputPass: 2,
                scope: .newestSince(fixture.opening.startTimestamp.addingTimeInterval(-1)),
                cursor: nil, excluding: [], requireNearbyContext: true)
            guard case .exhausted = selected else { return XCTFail("Unusable clue admitted at \(start), \(change)") }
        }
    }

    func testAutomaticContextCannotCrossTheOriginalPreviewGrant() async throws {
        for change in [CaptureTransition.newLane, .newFeature] {
            let fixture = try await makeCheckedContextFixture(transition: change)
            let selection = try await fixture.liveReader.selectAutomaticRefinement(inputPass: 2,
                scope: .newestSince(fixture.since), cursor: nil, excluding: [], requireNearbyContext: true)
            guard case .exhausted = selection else {
                return XCTFail("A different preview grant must not supply prompt words after \(change)")
            }
        }
    }

    func testPairedReviewOfEarlierExcerptUsesOnlyVerifiedContextAndNeverOpensItsNeighbour() async throws {
        let fixture = try await makeCheckedContextFixture()
        let path = fixture.target.relativePath
        let found = try await fixture.store.markers.audioManifest(relativePath: path)
        let manifest = try XCTUnwrap(found)
        let reader = fixture.liveReader
        let selected = try await reader.selectAutomaticRefinement(inputPass: 2, scope: .newestSince(fixture.since),
            cursor: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let candidate) = selected else { return XCTFail("Missing checked target") }
        let target = AudioTranscriptionQueries.EarlierReview(candidate: candidate, pass: 2, manifest: manifest)
        let bounded = try await reader.selectAutomaticRefinement(inputPass: 2,
            scope: .missed(since: fixture.since, before: Date()), cursor: nil, excluding: [], requireNearbyContext: true)
        if case .candidate(let boundedCandidate) = bounded {
            XCTAssertEqual(boundedCandidate, candidate)
        } else { XCTFail("The pre-pairing lookup missed an eligible checked excerpt") }
        if manifest.hasRecoveryPCMOrigin {
            // A refused encoder must use the recovery route, never an AAC
            // exception. Its own checked context is still available locally.
            XCTAssertTrue(AudioRecoveryPath.isRecording(path))
            XCTAssertNil(target)
            try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
                let loaded = try await reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let recording = try XCTUnwrap(loaded)
                let proof = try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
                XCTAssertEqual(proof?.text, fixture.verifiedWords)
                XCTAssertTrue(proof?.admitsMedia() == true)
                fixture.privacy.block()
                XCTAssertFalse(proof?.admitsMedia() == true)
            }
            return
        }
        let earlier = try XCTUnwrap(target)
        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            try await AudioTranscriptionQueries.$earlierReview.withValue(earlier) {
                let pinned = try await reader.selectAutomaticRefinement(inputPass: 2, scope: .newestSince(fixture.since),
                    cursor: nil, excluding: [], requireNearbyContext: true)
                if case .candidate(let current) = pinned { XCTAssertEqual(candidate, current) }
                else { XCTFail("The selected excerpt lost its checked context while waiting for a permit") }
                let loaded = try await reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let recording = try XCTUnwrap(loaded)
                let proof = try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
                XCTAssertEqual(proof?.text, fixture.verifiedWords)
                let pair = try XCTUnwrap(fixture.store.lineage.checkedPairs(for: path).first)
                let forbidden = try await reader.automaticRecordingForRefinement(
                    batchAudioPath: pair.neighbour.path, inputPass: 1)
                XCTAssertNil(forbidden)
                XCTAssertFalse(AudioTranscriptionQueries.permitsReviewMedia(pair.neighbour.manifest))
                fixture.privacy.block()
                XCTAssertFalse(proof?.admitsMedia() == true)
                let lost = try await reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                XCTAssertNil(lost)
            }
        }
    }

    func testAutomaticContextUsesOnlyCheckedWordsBeforeTheTargetRecording() async throws {
        let fixture = try await makeCheckedContextFixture()
        let store = fixture.store, liveReader = fixture.liveReader, target = fixture.target
        let verifiedWords = fixture.verifiedWords, privacy = fixture.privacy, since = fixture.since
        let selection = try await store.queries.automaticRefinementSelection(inputPass: 2, scope: .newestSince(since),
            cursor: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let candidate) = selection else {
            return XCTFail("The checked earlier words did not admit the target for contextual review")
        }
        XCTAssertEqual(candidate.path, target.relativePath)
        XCTAssertEqual(candidate.inputPass, 1)
        let automaticSelection = try await liveReader.selectAutomaticRefinement(inputPass: 2, scope: .newestSince(since),
            cursor: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let automaticCandidate) = automaticSelection else {
            return XCTFail("The automatic reader did not find the target for contextual review")
        }
        XCTAssertEqual(automaticCandidate, candidate)
        let selectedRecording = try await store.queries.recordingForRefinement(batchAudioPath: candidate.path,
            inputPass: candidate.inputPass)
        let recording = try XCTUnwrap(selectedRecording)
        let snapshot = try await store.queries.getNearbyRefinementText(forBatchPath: candidate.path, recording: recording)
        XCTAssertEqual(snapshot, verifiedWords)
        let readerSnapshot = try await liveReader.automaticNearbyRefinementText(forBatchPath: candidate.path,
            recording: recording)
        XCTAssertEqual(readerSnapshot, verifiedWords)

        let selectedProof = try await liveReader.automaticRefinementContext(forBatchPath: candidate.path, recording: recording)
        let proof = try XCTUnwrap(selectedProof)
        XCTAssertEqual(proof.text, verifiedWords)
        XCTAssertTrue(proof.admitsMedia())
        let before = try await store.queries.getContextEntry(id: target.rawBatchID)
        let targetVersion = try XCTUnwrap(SavedAACVersion(target.fileURL))
        privacy.block()
        privacy.allowCheckedReads()
        XCTAssertFalse(proof.admitsMedia())
        try LocalAudioRefinementDecode.$promptSource.withValue(proof) {
            XCTAssertThrowsError(try LocalAudioRefinementDecode.checkPromptSource())
        }
        let freshTargetPermit = try privacy.permit()
        let recorded = try await store.queries.markWordingReviewed(batchAudioPath: candidate.path, expected: recording,
            expectedContext: try XCTUnwrap(snapshot), contextProof: proof, privacyFence: freshTargetPermit,
            mediaIsCurrent: { SavedAACVersion(target.fileURL) == targetVersion })
        XCTAssertFalse(recorded, "The target remains readable, but its earlier hint lost permission")
        let revoked = try await liveReader.automaticNearbyRefinementText(forBatchPath: candidate.path, recording: recording)
        XCTAssertNil(revoked)

        let contextModel = QualityFixtureModel(architecture: .largeV3Turbo) {}
        let stats = await fixture.review(using: contextModel)
        XCTAssertEqual(stats.attemptedCount, 0)
        let contextualInputs = await contextModel.inputs
        XCTAssertTrue(contextualInputs.isEmpty)
        let after = try await store.queries.getContextEntry(id: target.rawBatchID)
        XCTAssertEqual(after, before)
    }

    func testAutomaticContextRejectsAnIdenticalHintFromAReplacementSourceDuringInference() async throws {
        for switchSource in [false, true] {
            let fixture = try await makeCheckedContextFixture()
            let queries = fixture.store.queries, liveReader = fixture.liveReader, target = fixture.target
            let hint = fixture.verifiedWords
            let raw = try await queries.getContextEntry(id: target.rawBatchID)
            let draft = try XCTUnwrap(raw)
            let selected = try await queries.recordingForRefinement(batchAudioPath: target.relativePath, inputPass: 1)
            let recording = try XCTUnwrap(selected)
            let originalContext = try await liveReader.automaticRefinementContext(forBatchPath: target.relativePath,
                recording: recording)
            let issued = try XCTUnwrap(originalContext)
            XCTAssertEqual(issued.text, hint)
            let targetPCM = try ExactAudioDecoder.decode(aac: Data(contentsOf: target.fileURL),
                expectedFrames: target.frameCount)
            let replacementStart = target.startTimestamp.addingTimeInterval(-3)
            let replacementPath: String?
            if switchSource {
                let audio = try await fixture.writer.writeFullBatch(audioData: Data(targetPCM.prefix(32_000)),
                    timestamp: replacementStart, source: target.source)
                replacementPath = audio.filePath
            } else {
                replacementPath = nil
            }

            let revisedText = draft.text + " near shore"
            let timing = fixture.targetTiming + [3.46..<3.61, 3.70..<3.86]
            let model = QualityFixtureModel(text: revisedText, response: .timed, architecture: .largeV3Turbo,
                timing: timing, expectedPrompt: hint) {
                guard let replacementPath else { return }
                do {
                    _ = try await queries.insertTranscription(sessionID: nil, text: hint, startTime: replacementStart,
                        endTime: replacementStart.addingTimeInterval(1), source: target.source, confidence: 0.99,
                        words: [], audioPath: replacementPath, batchAudioPath: replacementPath)
                    let replacement = try await liveReader.automaticRefinementContext(
                        forBatchPath: target.relativePath, recording: recording)
                    XCTAssertEqual(replacement?.text, issued.text)
                    XCTAssertNotEqual(replacement, issued)
                    XCTAssertTrue(issued.admitsMedia(), "The original media did not change")
                } catch {
                    XCTFail("Could not add the other confirmed source during inference: \(error)")
                }
            }

            let stats = await fixture.review(using: model)
            XCTAssertEqual(stats.attemptedCount, 1)
            XCTAssertEqual(stats.refinedCount, switchSource ? 0 : 1)
            XCTAssertEqual(stats.keptCount, 0)
            let inputs = await model.inputs
            XCTAssertEqual(inputs, [targetPCM])
            let revisions = try await queries.searchTranscriptions(query: "harbour")
            XCTAssertEqual(revisions.map(\.transcriptionPass), [switchSource ? 1 : 3])
            XCTAssertEqual(revisions.map(\.text), [switchSource ? draft.text : revisedText])
            XCTAssertEqual(revisions.map(\.audioPath), [target.relativePath])
            let addedWords = try await queries.searchTranscriptions(query: "shore")
            XCTAssertEqual(addedWords.map(\.text), switchSource ? [] : [revisedText])
            let retained = try await queries.getRetainedFirstPassEntry(id: target.rawBatchID)
            XCTAssertEqual(retained, draft)
        }
    }

    func testAutomaticContextFindsCheckedTargetAcrossPagesOfUnqualifiedRows() async throws {
        let fixture = try await makeCheckedContextFixture()
        let reader = fixture.liveReader
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.newestSince(fixture.since)
        for offset in [-1.0, 1.0] {
            for index in 1...140 {
                let start = fixture.target.startTimestamp.addingTimeInterval(offset * Double(index) * 0.005)
                _ = try await fixture.store.queries.insertTranscription(sessionID: nil, text: "", startTime: start,
                    endTime: start.addingTimeInterval(0.003), source: .system, confidence: nil, words: [])
            }
            var selection = try await reader.selectAutomaticRefinement(inputPass: 2, scope: scope,
                cursor: nil, excluding: [], requireNearbyContext: true)
            if offset > 0 {
                guard case .scanIncomplete(let cursor) = selection else {
                    return XCTFail("The first page of newer rows must return its continuation before the target")
                }
                selection = try await reader.selectAutomaticRefinement(inputPass: 2, scope: scope,
                    cursor: cursor, excluding: [], requireNearbyContext: true)
            }
            guard case .candidate(let candidate) = selection else {
                return XCTFail("The checked target was skipped at the page boundary")
            }
            XCTAssertEqual(candidate.path, fixture.target.relativePath)
            XCTAssertEqual(candidate.inputPass, 1)
        }
    }

    func testAutomaticContextRequiresIndependentAgreementAndTimingForFinalWordCorrection() async throws {
        enum Scenario: CaseIterable {
            case aligned, interleavedNativeTracks, differentOccurrence, differentQualityWords, missingCorrectionTiming
            case changedPrivacy
            case straddlesTwoWords, hintContainsReplacement, movedWithinWindow, gapOutsideEarlierWords
            case weakQuality, qualityOutsideInput, missingAdjacentTiming
        }

        for scenario in Scenario.allCases {
            let root = try temporaryRoot()
            addTeardownBlock { try FileManager.default.removeItem(at: root) }
            let store = try await Store(root)
            addTeardownBlock { try await store.close() }
            let liveReader = LiveAudioContextReader(database: store.database)
            addTeardownBlock { await liveReader.close() }
            let writer = AudioSegmentWriter(storageRoot: root)
            let privacy = AudioPrivacyOutput()
            let saved = "The worker had packed several heavy wooden crates."
            let corrected = "The worker had packed several heavy wooden boxes."
            let fragments: [(samples: Range<Int64>, text: String)] = [
                (0..<19_200, "The worker had packed several"), (19_200..<38_400, "heavy"),
                (38_400..<57_600, "wooden"), (57_600..<76_800, "crates.")
            ]
            let timing = [0.08..<0.24, 0.26..<0.41, 0.44..<0.56, 0.60..<0.76, 0.82..<1.03,
                          1.24..<1.44, 2.48..<2.69, 3.70..<3.91]
            let item = try await store.write(source: .microphone, frequency: 440, draft: saved,
                                              liveFragments: fragments, frameCount: 80_000)
            let recording = item.receipt
            let registered = try await store.markers.audioManifest(relativePath: recording.relativePath)
            let manifest = try XCTUnwrap(registered)
            let original = try Data(contentsOf: recording.fileURL)
            let expectedPCM = try ExactAudioDecoder.decode(aac: original, expectedFrames: recording.frameCount)
            let expectedWindows = fragments.flatMap { fragment in
                Array(repeating: fragment.samples, count: fragment.text.split(separator: " ").count)
            }
            XCTAssertEqual(store.queries.excerptWindows(rowID: recording.rawBatchID, manifest: manifest, saved: saved),
                           expectedWindows, "\(scenario)")

            let first = QualityFixtureModel(text: corrected, architecture: .small) {}
            let completed = expectation(description: "Small finished its unprompted reading: \(scenario)")
            let manager = AudioProcessingManager(transcriptionService: first, transcriptionQueries: store.queries,
                audioWriter: writer, governor: LimitedQualityPermits(released: completed))
            await manager.setWindowedQualityReader(.init(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { batch in
                try await WindowedExcerptAudio.readQuality(batch, storeID: store.storeID, queries: store.queries,
                                                           markers: store.markers, media: store.media)
            })
            await manager.setStandaloneExcerptReviewAvailability { _ in .ready }
            let input = AsyncStream<CapturedAudio>.makeStream()
            let worker = Task { await manager.startProcessing(audioStream: input.stream) }
            await fulfillment(of: [completed], timeout: 5)
            input.continuation.finish()
            await worker.value
            let firstInputs = await first.inputs
            XCTAssertEqual(firstInputs, [expectedPCM], "\(scenario)")
            let beforeQuality = try await store.queries.getContextEntry(id: recording.rawBatchID)
            XCTAssertEqual(beforeQuality?.text, saved, "\(scenario)")
            XCTAssertEqual(beforeQuality?.transcriptStatus, "needs_review", "\(scenario)")

            if scenario == .interleavedNativeTracks {
                try store.fillRecentTrackWindows(agreement: privacy.readingAgreement, fence: privacy.permit(),
                    after: recording.rawBatchID, digest: manifest.sha256)
                XCTAssertEqual(store.queries.excerptWindows(rowID: recording.rawBatchID, manifest: manifest, saved: saved),
                               expectedWindows)
            }

            let mediaReader = AudioRefinementMediaReader(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { path, source in
                guard let manifest = try await store.markers.audioManifest(relativePath: path),
                      manifest.source == source else { throw MarkerAudioMediaError.invalidMedia }
                return (manifest, try await store.media.verifiedBytes(for: manifest))
            }
            let qualityText = scenario == .differentQualityWords
                ? "The worker had packed several heavy wooden baskets." : corrected
            let missing = scenario == .missingCorrectionTiming ? timing.count - 1 :
                (scenario == .missingAdjacentTiming ? timing.count - 2 : 2)
            var initialTiming = timing
            if scenario == .qualityOutsideInput { initialTiming[5] = 1.14..<1.44 }
            let qualityModel = QualityFixtureModel(text: qualityText, response: .timed, architecture: .largeV3Turbo,
                timing: initialTiming, uncertainPrefix: scenario == .weakQuality ? timing.count : 0,
                untimedWordIndex: missing) {}
            let quality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: store.queries,
                audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: { liveReader })
            let since = recording.startTimestamp.addingTimeInterval(-1)
            let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            let qualityInputs = await qualityModel.inputs
            XCTAssertEqual(qualityInputs, [expectedPCM], "\(scenario)")
            XCTAssertEqual(second.attemptedCount, 1, "\(scenario)")
            XCTAssertEqual(second.refinedCount, 0, "\(scenario)")
            XCTAssertEqual(second.keptCount, 1, "\(scenario)")
            XCTAssertEqual(second.failedCount, 0, "\(scenario)")
            let afterQuality = try await store.queries.getContextEntry(id: recording.rawBatchID)
            XCTAssertEqual(afterQuality?.text, saved, "\(scenario)")
            XCTAssertTrue(afterQuality?.qualityFlags?.contains(AudioPreparationMetadata.contextRequested) == true,
                          "\(scenario)")
            let earlyHits = try await store.queries.searchTranscriptions(query: "boxes")
            XCTAssertTrue(earlyHits.isEmpty, "\(scenario)")

            let neighbour = scenario == .hintContainsReplacement
                ? "The shipping committee has counted the boxes."
                : "The shipping committee has finished its quarterly agenda."
            let neighbourStart = recording.startTimestamp.addingTimeInterval(-10)
            let neighbourPCM = (0..<16_000).map { Int16(6_000 * sin(Double($0) * 0.17)) }.withUnsafeBytes { Data($0) }
            let neighbouringAudio = try await writer.writeFullBatch(audioData: neighbourPCM, timestamp: neighbourStart,
                                                                    source: recording.source)
            _ = try await store.queries.insertTranscription(sessionID: nil, text: neighbour, startTime: neighbourStart,
                endTime: neighbourStart.addingTimeInterval(1), source: recording.source, confidence: nil, words: [],
                audioPath: neighbouringAudio.filePath, batchAudioPath: neighbouringAudio.filePath)
            if scenario == .changedPrivacy {
                privacy.block()
                privacy.allowCheckedReads()
            }
            var contextualTiming = timing
            if scenario == .differentOccurrence {
                // Still within the final Live fragment, but disjoint from Turbo's unprompted word.
                contextualTiming[timing.count - 1] = 4.32..<4.53
            } else if scenario == .straddlesTwoWords {
                contextualTiming[timing.count - 1] = 3.80..<4.53
            } else if scenario == .movedWithinWindow {
                contextualTiming[timing.count - 1] = 3.74..<3.96
            } else if scenario == .gapOutsideEarlierWords {
                // Context alone is ordered, but the word would overlap its
                // neighbour in the earlier, unprompted reading.
                contextualTiming[2] = 0.44..<0.64
                contextualTiming[3] = 0.65..<0.76
            }
            let contextModel = QualityFixtureModel(text: corrected, response: .timed, architecture: .largeV3Turbo,
                                                   timing: contextualTiming, expectedPrompt: neighbour) {}
            let context = AudioContextualRefinementManager(transcriptionService: contextModel,
                transcriptionQueries: store.queries, audioWriter: writer, storageRoot: root, mediaReader: mediaReader,
                automaticReader: { liveReader }, power: { (true, false) })
            let third = await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                await context.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            }
            let contextInputs = await contextModel.inputs
            XCTAssertEqual(contextInputs, [expectedPCM], "\(scenario)")
            let accepted = scenario == .aligned || scenario == .interleavedNativeTracks || scenario == .movedWithinWindow
            XCTAssertEqual(third.attemptedCount, 1, "\(scenario)")
            XCTAssertEqual(third.refinedCount, accepted ? 1 : 0, "\(scenario)")
            XCTAssertEqual(third.keptCount, accepted ? 0 : 1, "\(scenario)")
            XCTAssertEqual(third.failedCount, 0, "\(scenario)")
            let hits = try await store.queries.searchTranscriptions(query: "wooden")
            XCTAssertEqual(hits.map(\.text), [accepted ? corrected : saved], "\(scenario)")
            XCTAssertEqual(hits.map(\.transcriptionPass), [accepted ? 3 : 1], "\(scenario)")
            XCTAssertEqual(hits.map(\.audioPath), [recording.relativePath], "\(scenario)")
            if accepted {
                let row = try XCTUnwrap(hits.first)
                // The last pass keeps playback anchors, not the internal
                // word windows used to evaluate a subsequent pass.
                let anchor = try XCTUnwrap(store.lineage.anchors(for: hits, storeID: store.storeID)[row.id])
                let originalSamples: Range<Int64> = 1_280..<62_560
                XCTAssertEqual(anchor.samples, originalSamples, "\(scenario)")
                XCTAssertEqual(anchor.recognisedRanges, [originalSamples], "\(scenario)")
                let start = try XCTUnwrap(beforeQuality).startTime
                let storedEnd = Schema.timestampToDate(Schema.dateToTimestamp(start.addingTimeInterval(3.91)))
                XCTAssertEqual(row.endTime, storedEnd, "\(scenario)")
            }
            let correctedHits = try await store.queries.searchTranscriptions(query: "boxes")
            let savedHits = try await store.queries.searchTranscriptions(query: "crates")
            let thisRecording = correctedHits.filter { $0.audioPath == recording.relativePath }
            XCTAssertEqual(thisRecording, accepted ? hits : [], "\(scenario)")
            XCTAssertEqual(savedHits, accepted ? [] : hits, "\(scenario)")
            let retained = try await store.queries.getRetainedFirstPassEntry(id: recording.rawBatchID)
            XCTAssertEqual(retained?.text, saved, "\(scenario)")
            let playback = try await store.media.verifiedBytes(for: manifest)
            XCTAssertEqual(playback, original, "\(scenario)")
            XCTAssertEqual(try Data(contentsOf: recording.fileURL), original, "\(scenario)")
        }
    }

    func testReopenedExcerptKeepsOriginalWordsInQualityAndContextReviews() async throws {
        for evidence in [ExcerptEvidence.reopenedAligned, .reopenedDisjoint] {
            for contextual in [false, true] {
                try await reviewExcerpt(evidence: evidence, contextual: contextual)
            }
        }
    }

    private enum SpellingScenario: CaseIterable {
        case aligned, missingAnchor, lostAgreement, firstDisagrees, hintContainsRepair, drift, weakAnchor
        case partialQualityAndContext, partialQualityWithCompleteContext
        case partialQualityMissingTarget, partialQualityMissingAnchor, partialQualityWrongWindow

        var qualityUntimedWord: Int? {
            switch self {
            case .partialQualityAndContext, .partialQualityWithCompleteContext, .partialQualityWrongWindow: 1
            case .partialQualityMissingTarget: 8
            case .partialQualityMissingAnchor: 7
            default: nil
            }
        }

        var contextUntimedWord: Int? {
            switch self {
            case .partialQualityWithCompleteContext: nil
            case .missingAnchor: 7
            default: 0
            }
        }
    }

    private enum FinalSentenceSpellingScenario: CaseIterable {
        case agrees, smallDisagrees, qualityDisagrees, contextDisagrees, repeatedSentence
        case missingAnchor, weakAnchor, targetOutsideWindow, differentTiming
        case alignedPhrase, phraseElsewhere, phraseDifferentReading, phraseWeakWord, phraseGap, phraseWithoutFinalOverlap
    }

    func testAutomaticContextSpellingKeepsTheUntimedDraftAndOriginalRecording() async throws {
        try await checkAutomaticContextSpelling(SpellingScenario.allCases.map { ($0, nil) })
    }

    func testAutomaticContextSpellingFindsTheUniqueFinalSentenceInThreeFullReadings() async throws {
        try await checkAutomaticContextSpelling(FinalSentenceSpellingScenario.allCases.map { (.aligned, $0) })
    }

    private typealias SpellingReviewSchedule = (beforeQuality: Duration, beforeContext: Duration, acceptsSpelling: Bool)

    func testAutomaticFinalSentenceSpellingEvidenceExpiresFromUnpromptedRetention() async throws {
        let schedules: [SpellingReviewSchedule] = [
            (.seconds(470), .seconds(530), true),
            (.seconds(470), .seconds(899), true),
            (.seconds(900), .zero, false),
            (.seconds(470), .seconds(900), false)
        ]
        for schedule in schedules {
            try await checkAutomaticContextSpelling([(.aligned, .agrees)], schedule: schedule)
        }
    }

    func testAutomaticFinalSentenceSpellingKeepsDraftWhenItsEndingSuppliesLinkedGrowth() async throws {
        try await checkAutomaticContextSpelling([(.aligned, .agrees)], hasLinkedSuccessor: true)
    }

    private func checkAutomaticContextSpelling(_ cases: [(SpellingScenario, FinalSentenceSpellingScenario?)],
                                               schedule: SpellingReviewSchedule? = nil,
                                               hasLinkedSuccessor: Bool = false) async throws {
        for (scenario, finalSentence) in cases {
            let scenarioName = schedule.map { "quality after \($0.beforeQuality), context \($0.beforeContext) later" }
                ?? finalSentence.map { String(describing: $0) } ?? String(describing: scenario)
            let root = try temporaryRoot()
            addTeardownBlock { try FileManager.default.removeItem(at: root) }
            let store = try await Store(root)
            addTeardownBlock { try await store.close() }
            let liveReader = LiveAudioContextReader(database: store.database)
            addTeardownBlock { await liveReader.close() }
            let writer = AudioSegmentWriter(storageRoot: root)
            let privacy = AudioPrivacyOutput()
            let agreementClock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
            let agreement = schedule == nil ? privacy.readingAgreement
                : ExcerptReadingAgreement(now: { agreementClock.withLock { $0 } })
            let draftOpening = "The witness called after dinner."
            let draftEnding = "She said the prisoner was still jiled."
            let repairedEnding = "She said the prisoner was still jailed."
            let saved = finalSentence == nil ? "He's neighbour reported, they expected nobody to be jiled."
                : "\(draftOpening) \(draftEnding)"
            let corrected = saved.replacingOccurrences(of: "jiled", with: "jailed")
            let unprompted = "His neighbour reported, they expected nobody to be jailed."
            let full = "His neighbour reported, \"They expected nobody to be jailed.\""
            var firstText = scenario == .firstDisagrees ? "Her" + unprompted.dropFirst(3) : unprompted
            var qualityText = full
            var contextText = full
            var fragments: [(samples: Range<Int64>, text: String)] = [
                (0..<19_200, "He's neighbour reported,"), (19_200..<38_400, "they expected nobody"),
                (38_400..<57_600, "to be"), (57_600..<76_800, "jiled.")
            ]
            let timing = [0.08..<0.24, 0.26..<0.41, 0.44..<0.64, 1.25..<1.44, 1.47..<1.66, 1.69..<1.88,
                          2.50..<2.69, 2.75..<2.94, 3.72..<3.92]
            var qualityTiming = timing
            if scenario == .partialQualityWrongWindow { qualityTiming[7] = 3.61..<3.70 }
            var contextualTiming = qualityTiming
            // Still in the same fragment, with 90% overlap in the agreeing read.
            let movement = scenario == .drift ? 0.045 : 0.020
            contextualTiming[8] = (timing[8].lowerBound + movement)..<(timing[8].upperBound + movement)
            var qualityUntimedWord = scenario.qualityUntimedWord
            var contextUntimedWord = scenario.contextUntimedWord
            var contextWeakWord = scenario == .weakAnchor ? 7 : nil

            if let finalSentence {
                let spokenBySomeoneElse = "He said the prisoner was still jailed."
                let smallEnding = finalSentence == .smallDisagrees ? spokenBySomeoneElse : repairedEnding
                let repeated = finalSentence == .repeatedSentence ? " \(repairedEnding)" : ""
                firstText = "Yesterday we heard distant shouting. \(smallEnding)\(repeated) The guards walked away."
                let qualityEnding = finalSentence == .qualityDisagrees
                    ? "She said the inmate was still jailed." : repairedEnding
                qualityText = "Nobody stopped along the road. \(qualityEnding) A wagon approached."
                let contextEnding = finalSentence == .contextDisagrees ? spokenBySomeoneElse : repairedEnding
                contextText = "Somebody knocked near the gate. \(contextEnding) The dogs barked."

                fragments = [(0..<38_400, draftOpening), (38_400..<76_800, draftEnding)]
                qualityTiming = [0.08..<0.24, 0.26..<0.41, 0.44..<0.64, 0.69..<0.85, 0.91..<1.06,
                                 2.45..<2.60, 2.64..<2.79, 2.83..<2.98, 3.10..<3.40, 3.50..<3.65, 3.70..<3.85, 3.95..<4.15,
                                 5.05..<5.18, 5.21..<5.33, 5.36..<5.50]
                // Indices 10 and 11 are “still” and “jailed”. Agreeing readings
                // omit unrelated labels on opposite sides of the target sentence.
                qualityUntimedWord = 1
                contextUntimedWord = finalSentence == .missingAnchor ? 10 : 14
                contextWeakWord = finalSentence == .weakAnchor ? 10 : nil
                if finalSentence == .targetOutsideWindow { qualityTiming[11] = 4.85..<5.02 }
                contextualTiming = qualityTiming
                if finalSentence == .differentTiming { contextualTiming[11] = 4.16..<4.36 }
                // Whole timed readings can disagree about the divisions
                // between short words despite agreeing on the entire phrase.
                if [.alignedPhrase, .phraseElsewhere, .phraseDifferentReading,
                    .phraseWeakWord, .phraseGap, .phraseWithoutFinalOverlap].contains(finalSentence) {
                    qualityUntimedWord = nil
                    contextUntimedWord = nil
                    qualityTiming[5...11] = [2.45..<2.68, 2.68..<2.94, 2.96..<3.22, 3.23..<3.52,
                                             3.55..<3.65, 3.66..<3.83, 3.86..<4.65]
                    contextualTiming = qualityTiming
                    contextualTiming[5...11] = [2.48..<2.69, 2.70..<2.86, 2.90..<3.24, 3.26..<3.59,
                                                3.65..<3.82, 3.82..<4.04, 4.06..<4.50]
                    if finalSentence != .phraseDifferentReading { contextText = qualityText }
                    if finalSentence == .phraseWeakWord { contextWeakWord = 11 }
                    if finalSentence == .phraseGap {
                        contextualTiming[9] = 3.82..<3.88
                        contextualTiming[10] = 3.90..<4.04
                    }
                    if finalSentence == .phraseWithoutFinalOverlap { contextualTiming[11] = 4.52..<4.74 }
                    if finalSentence == .phraseElsewhere {
                        contextualTiming[5...11] = [2.45..<2.52, 2.54..<2.68, 2.69..<2.74, 2.75..<2.91,
                                                    2.92..<3.12, 3.13..<3.31, 3.32..<3.82]
                    }
                }
            }

            let preview = hasLinkedSuccessor ? WindowedRecordingExcerpts(storeID: store.storeID) : nil
            let lane = NativeMutationFence()
            let item = try await store.write(source: .microphone, frequency: 440, draft: saved,
                liveFragments: fragments, frameCount: finalSentence == nil ? 80_000 : 89_600, preview: preview, lane: lane)
            let recording = item.receipt
            if finalSentence != nil {
                let registered = try await store.markers.audioManifest(relativePath: recording.relativePath)
                let manifest = try XCTUnwrap(registered)
                let expectedWindows = fragments.flatMap { fragment in
                    Array(repeating: fragment.samples, count: fragment.text.split(separator: " ").count)
                }
                XCTAssertEqual(store.queries.excerptWindows(rowID: recording.rawBatchID, manifest: manifest, saved: saved),
                               expectedWindows, "\(scenarioName)")
            }
            let original = try Data(contentsOf: recording.fileURL)
            let expectedPCM = try ExactAudioDecoder.decode(aac: original, expectedFrames: recording.frameCount)
            let first = QualityFixtureModel(text: firstText, architecture: .small) {}
            let completed = expectation(description: "First reading finished for \(scenarioName)")
            let manager = AudioProcessingManager(transcriptionService: first, transcriptionQueries: store.queries,
                audioWriter: writer, governor: LimitedQualityPermits(released: completed))
            await manager.setWindowedQualityReader(.init(agreement: agreement,
                privacyPermit: { try privacy.permit() }) { batch in
                try await WindowedExcerptAudio.readQuality(batch, storeID: store.storeID, queries: store.queries,
                                                           markers: store.markers, media: store.media)
            })
            await manager.setStandaloneExcerptReviewAvailability { _ in .ready }
            let input = AsyncStream<CapturedAudio>.makeStream()
            let worker = Task { await manager.startProcessing(audioStream: input.stream) }
            await fulfillment(of: [completed], timeout: 5)
            input.continuation.finish()
            await worker.value

            let mediaReader = AudioRefinementMediaReader(agreement: agreement,
                privacyPermit: { try privacy.permit() }) { path, source in
                guard let manifest = try await store.markers.audioManifest(relativePath: path),
                      manifest.source == source else { throw MarkerAudioMediaError.invalidMedia }
                return (manifest, try await store.media.verifiedBytes(for: manifest))
            }
            let qualityModel = QualityFixtureModel(text: qualityText, response: .timed, architecture: .largeV3Turbo,
                timing: qualityTiming, untimedWordIndex: qualityUntimedWord) {}
            let quality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: store.queries,
                audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: { liveReader })
            let since = recording.startTimestamp.addingTimeInterval(-1)
            if let schedule { agreementClock.withLock { $0 = $0.advanced(by: schedule.beforeQuality) } }
            let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            XCTAssertEqual(second.keptCount, 1, "\(scenarioName)")
            let previousRow = try await store.queries.getContextEntry(id: recording.rawBatchID)
            let previous = try XCTUnwrap(previousRow)
            XCTAssertEqual(previous.text, saved, "\(scenarioName)")
            XCTAssertEqual(previous.transcriptStatus, "needs_review", "\(scenarioName)")
            let oldSelection = try XCTUnwrap(WindowedExcerptAudioSelection(previous))
            let oldAnchor = try XCTUnwrap(store.lineage.anchors(for: [previous], storeID: store.storeID)[previous.id])
            XCTAssertNotNil(oldAnchor.excerptLink)

            let successor: AudioTranscription?
            if let preview {
                let tailInput = try XCTUnwrap(fragments.last?.samples)
                // Give the next original the same opening PCM and continue it
                // past the previous input's end under the same capture grant.
                let nextStart = tailInput.lowerBound - 6_400
                let opening = 6_400..<(tailInput.upperBound + 3_200 - nextStart)
                let nextText = "She said the prisoner was still jailed when the lookout left."
                let next = try await store.write(source: .microphone, draft: nextText,
                    liveFragments: [(opening, nextText)], frameCount: 64_000, startSample: nextStart, preview: preview, lane: lane)
                let nextID = next.receipt.rawBatchID
                let nextRow = try await store.queries.getContextEntry(id: nextID)
                let row = try XCTUnwrap(nextRow)
                let nextAnchor = try XCTUnwrap(store.lineage.anchors(for: [row], storeID: store.storeID)[nextID])
                let tailLink = try XCTUnwrap(oldAnchor.excerptLink)
                let nextLink = try XCTUnwrap(nextAnchor.excerptLink)
                XCTAssertEqual(nextLink.extendsInputID, tailLink.lastInputID)
                let pending = try await store.queries.getUntranscribedBatches()
                let nextBatch = try XCTUnwrap(pending.first { $0.id == nextID })
                XCTAssertTrue(store.queries.hasLinkedOpening(nextBatch))
                successor = row
            } else {
                successor = nil
            }

            let prompt = scenario == .hintContainsRepair ? "The committee learned that the suspect was jailed."
                : "The orchard committee has finished its quarterly agenda."
            let neighbourStart = recording.startTimestamp.addingTimeInterval(-10)
            let neighbour = try await writer.writeFullBatch(audioData: Data(expectedPCM.prefix(32_000)),
                                                            timestamp: neighbourStart, source: recording.source)
            _ = try await store.queries.insertTranscription(sessionID: nil, text: prompt, startTime: neighbourStart,
                endTime: neighbourStart.addingTimeInterval(1), source: recording.source, confidence: nil, words: [],
                audioPath: neighbour.filePath, batchAudioPath: neighbour.filePath)
            if scenario == .lostAgreement {
                privacy.block()
                privacy.allowCheckedReads()
            }

            let contextModel = QualityFixtureModel(text: contextText, response: .timed, architecture: .largeV3Turbo,
                timing: contextualTiming, expectedPrompt: prompt, untimedWordIndex: contextUntimedWord,
                weakWordIndex: contextWeakWord) {}
            let context = AudioContextualRefinementManager(transcriptionService: contextModel,
                transcriptionQueries: store.queries, audioWriter: writer, storageRoot: root, mediaReader: mediaReader,
                automaticReader: { liveReader }, power: { (true, false) })
            if let schedule { agreementClock.withLock { $0 = $0.advanced(by: schedule.beforeContext) } }
            let third = await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                await context.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            }
            for model in [first, qualityModel, contextModel] {
                let readPCM = await model.inputs
                XCTAssertEqual(readPCM, [expectedPCM], "\(scenarioName)")
            }
            let accepted = finalSentence.map {
                ($0 == .agrees || $0 == .alignedPhrase) && (schedule?.acceptsSpelling ?? true) && !hasLinkedSuccessor
            }
                ?? [.aligned, .partialQualityAndContext, .partialQualityWithCompleteContext].contains(scenario)
            XCTAssertEqual(third.attemptedCount, 1, "\(scenarioName)")
            XCTAssertEqual(third.refinedCount, accepted ? 1 : 0, "\(scenarioName)")
            XCTAssertEqual(third.keptCount, accepted ? 0 : 1, "\(scenarioName)")
            XCTAssertEqual(third.failedCount, 0, "\(scenarioName)")
            let hits = try await store.queries.searchTranscriptions(query: finalSentence == nil ? "neighbour" : "witness")
            XCTAssertEqual(hits.count, 1, "\(scenarioName)")
            let current = try XCTUnwrap(hits.first)
            XCTAssertEqual(Array(current.text.utf8), Array((accepted ? corrected : saved).utf8), "\(scenarioName)")
            XCTAssertEqual(current.transcriptionPass, accepted ? 3 : 1, "\(scenarioName)")
            XCTAssertEqual(current.transcriptStatus, "needs_review", "\(scenarioName)")
            XCTAssertEqual(current.audioPath, recording.relativePath)
            XCTAssertEqual(current.startTime, previous.startTime)
            XCTAssertEqual(current.endTime, previous.endTime)
            XCTAssertEqual(current.audioVariant, "raw")
            XCTAssertNil(current.confidence)
            XCTAssertNil(current.detectedLanguage)
            let retained = try await store.queries.getRetainedFirstPassEntry(id: recording.rawBatchID)
            XCTAssertEqual(retained?.text, saved)
            let oldMatches = try await store.queries.searchTranscriptions(query: "jiled")
            let newMatches = try await store.queries.searchTranscriptions(query: "jailed")
            XCTAssertEqual(oldMatches, accepted ? [] : hits, "\(scenarioName)")
            XCTAssertEqual(newMatches.filter { $0.audioPath == recording.relativePath }, accepted ? hits : [], "\(scenarioName)")
            if accepted {
                XCTAssertNotEqual(current.id, previous.id)
                XCTAssertEqual(current.text.utf8.count, saved.utf8.count + 1)
                XCTAssertEqual(current.qualityFlags, AudioPreparationMetadata.spellingRevision)
                XCTAssertTrue(AudioPreparationMetadata.isReviewedWindowedExcerpt(current.qualityFlags))
                let anchor = try XCTUnwrap(store.lineage.anchors(for: hits, storeID: store.storeID)[current.id])
                XCTAssertEqual(anchor.samples, oldAnchor.samples)
                XCTAssertEqual(anchor.recognisedRanges, oldAnchor.recognisedRanges)
                XCTAssertNil(anchor.excerptLink)
                XCTAssertNil(store.lineage.anchors(for: [previous], storeID: store.storeID)[previous.id])
                await assertUnavailable { try await store.read(oldSelection) }
                let replay = await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                    await context.processAllPendingRefinements(maxBatches: 1, recentSince: since)
                }
                XCTAssertEqual(replay.refinedCount, 0)
            }
            if let successor {
                XCTAssertEqual(current.id, previous.id)
                let contextReview = Substring(AudioPreparationMetadata.contextReview)
                XCTAssertFalse(previous.qualityFlags?.split(separator: ",").contains(contextReview) == true)
                XCTAssertTrue(current.qualityFlags?.split(separator: ",").contains(contextReview) == true)
                let nextRow = try await store.queries.getContextEntry(id: successor.id)
                XCTAssertEqual(nextRow, successor)
                let anchors = store.lineage.anchors(for: [current, successor], storeID: store.storeID)
                XCTAssertEqual(anchors[current.id]?.excerptLink, oldAnchor.excerptLink)
                XCTAssertEqual(anchors[successor.id]?.excerptLink?.extendsInputID, oldAnchor.excerptLink?.lastInputID)

                let freshReader = LiveAudioContextReader(database: store.database)
                addTeardownBlock { await freshReader.close() }
                let freshContext = AudioContextualRefinementManager(transcriptionService: contextModel,
                    transcriptionQueries: store.queries, audioWriter: writer, storageRoot: root, mediaReader: mediaReader,
                    automaticReader: { freshReader }, power: { (true, false) })
                let replay = await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                    await freshContext.processAllPendingRefinements(maxBatches: 1, recentSince: since)
                }
                XCTAssertEqual(replay.attemptedCount, 0)
                XCTAssertEqual(replay.failedCount, 0)
                let replayInputs = await contextModel.inputs
                XCTAssertEqual(replayInputs, [expectedPCM])
            }
            let selection = try XCTUnwrap(WindowedExcerptAudioSelection(current))
            let playback = try await store.read(selection)
            XCTAssertEqual(playback, original, "\(scenarioName)")
            XCTAssertEqual(try Data(contentsOf: recording.fileURL), original)
            try await assertSpellingRecordingRows(store, rawID: recording.rawBatchID, passes: accepted ? [1, 3] : [1])
        }
    }

    private func assertSpellingRecordingRows(_ store: Store, rawID: Int64, passes: [Int32]) async throws {
        let db = await store.database.getConnection()
        let connection = try XCTUnwrap(db)
        var statement: OpaquePointer?
        let query = """
            SELECT transcription_pass, source FROM audio_captures
            WHERE audio_path = (SELECT audio_path FROM audio_captures WHERE id = ?1)
               OR batch_audio_path = (SELECT audio_path FROM audio_captures WHERE id = ?1)
            ORDER BY transcription_pass, id
            """
        XCTAssertEqual(sqlite3_prepare_v2(connection, query, -1, &statement, nil), SQLITE_OK)
        let rows = try XCTUnwrap(statement)
        defer { sqlite3_finalize(rows) }
        XCTAssertEqual(sqlite3_bind_int64(rows, 1, rawID), SQLITE_OK)
        var storedPasses: [Int32] = []
        var status = sqlite3_step(rows)
        while status == SQLITE_ROW {
            storedPasses.append(sqlite3_column_int(rows, 0))
            XCTAssertEqual(String(cString: sqlite3_column_text(rows, 1)), AudioSource.microphone.rawValue)
            status = sqlite3_step(rows)
        }
        XCTAssertEqual(status, SQLITE_DONE)
        XCTAssertEqual(storedPasses, passes)
    }

    func testReopenedExcerptCanRecoverAnAdditionWithoutChangingSavedWords() async throws {
        try await reviewExcerpt(evidence: .reopenedAligned, contextual: false, addition: true)
    }

    func testUntimedFirstReadingCannotMoveACorrectionOutsideTheOriginalExcerpt() async throws {
        for evidence in [ExcerptEvidence.aligned, .disjoint, .reopenedAligned, .reopenedDisjoint] {
            for context in [false, true] {
                try await reviewExcerpt(evidence: evidence, contextual: context, firstReading: .repeats)
            }
        }
    }

    func testPunctuationOnTheFullReadingKeepsAvailableWordPositions() async throws {
        for evidence in [ExcerptEvidence.aligned, .disjoint] {
            try await reviewExcerpt(evidence: evidence, contextual: false, firstReading: .punctuation)
        }
    }

    func testContextKeepsTheOriginalLocationAfterSuccessfulQualityReview() async throws {
        for first in [FirstReading.repeats, .disagrees] {
            for location in [ContextLocation.same, .drift, .sliver, .disjoint] {
                try await reviewExcerpt(evidence: .aligned, contextual: true, addition: true,
                                        firstReading: first, afterAddition: location)
            }
        }
    }

    func testFullReadingCanFinishTheSentenceWithoutLosingTheOriginalLocation() async throws {
        for evidence in [ExcerptEvidence.aligned, .disjoint, .reopenedAligned] {
            try await reviewExcerpt(evidence: evidence, contextual: false, firstReading: .extended)
        }
    }

    func testSameUntimedWordingNeedsNoFurtherModelWork() async throws {
        try await reviewExcerpt(evidence: .aligned, contextual: false, firstReading: .repeats, unchanged: true)
    }

    func testAdjacentSentencesKeepWordEvidenceAtSharedFractionalSampleBoundaries() async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        addTeardownBlock { try await store.close() }
        let draft = "the approved delivery for tomorrow"
        let item = try await store.write(source: .microphone, frequency: 440, draft: draft,
                                        liveFragments: [(0..<19_200, draft)], frameCount: 48_000)
        let path = item.receipt.relativePath
        let registered = try await store.markers.audioManifest(relativePath: path)
        let manifest = try XCTUnwrap(registered)
        func record(_ text: String, _ start: Double, _ end: Double) -> AudioTranscriptionQueries.TranscriptionBatchRecord {
            let base = item.receipt.startTimestamp
            return (nil, text, base.addingTimeInterval(start), base.addingTimeInterval(end), .microphone, 0.97,
                    [.init(word: text, start: start, end: end, confidence: 0.97)], path, 2, path,
                    "transcribed", "en", "raw", nil)
        }
        let saved = "One. Two."
        func hasPositions(_ ids: [Int64], _ text: String) -> Bool {
            store.lineage.readingWindows(ids: ids, pass: 2, manifest: manifest, saved: text) != nil
        }
        store.lineage.savedSentences([41, 42], [record("One.", 1.2, 2.01), record("Two.", 2.01, 2.8)])
        XCTAssertTrue(hasPositions([41, 42], saved))
        XCTAssertFalse(hasPositions([42, 41], saved))
        XCTAssertFalse(hasPositions([41, 42], "One. Three."))
        store.lineage.savedSentences([43, 44], [record("One.", 1.2, 2.01), record("Two.", 2.009, 2.8)])
        XCTAssertFalse(hasPositions([41, 42], saved))
        XCTAssertFalse(hasPositions([43, 44], saved))
    }

    private enum FirstReading { case disagrees, repeats, punctuation, extended }
    private enum ContextLocation { case same, drift, sliver, disjoint }

    private enum ExcerptEvidence {
        case aligned, disjoint, reopenedAligned, reopenedDisjoint
        var reopened: Bool { self == .reopenedAligned || self == .reopenedDisjoint }
        var disjointWindow: Bool { self == .disjoint || self == .reopenedDisjoint }
    }

    private func reviewExcerpt(evidence: ExcerptEvidence, contextual: Bool, addition: Bool = false,
                               firstReading: FirstReading = .disagrees, afterAddition: ContextLocation? = nil,
                               unchanged: Bool = false) async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let initialStore = try await Store(root)
        addTeardownBlock { try await initialStore.close() }

        let saved = "We left the velvet jacket inside the cupboard."
        let candidate: String
        if unchanged { candidate = saved }
        else if firstReading == .extended { candidate = "we left the yellow jacket inside the cupboard upstairs." }
        else if addition { candidate = "We left the velvet jacket inside the cupboard upstairs." }
        else { candidate = "We left the yellow jacket inside the cupboard." }
        let rejected = "We never left the velvet jacket inside the cupboard."
        let shouldPromote = !unchanged && (evidence == .aligned || addition)
        let scenario = "\(evidence), context=\(contextual), addition=\(addition), first=\(firstReading), location=\(String(describing: afterAddition))"
        // Every unchanged word fits its own incoming window in both cases.
        // "yellow" is timed to 3.10–3.38 s. Only the saved word's enclosing
        // 1.2-second window moves, from 2.70–3.90 s to 1.20–2.40 s.
        let changedWindow: Range<Int64> = evidence.disjointWindow ? 19_200..<38_400 : 43_200..<62_400
        let fragments: [(samples: Range<Int64>, text: String)] = [
            (0..<19_200, "We left the"), (changedWindow, "velvet"), (62_400..<81_600, "jacket inside the cupboard.")
        ]
        let timing = [0.22..<0.38, 0.44..<0.63, 0.69..<0.83, 3.10..<3.38,
                      3.98..<4.17, 4.22..<4.43, 4.48..<4.62, 4.68..<4.98] +
            (addition || firstReading == .extended ? [5.02..<5.17] : [])
        let item = try await initialStore.write(source: .microphone, frequency: 440, draft: saved,
                                                liveFragments: fragments, frameCount: 83_200)
        let recording = item.receipt
        let registered = try await initialStore.markers.audioManifest(relativePath: recording.relativePath)
        let manifest = try XCTUnwrap(registered)
        let original = try Data(contentsOf: recording.fileURL)
        let expectedPCM = try ExactAudioDecoder.decode(aac: original, expectedFrames: recording.frameCount)
        let expectedWindows = fragments.flatMap { fragment in
            Array(repeating: fragment.samples, count: fragment.text.split(separator: " ").count)
        }
        XCTAssertEqual(initialStore.queries.excerptWindows(rowID: recording.rawBatchID, manifest: manifest,
                                                            saved: saved), expectedWindows)

        let writer = AudioSegmentWriter(storageRoot: root)
        let privacy = AudioPrivacyOutput()
        let completed = expectation(description: "The first full reading kept the live excerpt for review")
        let firstText: String
        switch firstReading {
        case .disagrees: firstText = rejected
        case .repeats: firstText = saved
        case .punctuation: firstText = String(saved.dropLast())
        case .extended: firstText = "we left the velvet jacket inside the cupboard upstairs."
        }
        let first = QualityFixtureModel(text: firstText, architecture: .small) {}
        let manager = AudioProcessingManager(transcriptionService: first, transcriptionQueries: initialStore.queries,
            audioWriter: writer, governor: LimitedQualityPermits(released: completed))
        await manager.setWindowedQualityReader(.init(privacyPermit: { try privacy.permit() }) { batch in
            try await WindowedExcerptAudio.readQuality(batch, storeID: initialStore.storeID, queries: initialStore.queries,
                                                       markers: initialStore.markers, media: initialStore.media)
        })
        await manager.setStandaloneExcerptReviewAvailability { _ in .ready }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let worker = Task { await manager.startProcessing(audioStream: input.stream) }
        await fulfillment(of: [completed], timeout: 5)
        input.continuation.finish()
        await worker.value

        let before = try await initialStore.queries.getContextEntry(id: recording.rawBatchID)
        if firstReading != .disagrees {
            XCTAssertNil(before)
            let words = try await initialStore.queries.searchTranscriptions(query: "cupboard")
            XCTAssertEqual(words.map(\.text), [firstText])
            XCTAssertEqual(words.first?.batchAudioPath, recording.relativePath)
            XCTAssertEqual(words.first?.transcriptionPass, 1)
            XCTAssertTrue(words.first?.qualityFlags?.contains(AudioPreparationMetadata.untimedLiveOrigin) == true)
            XCTAssertNotEqual(words.first?.id, recording.rawBatchID)
        } else {
            XCTAssertEqual(before?.text, saved)
            XCTAssertEqual(before?.transcriptStatus, "needs_review")
            XCTAssertEqual(before?.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        }
        let firstInputs = await first.inputs
        XCTAssertEqual(firstInputs, [expectedPCM])

        let store: Store
        if evidence.reopened {
            try await initialStore.close()
            let reopened = try await Store(root)
            addTeardownBlock { try await reopened.close() }
            store = reopened
            let restoredManifest = try await store.markers.audioManifest(relativePath: recording.relativePath)
            let restored = try await store.queries.getContextEntry(id: recording.rawBatchID)
            XCTAssertEqual(restoredManifest, manifest)
            XCTAssertEqual(restored, before)
            if firstReading != .disagrees {
                let words = try await store.queries.searchTranscriptions(query: "cupboard")
                XCTAssertEqual(words.map(\.text), [firstText])
                XCTAssertTrue(words.first?.qualityFlags?.contains(AudioPreparationMetadata.untimedLiveOrigin) == true)
            }
            XCTAssertNil(store.queries.excerptWindows(rowID: recording.rawBatchID,
                                                       manifest: try XCTUnwrap(restoredManifest), saved: saved))
        } else {
            store = initialStore
        }
        let liveReader = LiveAudioContextReader(database: store.database)
        addTeardownBlock { await liveReader.close() }
        let mediaReader = AudioRefinementMediaReader(privacyPermit: { try privacy.permit() }) { path, source in
            guard let manifest = try await store.markers.audioManifest(relativePath: path),
                  manifest.source == source else { throw MarkerAudioMediaError.invalidMedia }
            return (manifest, try await store.media.verifiedBytes(for: manifest))
        }
        let since = recording.startTimestamp.addingTimeInterval(-1)
        let rejectingQuality = contextual && afterAddition == nil
        // A confident single sentence does not need a third pass. Provide a
        // real reason to revisit the first sentence while the well-supported
        // additional word in the second still qualifies for promotion.
        let uncertainSentence = "We left the velvet jacket."
        let continuation = "Inside the cupboard upstairs."
        let secondText = afterAddition != nil ? "\(uncertainSentence) \(continuation)" : (rejectingQuality ? rejected : candidate)
        let qualityModel = QualityFixtureModel(text: secondText, response: unchanged ? .untimed : .timed,
            architecture: .largeV3Turbo, timing: rejectingQuality ? nil : timing,
            uncertainPrefix: afterAddition == nil ? 0 : 5) {}
        let quality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: store.queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: { liveReader })
        let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
        let qualityInputs = await qualityModel.inputs
        XCTAssertEqual(qualityInputs, [expectedPCM])
        XCTAssertEqual(second.attemptedCount, 1)
        XCTAssertEqual(second.failedCount, 0)
        XCTAssertEqual(second.refinedCount, !rejectingQuality && shouldPromote ? 1 : 0, scenario)
        XCTAssertEqual(second.keptCount, rejectingQuality || !shouldPromote ? 1 : 0, scenario)

        var expectedText = shouldPromote ? candidate : (firstReading == .disagrees ? saved : firstText)
        var expectedPass = shouldPromote ? (contextual ? 3 : 2) : 1
        if contextual {
            let keptRows = try await store.queries.searchTranscriptions(query: "cupboard")
            XCTAssertEqual(keptRows.count, 1)
            let kept = keptRows.first
            if rejectingQuality {
                XCTAssertEqual(kept?.text, saved)
                XCTAssertTrue(kept?.qualityFlags?.contains(AudioPreparationMetadata.contextRequested) == true)
            } else {
                XCTAssertEqual(kept?.text, continuation)
                XCTAssertEqual(kept?.transcriptionPass, 2)
                let uncertain = try await store.queries.searchTranscriptions(query: "velvet")
                XCTAssertEqual(uncertain.map(\.text), [uncertainSentence])
                XCTAssertLessThan(try XCTUnwrap(uncertain.first?.confidence), 0.70)
            }
            let neighbour = "The shipping committee has finished its quarterly agenda."
            let neighbourStart = recording.startTimestamp.addingTimeInterval(-10)
            let neighbourPCM = (0..<16_000).map { Int16(6_000 * sin(Double($0) * 0.17)) }.withUnsafeBytes { Data($0) }
            let neighbouringAudio = try await writer.writeFullBatch(audioData: neighbourPCM, timestamp: neighbourStart,
                                                                    source: recording.source)
            _ = try await store.queries.insertTranscription(sessionID: nil, text: neighbour, startTime: neighbourStart,
                endTime: neighbourStart.addingTimeInterval(1), source: recording.source, confidence: nil, words: [],
                audioPath: neighbouringAudio.filePath, batchAudioPath: neighbouringAudio.filePath)
            var contextualTiming = timing
            var contextualText = candidate
            if let afterAddition {
                contextualText = candidate.replacingOccurrences(of: "velvet", with: "yellow")
                switch afterAddition {
                case .same: expectedText = contextualText
                case .drift:
                    contextualTiming[3] = 3.09..<3.39
                    expectedText = contextualText
                case .sliver, .disjoint:
                    contextualTiming[3] = afterAddition == .sliver ? 3.37..<3.65 : 1.36..<1.58
                    expectedPass = 2
                    expectedText = continuation
                }
            }
            let contextModel = QualityFixtureModel(text: contextualText, response: .timed, architecture: .largeV3Turbo,
                                                   timing: contextualTiming, expectedPrompt: neighbour) {}
            let context = AudioContextualRefinementManager(transcriptionService: contextModel,
                transcriptionQueries: store.queries, audioWriter: writer, storageRoot: root, mediaReader: mediaReader,
                automaticReader: { liveReader }, power: { (true, false) })
            let permit = BackgroundProcessingPermit(threadCount: 1)
            let third = await BackgroundProcessingContext.$permit.withValue(permit) {
                await context.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            }
            let contextInputs = await contextModel.inputs
            XCTAssertEqual(contextInputs, [expectedPCM])
            XCTAssertEqual(third.attemptedCount, 1)
            XCTAssertEqual(third.failedCount, 0)
            XCTAssertEqual(third.refinedCount, expectedPass == 3 ? 1 : 0, scenario)
            XCTAssertEqual(third.keptCount, expectedPass == 3 ? 0 : 1, scenario)
        }

        let hits = try await store.queries.searchTranscriptions(query: "cupboard")
        XCTAssertEqual(hits.map(\.text), [expectedText], scenario)
        XCTAssertEqual(hits.map(\.transcriptionPass), [expectedPass], scenario)
        XCTAssertEqual(hits.map(\.audioPath), [recording.relativePath])
        if unchanged {
            let flags = try XCTUnwrap(hits.first?.qualityFlags)
            XCTAssertTrue(flags.contains(AudioPreparationMetadata.wordReview))
            XCTAssertFalse(flags.contains(AudioPreparationMetadata.contextRequested))
        }
        if evidence.reopened && addition {
            let row = try XCTUnwrap(hits.first)
            XCTAssertEqual(row.startTime.timeIntervalSince(recording.startTimestamp), 0, accuracy: 0.001)
            XCTAssertEqual(row.endTime.timeIntervalSince(recording.endTimestamp), 0, accuracy: 0.001)
        }
        let newWord = try await store.queries.searchTranscriptions(query: addition ? "upstairs" : "yellow")
        let savedWord = try await store.queries.searchTranscriptions(query: "velvet")
        XCTAssertEqual(newWord, shouldPromote ? hits : [])
        if afterAddition != nil && expectedPass == 2 {
            XCTAssertEqual(savedWord.map(\.text), [uncertainSentence])
            XCTAssertEqual(savedWord.map(\.audioPath), [recording.relativePath])
            XCTAssertEqual(savedWord.map(\.transcriptionPass), [2])
            let wrong = try await store.queries.searchTranscriptions(query: "yellow")
            XCTAssertTrue(wrong.isEmpty)
        } else {
            XCTAssertEqual(savedWord, expectedText.contains("velvet") ? hits : [])
        }
        let retained = try await store.queries.getRetainedFirstPassEntry(id: recording.rawBatchID)
        if firstReading == .disagrees { XCTAssertEqual(retained?.text, saved) }
        XCTAssertEqual(try Data(contentsOf: recording.fileURL), original)
    }

    private func rejectedFirstPass(text: String, availability: StandaloneExcerptReviewAvailability,
                                   expectedStatus: String, architecture: WhisperModelArchitecture? = nil,
                                   replaceAtCommit: Bool = false) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        let recording = try await store.write(source: .microphone, frequency: 440, draft: Self.deliveryDraft,
            liveFragments: [(0..<32_000, Self.deliveryDraft)])
        let original = try Data(contentsOf: recording.receipt.fileURL)
        let expectedPCM = try ExactAudioDecoder.decode(aac: original, expectedFrames: 32_000)
        if replaceAtCommit {
            await store.queries.setPendingTransactionWillCommitForTesting {
                do { try original.write(to: recording.receipt.fileURL, options: .atomic) }
                catch { XCTFail("The fixture audio replacement failed: \(error)") }
            }
        }

        let model = await runFirstPass(in: store, text: text, architecture: architecture, availability: availability)

        let retainedRow = try await store.queries.getContextEntry(id: recording.selection.rowID)
        let retained = try XCTUnwrap(retainedRow)
        XCTAssertEqual(retained.transcriptStatus, expectedStatus, "Reviewer availability: \(availability)")
        XCTAssertEqual(retained.text, Self.deliveryDraft)
        XCTAssertEqual(retained.audioPath, recording.receipt.relativePath)
        XCTAssertEqual(retained.source, recording.receipt.source)
        XCTAssertEqual(retained.transcriptionPass, 1)
        XCTAssertNil(retained.batchAudioPath)
        let reviewed = expectedStatus == "needs_review"
        XCTAssertEqual(retained.qualityFlags, reviewed ? AudioPreparationMetadata.reviewedWindowedExcerpt
                                                       : AudioPreparationMetadata.windowedExcerpt)
        XCTAssertEqual(try Data(contentsOf: recording.receipt.fileURL), original)
        let calls = await model.inputs
        XCTAssertEqual(calls, [expectedPCM])
        let pending = try await store.queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, reviewed ? 0 : 1)
        let reader = LiveAudioContextReader(database: store.database)
        let quality = try await reader.selectAutomaticRefinement(inputPass: 1,
            scope: .newestSince(recording.receipt.startTimestamp.addingTimeInterval(-1)),
            cursor: nil, excluding: [], requireNearbyContext: false)
        await reader.close()
        if reviewed {
            guard case .candidate(let candidate) = quality else {
                return XCTFail("The retained excerpt did not reach independent quality review from \(availability)")
            }
            XCTAssertEqual(candidate.path, recording.receipt.relativePath)
            let initialHits = try await store.queries.searchTranscriptions(query: "tomorrow")
            XCTAssertEqual(initialHits.map(\.id), [retained.id])
            XCTAssertEqual(initialHits.map(\.text), [Self.deliveryDraft])
            let selection = try XCTUnwrap(WindowedExcerptAudioSelection(retained))
            let retainedAudio = try await store.read(selection)
            XCTAssertEqual(retainedAudio, original)
            let mediaReader = store.registeredReviewReader()
            // A prior success is no guarantee that a later model load will work.
            // A failed turn must leave this row eligible for a fresh reviewer.
            for failure in [true, false] {
                let sentence = "Please check the approved delivery for tomorrow morning."
                let reviewer = QualityFixtureModel(text: sentence, response: failure ? .failed : .timed,
                                                   architecture: .largeV3Turbo) {}
                let review = AudioRefinementManager(transcriptionService: reviewer,
                    transcriptionQueries: store.queries, audioWriter: AudioSegmentWriter(storageRoot: root),
                    storageRoot: root, mediaReader: mediaReader)
                let stats = await review.processAllPendingRefinements(maxBatches: 1,
                    recentSince: recording.receipt.startTimestamp.addingTimeInterval(-1))
                XCTAssertEqual(stats.attemptedCount, 1)
                XCTAssertEqual(stats.failedCount, failure ? 1 : 0)
                XCTAssertEqual(stats.refinedCount, failure ? 0 : 1)
                let received = await reviewer.inputs
                XCTAssertEqual(received, [expectedPCM])
                let hits = try await store.queries.searchTranscriptions(query: "delivery")
                XCTAssertEqual(hits.map(\.text), [failure ? retained.text : sentence])
                XCTAssertEqual(hits.map(\.transcriptionPass), [failure ? 1 : 2])
                XCTAssertEqual(hits.map(\.audioPath), [recording.receipt.relativePath])
                let draft = try await store.queries.getRetainedFirstPassEntry(id: retained.id)
                XCTAssertEqual(draft?.text, retained.text)
                XCTAssertEqual(try Data(contentsOf: recording.receipt.fileURL), original)
            }
            let finalCalls = await model.inputs
            XCTAssertEqual(finalCalls.count, 1)
        } else {
            guard case .exhausted = quality else {
                return XCTFail("The excerpt became reviewable before its ordinary repair finished")
            }
        }
        try await store.close()
    }

    private func runFirstPass(in store: Store, text: String, architecture: WhisperModelArchitecture?,
                              availability: StandaloneExcerptReviewAvailability) async -> QualityFixtureModel {
        let model = QualityFixtureModel(text: text, architecture: architecture) {}
        await runFirstPass(in: store, model: model, availability: availability)
        return model
    }

    private func runFirstPass(in store: Store, model: QualityFixtureModel,
                              availability: StandaloneExcerptReviewAvailability,
                              authority: NativeMutationFence? = nil) async {
        let completed = expectation(description: "The first-pass permit was released")
        let governor = LimitedQualityPermits(released: completed)
        let manager = AudioProcessingManager(transcriptionService: model, transcriptionQueries: store.queries,
            audioWriter: AudioSegmentWriter(storageRoot: store.root), governor: governor)
        await manager.setWindowedQualityReader(store.registeredQualityReader())
        await manager.setStandaloneExcerptReviewAccess { _ in (availability, authority) }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let worker = Task { await manager.startProcessing(audioStream: input.stream) }
        await fulfillment(of: [completed], timeout: 5)
        input.continuation.finish()
        await worker.value
    }

    func testUnreadableOldestExcerptLetsTheNextVerifiedRecordingThrough() async throws {
        for route in Route.allCases {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let seed = try await Store(root)
            let first = try await seed.write(source: .microphone, frequency: 440)
            let second = try await seed.write(source: .system, frequency: 880)
            try await seed.media.registerAuthoredBatch(first.receipt)
            try await seed.media.registerAuthoredBatch(second.receipt)
            let different = try Data(contentsOf: second.receipt.fileURL)
            let expected = try ExactAudioDecoder.decode(aac: different, expectedFrames: 32_000)
            try await seed.close()
            try different.write(to: first.receipt.fileURL, options: .atomic)

            let store = try await Store(root)
            let reader = store.registeredQualityReader()
            let writer = AudioSegmentWriter(storageRoot: root)
            let model = QualityFixtureModel {}
            let oldest = try await store.queries.getFreshPendingBatch()
            XCTAssertEqual(oldest?.id, first.selection.rowID)
            switch route {
            case .manual:
                let owner = AudioBackfillManager(transcriptionService: model, transcriptionQueries: store.queries,
                    audioWriter: writer, storageRoot: root, windowedQualityReader: reader)
                let unavailable = await owner.processAllPendingBatches(maxBatches: 1)
                let recovered = await owner.processAllPendingBatches(maxBatches: 1)
                XCTAssertEqual(unavailable.failedCount, 1)
                XCTAssertEqual(recovered.processedCount, 1)
            case .automatic:
                let attemptedBoth = expectation(description: "Both originals checked before a five-second retry")
                attemptedBoth.expectedFulfillmentCount = 2
                let governor = LimitedQualityPermits(released: attemptedBoth, limit: 2)
                let owner = AudioProcessingManager(transcriptionService: model, transcriptionQueries: store.queries,
                                                  audioWriter: writer, governor: governor)
                await owner.setWindowedQualityReader(reader)
                let input = AsyncStream<CapturedAudio>.makeStream()
                let task = Task { await owner.startProcessing(audioStream: input.stream) }
                await fulfillment(of: [attemptedBoth], timeout: 4)
                input.continuation.finish()
                await task.value
            }
            let inputs = await model.inputs
            XCTAssertEqual(inputs, [expected])
            let retained = try await store.queries.getContextEntry(id: first.selection.rowID)
            XCTAssertEqual(retained?.text, "the approved delivery for tomorrow")
            XCTAssertEqual(retained?.qualityFlags, AudioPreparationMetadata.windowedExcerpt)
            let completed = try await store.queries.searchTranscriptions(query: "confirm")
            XCTAssertEqual(completed.map(\.batchAudioPath), [second.receipt.relativePath])
            try await store.close()
        }
    }

    func testNewlySavedAudioWakesAnAutomaticWorkerWaitingToRetryAnUnreadableExcerpt() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        let unreadable = try await store.write(source: .microphone, frequency: 440)
        let recording = try ExactAudioDecoder.decode(aac: Data(contentsOf: unreadable.receipt.fileURL), expectedFrames: 32_000)
        try await store.media.registerAuthoredBatch(unreadable.receipt)
        try FileManager.default.removeItem(at: unreadable.receipt.fileURL)
        let finished = expectation(description: "The new recording joins before the older row retries")
        finished.expectedFulfillmentCount = 2
        let governor = LimitedQualityPermits(released: finished, limit: 2)
        let owner = AudioProcessingManager(transcriptionService: QualityFixtureModel {}, transcriptionQueries: store.queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: governor, config: .init(maxBufferDuration: 2))
        await owner.setWindowedQualityReader(.init { batch in
            try await WindowedExcerptAudio.readQuality(batch, storeID: store.storeID, queries: store.queries,
                                                       markers: store.markers, media: store.media)
        })
        let input = AsyncStream<CapturedAudio>.makeStream()
        let task = Task { await owner.startProcessing(audioStream: input.stream) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await owner.waitingToRetryMediaForTesting), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let wasWaiting = await owner.waitingToRetryMediaForTesting
        XCTAssertTrue(wasWaiting)
        input.continuation.yield(.init(timestamp: Date().addingTimeInterval(-2), audioData: recording,
                                       duration: 2, source: .microphone))
        await fulfillment(of: [finished], timeout: 3)
        input.continuation.finish()
        await task.value
        let healthy = try await store.queries.searchTranscriptions(query: "confirm")
        XCTAssertEqual(healthy.count, 1)
        XCTAssertNotNil(healthy.first?.batchAudioPath)
        XCTAssertNotEqual(healthy.first?.batchAudioPath, unreadable.receipt.relativePath)
        let retained = try await store.queries.getContextEntry(id: unreadable.selection.rowID)
        XCTAssertEqual(retained?.text, "the approved delivery for tomorrow")
        try await store.close()
    }

    func testConfiguredQualityReaderUsesAColdRegisteredStoreWithoutStartingVoiceMarkers() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = try await Store(root)
        let saved = try await seed.write(source: .system, frequency: 750)
        try await seed.media.registerAuthoredBatch(saved.receipt)
        let expected = try ExactAudioDecoder.decode(aac: Data(contentsOf: saved.receipt.fileURL), expectedFrames: 32_000)
        try await seed.close()
        let services = ServiceContainer(databasePath: root.appendingPathComponent("recordings.db").path,
                                       storageConfig: .init(storageRootPath: root.path))
        await services.setInitializationBoundaryForTesting(remainder: {})
        try await services.initialize()
        let database = await services.database
        let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
        try await adapter.initialize()
        await services.installTranscriptCommandTestAdapter(adapter)
        let before = await services.existingVoiceMarkerStatus()
        XCTAssertNil(before)
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let model = QualityFixtureModel {}
        let backfill = AudioBackfillManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root,
            windowedQualityReader: await services.windowedQualityReader())
        let result = await backfill.processAllPendingBatches(maxBatches: 1)
        XCTAssertEqual(result.processedCount, 1)
        let inputs = await model.inputs
        XCTAssertEqual(inputs.first, expected)
        let after = await services.existingVoiceMarkerStatus()
        XCTAssertNil(after)
        try await services.shutdown()
    }

    #if DEBUG
    private func recoveryServices(_ root: URL) async throws -> ServiceContainer {
        let services = ServiceContainer(databasePath: root.appendingPathComponent("recordings.db").path,
            storageConfig: .init(storageRootPath: root.path))
        await services.setInitializationBoundaryForTesting(remainder: {})
        try await services.initialize()
        let database = await services.database
        let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
        try await adapter.initialize()
        await services.installTranscriptCommandTestAdapter(adapter)
        return services
    }

    func testRegisteredWavePublishesNativeWordsWithoutAnyBacklogPermit() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        let writer = AudioSegmentWriter(storageRoot: root)
        await writer.simulateUnsupportedAACForTesting()
        let never = expectation(description: "Native publication does not need a quality worker")
        never.isInverted = true
        let permits = LimitedQualityPermits(released: never, limit: 0)
        let capture = AudioProcessingManager(transcriptionService: MockTranscriptionService(),
            transcriptionQueries: store.queries, audioWriter: writer, governor: permits,
            config: .init(maxBufferDuration: 3))
        let installed = await capture.setPersistedBatchRegistration { try await store.media.register($0) }
        XCTAssertTrue(installed)
        let privacy = AudioPrivacyOutput()
        await capture.setWindowedQualityReader(.init(privacyPermit: { try privacy.permit() }) { row in
            guard let manifest = try await store.markers.audioManifest(relativePath: row.audioPath),
                  try await store.queries.pendingRecoveryMediaMatches(row, manifest: manifest)
            else { throw MarkerAudioMediaError.invalidMedia }
            return (manifest, try await store.media.verifiedBytes(for: manifest))
        })
        let lane = NativeMutationFence()
        let usesNative = await capture.setNativeFirstPassProvider { batch in
            NativeFirstPassText(batch: batch, text: "Listening without a worker.").admitted(by: lane)
        }
        XCTAssertTrue(usesNative)
        let samples = (0..<48_000).map { Int16(truncatingIfNeeded: $0 * 591) }
        let packet = CapturedAudio(timestamp: store.origin, audioData: samples.withUnsafeBytes { Data($0) },
            duration: 3, source: .microphone, sampleIdentity: .init(recordingGeneration: store.generation,
                continuityID: store.continuity, startSample: 0, sampleCount: 48_000, sampleRate: 16_000,
                approximateOrigin: store.origin))
        let input = AsyncStream<CapturedAudio>.makeStream()
        let work = Task { await capture.startProcessing(audioStream: input.stream) }
        input.continuation.yield(packet)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if (try? await store.queries.getOldestRepairBatch()) != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        input.continuation.finish()
        await work.value
        await fulfillment(of: [never], timeout: 0.02)
        let saved = try await store.queries.searchTranscriptions(query: "Listening")
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.transcriptStatus, "needs_repair")
        let repair = try await store.queries.getOldestRepairBatch()
        XCTAssertTrue(repair?.requiresVerifiedRecoveryPCM == true)
        let batch = try XCTUnwrap(repair)
        let file = root.appendingPathComponent(batch.audioPath)
        let original = try Data(contentsOf: file)
        let row = try XCTUnwrap(saved.first)
        let wave = try await RecoveryAudioPlayback.read(row, root: root, database: store.database, markers: store.markers,
            media: store.media, privacy: NativeMutationFence())
        XCTAssertEqual(Data(wave.dropFirst(44)), packet.audioData)
        var wrong = original
        wrong[wrong.endIndex - 2] ^= 0x20
        try wrong.write(to: file, options: .atomic)
        do {
            _ = try await RecoveryAudioPlayback.read(row, root: root, database: store.database, markers: store.markers,
                media: store.media, privacy: NativeMutationFence())
            XCTFail("A correctly shaped WAVE with different samples must not play")
        } catch {}

        // Reproduce an older clockless registration with only the independent
        // context-store receipt. The production reader must still find it.
        let handle = await store.database.getConnection()
        try PipelineSQL.execute(try XCTUnwrap(handle), "DELETE FROM retrace_recovery_review_sources")
        try await store.close()
        let services = try await recoveryServices(root)
        let database = await services.database
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let pending = try await queries.getOldestRepairBatch()
        let old = try XCTUnwrap(pending)
        XCTAssertFalse(old.requiresVerifiedRecoveryPCM)
        let reader = await services.windowedQualityReader()
        let verify = try await reader.shouldVerify(old)
        XCTAssertTrue(verify)
        for route in Route.allCases {
            let rejected = QualityFixtureModel {}
            await tryRecoveryFirstPass(route, root: root, queries: queries, reader: reader, model: rejected)
            let observed = await rejected.inputs
            XCTAssertTrue(observed.isEmpty)
            let remains = try await queries.getOldestRepairBatch()
            XCTAssertEqual(remains?.id, old.id)
        }
        try original.write(to: file, options: .atomic)
        let verified = try await reader.decode(old, at: file)
        XCTAssertEqual(verified.audio.data, packet.audioData)
        XCTAssertTrue(verified.media.isCurrent())
        try await services.shutdown()
    }

    func testHeldLocalWordingApprovalAndUndoPreserveTheVerifiedRecoveryRecording() async throws {
        let completeReading = "On Thursday the Courier counted 12 green folders before returning to the railway station."
        let completeTiming = completeReading.split(separator: " ").indices.map { index in
            let start = Double(index) * 0.35
            return start..<(start + 0.2)
        }
        try await verifyHeldLocalWording(
            fragments: [(0..<32_000, "On Thursday the Cure accounted 12"),
                        (32_000..<64_000, "green folders before returning to the"),
                        (64_000..<96_000, "railway. station.")],
            smallReading: "The folders were green.",
            turbo: QualityFixtureModel(text: completeReading, response: .timed, architecture: .largeV3Turbo,
                timing: completeTiming, weakWordIndex: 3) {},
            proposed: completeReading, savedWord: "accounted", proposedWord: "Courier")

        let differentlySegmentedReading = "They changed course at first. They moved the small carbon across the quiet room."
        let partialTiming = differentlySegmentedReading.split(separator: " ").indices.map { index in
            let start = Double(index) * 0.375
            return start..<(start + 0.25)
        }
        // Only the opening is missing a timestamp. The entire final sentence fits in the 4.25-second window.
        try await verifyHeldLocalWording(
            fragments: [(0..<28_000, "A different start..."),
                        (28_000..<96_000, "They moved the small carton across the quiet room.")],
            smallReading: differentlySegmentedReading,
            turbo: QualityFixtureModel(text: differentlySegmentedReading, response: .timed, architecture: .largeV3Turbo,
                timing: partialTiming, untimedWordIndex: 1, timedWordConfidence: 0.99) {},
            proposed: "A different start... They moved the small carbon across the quiet room.",
            savedWord: "carton", proposedWord: "carbon")
    }

    private func verifyHeldLocalWording(fragments: [(samples: Range<Int64>, text: String)], smallReading: String,
                                        turbo: QualityFixtureModel, proposed: String,
                                        savedWord: String, proposedWord: String) async throws {
        let root = try temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let services = try await recoveryServices(root)
        addTeardownBlock { try await services.shutdown() }
        let coordinator = AppCoordinator(services: services)
        let database = await services.database
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection), conversationLineage: services.conversationLineage)
        let markers = try await services.timelineMarkers()
        let media = try await services.registeredAudioReader()

        let (draft, pcm) = try await makeLocalWordingRecording(services: services, queries: queries, media: media,
            root: root, fragments: fragments, smallReading: smallReading, savedWord: savedWord)
        let path = try XCTUnwrap(draft.audioPath)
        XCTAssertTrue(AudioRecoveryPath.isRecording(path))
        let registration = try await markers.audioManifest(relativePath: path, recordMetrics: false)
        let manifest = try XCTUnwrap(registration)
        let originalBytes = try Data(contentsOf: root.appendingPathComponent(path))
        let beforeReview = try await coordinator.localWordingReview(for: draft)
        XCTAssertNil(beforeReview)
        let beforeRefinementSearch = try await queries.searchTranscriptions(query: proposedWord)
        XCTAssertTrue(beforeRefinementSearch.isEmpty)

        let privacy = services.audioPrivacyOutput
        let refinementMedia = AudioRefinementMediaReader(agreement: privacy.readingAgreement,
            privacyPermit: { try privacy.permit() }) { path, source in
                guard let manifest = try await markers.audioManifest(relativePath: path, recordMetrics: false),
                      try await queries.recoveryReviewMediaMatches(manifest) else { throw MarkerAudioMediaError.invalidMedia }
                let bytes = try await ServiceContainer.verifiedReviewBytes(for: manifest, source: source, reader: media)
                return (manifest, bytes)
            }
        let refinement = AudioRefinementManager(transcriptionService: turbo, transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root, mediaReader: refinementMedia,
            automaticReader: { try await services.getAutomaticRefinementSelectionReader() })
        let stats = await refinement.processAllPendingRefinements(maxBatches: 1,
            recentSince: draft.startTime.addingTimeInterval(-1))
        XCTAssertEqual(stats.attemptedCount, 1)
        XCTAssertEqual(stats.keptCount, 1)
        XCTAssertEqual(stats.refinedCount, 0)
        let input = await turbo.inputs
        XCTAssertEqual(input, [pcm])

        let visible = try await queries.getContextEntry(id: draft.id)
        let original = try XCTUnwrap(visible)
        XCTAssertEqual(original.text, draft.text)
        XCTAssertEqual(original.transcriptionPass, 1)
        let heldSearch = try await queries.searchTranscriptions(query: proposedWord)
        XCTAssertTrue(heldSearch.isEmpty)
        XCTAssertTrue(LocalWordingReviewService.eligible(original))
        let expectedWindows = fragments.flatMap { fragment in
            Array(repeating: fragment.samples, count: fragment.text.split(whereSeparator: \.isWhitespace).count)
        }
        XCTAssertEqual(queries.excerptWindows(rowID: original.id, manifest: manifest, saved: original.text), expectedWindows)
        let proposal = try privacy.readingAgreement.proposals.lookup(rowID: original.id, start: original.startTime,
            saved: original.text, manifest: manifest, privacy: privacy.permit())
        XCTAssertEqual(proposal?.proposed, proposed)
        let verifiedRawAnchor = try await queries.localWordingAnchor(original, manifest: manifest)
        XCTAssertNotNil(verifiedRawAnchor)
        let comparison = try await coordinator.localWordingReview(for: original)
        let held = try XCTUnwrap(comparison)
        XCTAssertEqual(held.recording, original)
        XCTAssertEqual(held.original, original.text)
        XCTAssertEqual(held.proposed, proposed)
        XCTAssertFalse(held.isConfirmed)
        let forged = AudioTranscription(id: original.id, sessionID: nil, text: proposed,
            startTime: original.startTime, endTime: original.endTime, source: original.source, confidence: nil,
            createdAt: original.createdAt, audioPath: path, transcriptStatus: original.transcriptStatus,
            qualityFlags: original.qualityFlags)
        do {
            _ = try await coordinator.localWordingReview(for: forged)
            XCTFail("A fabricated recording snapshot cannot disclose the held wording")
        } catch MarkerAudioMediaError.unavailable {}
        let originalSelection = try XCTUnwrap(WindowedExcerptAudioSelection(held.recording))
        let heldPlayback = try await coordinator.verifiedWindowedExcerptAudio(originalSelection)
        XCTAssertEqual(heldPlayback, originalBytes)
        XCTAssertEqual(try AudioFileDecoder.decodeRecoveryPCM(heldPlayback, expectedFrames: manifest.frameCount).data, pcm)

        let commits = OSAllocatedUnfairLock(initialState: [Bool]())
        let observer = NotificationCenter.default.addObserver(forName: .retraceAudioTextCommitted, object: nil, queue: nil) { _ in
            commits.withLock { $0.append(Thread.isMainThread) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let fabricated = LocalWordingReview(id: held.id, recording: original, original: original.text,
            proposed: "Fabricated wording", isConfirmed: false, current: { true })
        let editor = NativeMutationFence()
        do {
            _ = try await coordinator.changeLocalWording(fabricated, editorFence: editor)
            XCTFail("Display fields cannot authorise a local wording write")
        } catch is CancellationError {}
        XCTAssertTrue(commits.withLock { $0.isEmpty })

        let approval = try await coordinator.changeLocalWording(held, editorFence: editor)
        let confirmed = try XCTUnwrap(approval)
        XCTAssertTrue(confirmed.isConfirmed)
        XCTAssertEqual(confirmed.original, original.text)
        XCTAssertEqual(confirmed.proposed, proposed)
        XCTAssertTrue(confirmed.recording.text.utf8.elementsEqual(proposed.utf8))
        XCTAssertEqual(confirmed.recording.audioPath, path)
        let approvedSearch = try await queries.searchTranscriptions(query: proposedWord)
        XCTAssertEqual(approvedSearch.map(\.id), [confirmed.recording.id])
        let (approvedStore, approvedAnchors) = try await coordinator.conversationAudioSources(for: [confirmed.recording])
        XCTAssertEqual(approvedStore, manifest.nativeStoreID)
        XCTAssertEqual(approvedAnchors[confirmed.recording.id]?.samples, 0..<manifest.frameCount)
        XCTAssertEqual(approvedAnchors[confirmed.recording.id]?.recognisedRanges, [])
        let approvedSelection = try XCTUnwrap(WindowedExcerptAudioSelection(confirmed.recording))
        let approvedPlayback = try await coordinator.verifiedWindowedExcerptAudio(approvedSelection)
        XCTAssertEqual(approvedPlayback, originalBytes)
        XCTAssertFalse(held.isCurrent)
        do {
            _ = try await coordinator.localWordingReview(for: original)
            XCTFail("An out-of-date recording selection cannot disclose wording")
        } catch MarkerAudioMediaError.unavailable {}
        do {
            _ = try await coordinator.changeLocalWording(held, editorFence: editor)
            XCTFail("A consumed comparison cannot approve twice")
        } catch is CancellationError {}
        XCTAssertEqual(commits.withLock { $0 }, [true])

        XCTAssertTrue(confirmed.isCurrent, "Stale reads of the original must not invalidate Undo")
        let undone = try await coordinator.changeLocalWording(confirmed, editorFence: editor)
        XCTAssertNil(undone)
        XCTAssertFalse(confirmed.isCurrent)
        do {
            _ = try await coordinator.changeLocalWording(confirmed, editorFence: editor)
            XCTFail("A consumed comparison cannot undo twice")
        } catch is CancellationError {}
        XCTAssertEqual(commits.withLock { $0 }, [true, true])
        let restored = try await queries.getContextEntry(id: original.id)
        let removed = try await queries.getContextEntry(id: confirmed.recording.id)
        XCTAssertEqual(restored, original)
        XCTAssertNil(removed)
        let restoredSearch = try await queries.searchTranscriptions(query: savedWord)
        let undoneSearch = try await queries.searchTranscriptions(query: proposedWord)
        XCTAssertEqual(restoredSearch.map(\.id), [original.id])
        XCTAssertTrue(undoneSearch.isEmpty)
        let restoredPlayback = try await coordinator.verifiedWindowedExcerptAudio(originalSelection)
        XCTAssertEqual(restoredPlayback, originalBytes)
        let previousOffer = try await coordinator.localWordingReview(for: original)
        XCTAssertNil(previousOffer)
    }

    private func makeLocalWordingRecording(services: ServiceContainer, queries: AudioTranscriptionQueries,
                                           media: MarkerAudioMediaService, root: URL,
                                           fragments: [(samples: Range<Int64>, text: String)], smallReading: String,
                                           savedWord: String) async throws -> (AudioTranscription, Data) {
        let database = await services.database
        let storeID = try await database.activityStoreID()
        let writer = AudioSegmentWriter(storageRoot: root)
        await writer.simulateUnsupportedAACForTesting()
        let released = expectation(description: "The local first-pass worker kept the original words")
        let governor = LimitedQualityPermits(released: released)
        let capture = AudioProcessingManager(transcriptionService: MockTranscriptionService(), transcriptionQueries: queries,
            audioWriter: writer, governor: governor, config: .init(maxBufferDuration: 6))
        let installed = await capture.setPersistedBatchRegistration { receipt in
            let manifest = try await media.register(receipt)
            if !receipt.sourceMappingIncomplete {
                services.conversationLineage.register(manifest, rawID: receipt.rawBatchID)
            }
            return manifest
        }
        XCTAssertTrue(installed)

        let preview = WindowedRecordingExcerpts(storeID: storeID)
        let windowsInstalled = await capture.setWindowedExcerptProvider { preview.take(for: $0, originalPCM: $1) }
        XCTAssertTrue(windowsInstalled)
        let origin = Date().addingTimeInterval(-10)
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 96_000, sampleRate: 16_000, approximateOrigin: origin)
        let samples = (0..<96_000).map { Int16(truncatingIfNeeded: $0 * 591) }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let lane = NativeMutationFence()
        for (bounds, fragment) in fragments {
            let bytes = Int(bounds.lowerBound) * 2..<Int(bounds.upperBound) * 2
            let complete = try XCTUnwrap(preview.submit(identity: identity, samples: bounds, pcm: Data(pcm[bytes]),
                source: .microphone, lane: lane, output: nil))
            complete(.init(source: identity, startSample: bounds.lowerBound, endSample: bounds.upperBound,
                text: fragment, tokens: [], isFinal: false))
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        input.continuation.yield(CapturedAudio(timestamp: origin, audioData: pcm, duration: 6, source: .microphone,
                                               sampleIdentity: identity))
        input.continuation.finish()
        await capture.startProcessing(audioStream: input.stream)

        // Start the quality worker after capture has joined the saved draft. An idle queue
        // can legitimately acquire and release the single test permit before any audio arrives.
        let queued = try await queries.getOldestUntranscribedBatch()
        let pending = try XCTUnwrap(queued)
        let savedText = fragments.map(\.text).joined(separator: " ")
        XCTAssertEqual(pending.windowedExcerpt?.text, savedText)
        let small = QualityFixtureModel(text: smallReading, architecture: .small) {}
        let processing = AudioProcessingManager(transcriptionService: small, transcriptionQueries: queries,
            audioWriter: writer, governor: governor)
        await processing.setWindowedQualityReader(services.windowedQualityReader())
        await processing.setStandaloneExcerptReviewAvailability { _ in .ready }
        let idle = AsyncStream<CapturedAudio>.makeStream()
        let worker = Task { await processing.startProcessing(audioStream: idle.stream) }
        await fulfillment(of: [released], timeout: 5)
        idle.continuation.finish()
        await worker.value

        let checkedPCM = await small.inputs
        XCTAssertEqual(checkedPCM, [pcm])
        let saved = try await queries.searchTranscriptions(query: savedWord)
        let draft = try XCTUnwrap(saved.first)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(draft.text, savedText)
        XCTAssertEqual(draft.transcriptStatus, "needs_review")
        XCTAssertEqual(draft.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        return (draft, pcm)
    }

    func testManualAndAutomaticFirstPassVerifyALACPrivacySurvivorAndSavePlayableSentence() async throws {
        for route in Route.allCases {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let seed = try await Store(root)
            let fixture = try await ConfirmedAudioBoundaryTests.makeRecoveryQualitySurvivor(root: root, database: seed.database)
            try await seed.close()

            let services = try await recoveryServices(root)
            let database = await services.database
            let connection = await database.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let reader = await services.windowedQualityReader()
            let manifest = fixture.manifest
            let selected = try await queries.getOldestUntranscribedBatch()
            let pending = try XCTUnwrap(selected)
            XCTAssertEqual(pending.audioPath, manifest.relativePath)
            XCTAssertEqual(pending.audioSize, 0)
            XCTAssertTrue(pending.requiresVerifiedRecoveryMedia)
            XCTAssertNil(pending.windowedExcerpt)

            let file = root.appendingPathComponent(manifest.relativePath)
            var substitute = fixture.bytes
            XCTAssertEqual(substitute.subdata(in: 4..<8), Data("ftyp".utf8))
            // Change only the container's minor version. The altered file remains
            // a correctly shaped ALAC, with the same size, frames and PCM.
            substitute[15] ^= 1
            XCTAssertEqual(substitute.count, fixture.bytes.count)
            XCTAssertNotEqual(MarkerAudioMediaService.hash(substitute), manifest.sha256)
            XCTAssertEqual(try AudioFileDecoder.decodeVerifiedALAC(substitute, expectedFrames: manifest.frameCount).data,
                           fixture.pcm)
            try substitute.write(to: file, options: .atomic)
            let rejected = QualityFixtureModel {}
            await tryRecoveryFirstPass(route, root: root, queries: queries, reader: reader, model: rejected)
            let rejectedInputs = await rejected.inputs
            XCTAssertTrue(rejectedInputs.isEmpty)
            let retained = try await queries.getContextEntry(id: pending.id)
            XCTAssertEqual(retained?.transcriptStatus, "pending")
            XCTAssertEqual(retained?.text, "")

            try fixture.bytes.write(to: file, options: .atomic)
            let timings = (0..<7).map { index in
                let start = 0.5 + Double(index) * 0.125
                return start..<(start + 0.125)
            }
            // Automatic preview requests text only. The manual reader
            // requests timed words and should seek inside the same file.
            let accepted = QualityFixtureModel(response: route == .manual ? .timed : .untimed, timing: timings) {}
            await tryRecoveryFirstPass(route, root: root, queries: queries, reader: reader, model: accepted)
            let acceptedInputs = await accepted.inputs
            XCTAssertEqual(acceptedInputs.first, fixture.pcm)
            XCTAssertEqual(acceptedInputs.first?.count, Int(manifest.frameCount) * 2)
            let raw = try await queries.getContextEntry(id: pending.id)
            XCTAssertNil(raw)
            let records = try await queries.getContextBatchEntries(batchAudioPath: manifest.relativePath)
            XCTAssertEqual(records.count, 1)
            let sentence = try XCTUnwrap(records.first)
            XCTAssertEqual(sentence.text, "We confirm the approved delivery for tomorrow.")
            XCTAssertEqual(sentence.source, .microphone)
            XCTAssertEqual(sentence.transcriptionPass, 1)

            let span = try await database.privacyPlaybackSpan(rowID: sentence.id, path: manifest.relativePath)
            let playback = try XCTUnwrap(span)
            XCTAssertEqual(playback.path, manifest.relativePath)
            XCTAssertEqual(playback.digest, manifest.sha256)
            XCTAssertEqual(playback.frames, 48_000)
            XCTAssertEqual(playback.playbackFrames, route == .manual ? 8_000..<22_000 : 0..<48_000)
            let asset = AVURLAsset(url: file)
            let (playable, duration) = try await asset.load(.isPlayable, .duration)
            XCTAssertTrue(playable)
            XCTAssertEqual(duration.seconds, 3, accuracy: 0.001)
            XCTAssertLessThanOrEqual(Double(playback.playbackFrames.upperBound) / 16_000, duration.seconds)
            let markers = try await services.timelineMarkers()
            let media = try await services.registeredAudioReader()
            let fence = NativeMutationFence()
            let wave = try await RecoveryAudioPlayback.read(sentence, root: root, database: database, markers: markers,
                media: media, privacy: fence)
            try substitute.write(to: file, options: .atomic)
            do {
                _ = try await RecoveryAudioPlayback.read(sentence, root: root, database: database, markers: markers,
                    media: media, privacy: fence)
                XCTFail("A replaced file cannot be used for another playback")
            } catch {}
            var expected24 = Data()
            for i in playback.playbackFrames {
                expected24.append(0)
                expected24.append(fixture.pcm[Int(i) * 2])
                expected24.append(fixture.pcm[Int(i) * 2 + 1])
            }
            XCTAssertEqual(wave.prefix(4), Data("RIFF".utf8))
            XCTAssertEqual(wave[34], 24)
            XCTAssertEqual(Data(wave.dropFirst(44)), expected24)
            try fixture.bytes.write(to: file, options: .atomic)
            fence.invalidate()
            do {
                _ = try await RecoveryAudioPlayback.read(sentence, root: root, database: database, markers: markers,
                    media: media, privacy: fence)
                XCTFail("Access cannot resume after revocation")
            } catch {}
            try await services.shutdown()
        }
    }

    func testAACPrivacySurvivorTranscribesOnlyKeptSamplesAfterReopen() async throws {
        for route in Route.allCases {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let seed = try await Store(root)
            let fixture = try await ConfirmedAudioBoundaryTests.makeRecoveryQualitySurvivor(root: root, database: seed.database, aac: true)
            if route == .automatic {
                let prior = await seed.database.getConnection()
                try PipelineSQL.execute(try XCTUnwrap(prior),
                    "DELETE FROM retrace_recovery_review_sources WHERE path=?", [.text(fixture.manifest.relativePath)])
            }
            try await seed.close()

            let services = try await recoveryServices(root)
            let database = await services.database
            let storeID = try await database.activityStoreID()
            let connection = await database.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            if route == .automatic {
                let unindexed = try await queries.getOldestUntranscribedBatch()
                XCTAssertNil(unindexed)
                let page = try await database.recoveryReviewReconciliationPage()
                let candidate = try XCTUnwrap(page.candidates.first)
                let markers = try await services.timelineMarkers()
                let saved = try await markers.audioManifest(relativePath: candidate.path)
                let registered = try XCTUnwrap(saved)
                let reconciled = try await database.reconcileRecoveryReviewSource(candidate, manifest: registered,
                    originalManifest: nil, privacyFence: NativeMutationFence())
                XCTAssertTrue(reconciled)
            }
            let selected = try await queries.getOldestUntranscribedBatch()
            let pending = try XCTUnwrap(selected)
            let row = try await queries.getContextEntry(id: pending.id)
            let savedPending = try XCTUnwrap(row)
            let admission = try await queries.selectedPendingRecording(savedPending, storeID: storeID)
            XCTAssertEqual(admission?.id, pending.id)
            XCTAssertEqual(pending.audioPath, fixture.manifest.relativePath)
            XCTAssertTrue(pending.requiresVerifiedRecoveryMedia)
            XCTAssertFalse(fixture.manifest.hasRecoveryPCMOrigin)
            let unverified = try await queries.updatePendingRawBatchOutcome(pending, text: "Erasedfixturetoken",
                transcriptStatus: "transcribed", detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
            XCTAssertFalse(unverified)
            let removedBefore = try await queries.searchTranscriptions(query: "Erasedfixturetoken")
            XCTAssertTrue(removedBefore.isEmpty)

            let reader = await services.windowedQualityReader()
            let file = root.appendingPathComponent(pending.audioPath)
            var substitute = fixture.bytes
            substitute[15] ^= 1
            try substitute.write(to: file, options: .atomic)
            let rejected = QualityFixtureModel {}
            await tryRecoveryFirstPass(route, root: root, queries: queries, reader: reader, model: rejected)
            let rejectedInputs = await rejected.inputs
            XCTAssertTrue(rejectedInputs.isEmpty)
            try fixture.bytes.write(to: file, options: .atomic)

            let accepted = QualityFixtureModel(response: route == .manual ? .timed : .untimed) {}
            if route == .manual {
                let manager = AudioBackfillManager(transcriptionService: accepted, transcriptionQueries: queries,
                    audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root, windowedQualityReader: reader)
                let result = await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                    await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                        await manager.processSelectedRecording(savedPending, storeID: storeID)
                    }
                }
                XCTAssertEqual(result, .saved)
            } else {
                await tryRecoveryFirstPass(route, root: root, queries: queries, reader: reader, model: accepted)
            }
            let inputs = await accepted.inputs
            XCTAssertEqual(inputs.first, fixture.pcm)
            XCTAssertEqual(inputs.first?.count, Int(fixture.manifest.frameCount) * 2)
            let results = try await queries.getContextBatchEntries(batchAudioPath: pending.audioPath)
            XCTAssertEqual(results.map(\.text), ["We confirm the approved delivery for tomorrow."])
            let sentence = try XCTUnwrap(results.first)
            let playback = try await database.privacyPlaybackSpan(rowID: sentence.id, path: pending.audioPath)
            XCTAssertEqual(playback?.digest, fixture.manifest.sha256)
            XCTAssertEqual(playback?.frames, fixture.manifest.frameCount)
            XCTAssertFalse(CompanionTranscriptSnapshot.permitsContextReference(sentence))
            XCTAssertThrowsError(try CompanionTranscriptSnapshot.firstPassReferences(for: [sentence], nativeStoreID: storeID))
            let removedAfter = try await queries.searchTranscriptions(query: "Erasedfixturetoken")
            XCTAssertTrue(removedAfter.isEmpty)
            try await services.shutdown()
        }
    }

    private func tryRecoveryFirstPass(_ route: Route, root: URL, queries: AudioTranscriptionQueries,
                                      reader: WindowedExcerptQualityReader, model: QualityFixtureModel) async {
        let writer = AudioSegmentWriter(storageRoot: root)
        if route == .manual {
            let manager = AudioBackfillManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, windowedQualityReader: reader)
            _ = await manager.processAllPendingBatches(maxBatches: 1)
        } else {
            let released = expectation(description: "One automatic recovery first-pass attempt completes")
            let governor = LimitedQualityPermits(released: released)
            let manager = AudioProcessingManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, governor: governor)
            await manager.setWindowedQualityReader(reader)
            let input = AsyncStream<CapturedAudio>.makeStream()
            let task = Task { await manager.startProcessing(audioStream: input.stream) }
            await fulfillment(of: [released], timeout: 5)
            input.continuation.finish()
            await task.value
        }
    }
    #endif

    private func quality(_ route: Route, change: Change, raw: Bool = false) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await Store(root)
        let picked = try await original.write(source: .microphone, frequency: 440)
        let other = try await original.write(source: .microphone, frequency: 880)
        try await original.media.registerAuthoredBatch(picked.receipt)
        if raw {
            try await original.queries.updateBatchOutcome(id: picked.selection.rowID, text: "", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
        }
        _ = try await original.queries.deleteTranscription(id: other.selection.rowID)
        let before = try Data(contentsOf: picked.receipt.fileURL)
        let different = try Data(contentsOf: other.receipt.fileURL)
        XCTAssertEqual(before.count, different.count)
        let expected = try ExactAudioDecoder.decode(aac: before, expectedFrames: 32_000)
        XCTAssertNotEqual(expected, try ExactAudioDecoder.decode(aac: different, expectedFrames: 32_000))
        try await original.close()
        let store = try await Store(root)
        let reader = store.registeredQualityReader()
        if change == .beforeRead { try different.write(to: picked.receipt.fileURL, options: .atomic) }
        let started = change == .beforeRead ? nil : expectation(description: "First verified model input")
        let gate = QualityFixtureGate()
        let model = QualityFixtureModel(text: change == .blankAtCommit ? "" : "We confirm the approved delivery for tomorrow.") {
            guard let started else { return }
            started.fulfill()
            await gate.wait()
        }
        let completed = expectation(description: "One bounded quality attempt completed")
        let holdID = UUID()
        let governor = LimitedQualityPermits(released: completed)
        let automatic = AudioProcessingManager(transcriptionService: model, transcriptionQueries: store.queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: governor)
        await automatic.setWindowedQualityReader(reader)
        let input = AsyncStream<CapturedAudio>.makeStream()
        var stopping: Task<Void, Never>?
        let task = Task {
            if route == .automatic {
                await automatic.startProcessing(audioStream: input.stream)
            } else {
                let manual = AudioBackfillManager(transcriptionService: model, transcriptionQueries: store.queries,
                    audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root, windowedQualityReader: reader)
                _ = await manual.processAllPendingBatches(maxBatches: 1)
                completed.fulfill()
            }
        }
        if let started {
            await fulfillment(of: [started], timeout: 5)
            switch change {
            case .duringInference: try different.write(to: picked.receipt.fileURL, options: .atomic)
            case .atCommit, .blankAtCommit:
                await store.queries.setPendingTransactionWillCommitForTesting {
                    do { try different.write(to: picked.receipt.fileURL, options: .atomic) }
                    catch { XCTFail("The authored replacement failed: \(error)") }
                }
            case .deletion: _ = try await store.queries.deleteTranscription(id: picked.selection.rowID)
            case .hold: _ = try await store.database.holdFiveMinutesOfAudio(id: holdID, clickedAt: picked.receipt.endTimestamp)
            case .stop:
                if route == .manual { task.cancel() }
                else {
                    stopping = Task { await automatic.stopProcessing() }
                    let deadline = ContinuousClock.now + .seconds(2)
                    while !(await governor.activeIsCancelled), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let cancelled = await governor.activeIsCancelled
                    XCTAssertTrue(cancelled, "Stopping the normal owner must revoke the running permit")
                }
            case .none, .beforeRead: break
            }
            await gate.release()
        }
        await fulfillment(of: [completed], timeout: 5)
        input.continuation.finish()
        await task.value
        await stopping?.value
        let inputs = await model.inputs
        if change == .beforeRead { XCTAssertTrue(inputs.isEmpty) }
        else { XCTAssertEqual(inputs.first, expected) }
        let current = try await store.queries.getContextEntry(id: picked.selection.rowID)
        let full = try await store.queries.searchTranscriptions(query: "confirm")
        switch change {
        case .none: XCTAssertNil(current); XCTAssertEqual(full.count, 1)
        case .deletion: XCTAssertNil(current); XCTAssertTrue(full.isEmpty)
        case .hold:
            XCTAssertNil(current); XCTAssertTrue(full.isEmpty)
            _ = try await store.database.cancelAudioPrivacyHold(id: holdID)
            let restored = try await store.queries.getContextEntry(id: picked.selection.rowID)
            let publishedWhileHeld = try await store.queries.searchTranscriptions(query: "confirm")
            XCTAssertEqual(restored?.text, raw ? "" : Self.deliveryDraft)
            XCTAssertTrue(publishedWhileHeld.isEmpty)
        default:
            XCTAssertEqual(current?.text, raw ? "" : Self.deliveryDraft)
            XCTAssertEqual(current?.transcriptStatus, "pending")
            XCTAssertEqual(current?.qualityFlags, raw ? nil : AudioPreparationMetadata.windowedExcerpt)
            XCTAssertTrue(full.isEmpty)
        }
        try await store.close()
    }

    func testRestartReadsEachNamedOriginalAndRejectsAReplacementOfEqualDuration() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await Store(root)
        let microphone = try await first.write(source: .microphone, frequency: 360)
        let macAudio = try await first.write(source: .system, frequency: 810)
        try await first.media.registerAuthoredBatch(microphone.receipt)
        try await first.media.registerAuthoredBatch(macAudio.receipt)
        let micBytes = try Data(contentsOf: microphone.receipt.fileURL)
        let macBytes = try Data(contentsOf: macAudio.receipt.fileURL)
        XCTAssertNotEqual(micBytes, macBytes)
        try await first.close()

        let reopened = try await Store(root)
        let selected = try await reopened.read(microphone.selection)
        let remote = try await reopened.read(macAudio.selection)
        XCTAssertEqual(selected, micBytes)
        XCTAssertEqual(remote, macBytes)
        try await reopened.queries.updateBatchOutcome(id: macAudio.selection.rowID, text: "the approved delivery for tomorrow",
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        await assertUnavailable { try await reopened.read(macAudio.selection) }
        let reviewedRow = try await reopened.queries.getContextEntry(id: macAudio.selection.rowID)
        let reviewed = try XCTUnwrap(reviewedRow.flatMap(WindowedExcerptAudioSelection.init))
        let reviewedBytes = try await reopened.read(reviewed)
        XCTAssertEqual(reviewedBytes, macBytes)
        try macBytes.write(to: microphone.receipt.fileURL, options: .atomic)
        XCTAssertEqual(try ExactAudioDecoder.decode(aac: selected, expectedFrames: 32_000),
                       try ExactAudioDecoder.decode(aac: micBytes, expectedFrames: 32_000))
        let wrong = try ExactAudioDecoder.decode(aac: macBytes, expectedFrames: 32_000)
        XCTAssertNotEqual(try ExactAudioDecoder.decode(aac: selected, expectedFrames: 32_000), wrong)
        await assertUnavailable { try await reopened.read(microphone.selection) }
        try await reopened.close()
    }

    func testMissingNamedManifestWrongSourceAndChangedSelectionFailClosed() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Store(root)
        // Both batches have identical sample clocks and ranges. Only the second is registered.
        let missing = try await store.write(source: .microphone, frequency: 550)
        let neighbour = try await store.write(source: .microphone, frequency: 750)
        try await store.media.registerAuthoredBatch(neighbour.receipt)
        await assertUnavailable { try await store.read(missing.selection) }

        let wrongTrack = try await store.write(source: .system, rowSource: .microphone, frequency: 640)
        try await store.media.registerAuthoredBatch(wrongTrack.receipt)
        await assertUnavailable { try await store.read(wrongTrack.selection) }
        await assertUnavailable { try await store.read(neighbour.selection, storeID: UUID()) }
        try await store.queries.updateBatchOutcome(id: neighbour.selection.rowID, text: "Full quality revision",
            transcriptStatus: "transcribed", detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
        await assertUnavailable { try await store.read(neighbour.selection) }
        try await store.close()
    }

    private func assertUnavailable(_ read: () async throws -> Data, file: StaticString = #filePath,
                                   line: UInt = #line) async {
        do { _ = try await read(); XCTFail("Unverified recording opened", file: file, line: line) }
        catch { XCTAssertNotNil(error as? MarkerAudioMediaError, file: file, line: line) }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return root
    }

    private struct Store {
        let root: URL
        let database: DatabaseManager
        let queries: AudioTranscriptionQueries
        let lineage = ConversationAudioLineage()
        let storeID: UUID
        let markers: TimelineMarkerService
        let media: MarkerAudioMediaService
        let generation = UUID(), continuity = UUID()
        let origin: Date

        init(_ root: URL, origin: Date = Date().addingTimeInterval(-10)) async throws {
            self.root = root
            self.origin = origin
            database = DatabaseManager(databasePath: root.appendingPathComponent("recordings.db").path)
            try await database.initialize()
            let connection = await database.getConnection()
            queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection), conversationLineage: lineage)
            let id = try await database.activityStoreID()
            storeID = id
            markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { id })
            media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { id })
        }

        func write(source: AudioSource, rowSource: AudioSource? = nil, frequency: Double = 440,
                   draft: String = "the approved delivery for tomorrow",
                   liveFragments: [(samples: Range<Int64>, text: String)]? = nil, frameCount: Int64 = 32_000,
                   startSample: Int64 = 0, preview: WindowedRecordingExcerpts? = nil,
                   lane: NativeMutationFence = NativeMutationFence(), fixturePCM: Data? = nil,
                   expectsManifest: Bool = false) async throws
            -> (selection: WindowedExcerptAudioSelection, receipt: PersistedAudioBatchReceipt) {
            let sampleRange = startSample..<(startSample + frameCount)
            let start = origin.addingTimeInterval(Double(startSample) / 16_000)
            let pcm: Data
            if let fixturePCM {
                XCTAssertEqual(fixturePCM.count, Int(frameCount) * MemoryLayout<Int16>.size)
                pcm = fixturePCM
            } else {
                let samples: [Int16] = sampleRange.map { Int16(8_000 * sin(Double($0) * 2 * .pi * frequency / 16_000)) }
                pcm = samples.withUnsafeBytes { Data($0) }
            }
            let encoded = try await AudioSegmentWriter(storageRoot: root).writeRecording(
                audioData: pcm, sampleRate: 16_000, channels: 1, timestamp: start, source: source,
                requiresAACRegistration: expectsManifest, makeIntent: nil)
            let url = root.appendingPathComponent(encoded.filePath)
            var bytes = try Data(contentsOf: url)
            if encoded.filePath.hasSuffix(".m4a") {
                // Equalise short AACs so a substituted tone cannot be
                // rejected just because the file size changed.
                let padding = max(8, 65_536 - bytes.count)
                var boxSize = UInt32(padding).bigEndian
                withUnsafeBytes(of: &boxSize) { bytes.append(contentsOf: $0) }
                bytes.append(contentsOf: "free".utf8)
                bytes.append(Data(count: padding - 8))
                try bytes.write(to: url, options: .atomic)
            } else {
                // Recovery WAV files already have equal lengths. Appending
                // an M4A box would corrupt their exact PCM header and count.
                XCTAssertTrue(AudioRecoveryPath.isRecording(encoded.filePath))
                XCTAssertEqual(try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: frameCount), pcm)
            }
            let end = start.addingTimeInterval(Double(frameCount) / 16_000)
            let id = try await queries.insertRawBatch(startTime: start, endTime: end, source: rowSource ?? source,
                audioPath: encoded.filePath, audioSize: Int64(bytes.count))
            let receipt = PersistedAudioBatchReceipt(rawBatchID: id, relativePath: encoded.filePath,
                fileURL: url, fileSize: Int64(bytes.count),
                frameCount: frameCount, sampleRate: 16_000, channels: 1, source: source,
                startTimestamp: start, endTimestamp: end, sourceRanges: [
                    .init(source: .init(recordingGeneration: generation, continuityID: continuity, startSample: startSample,
                        sampleCount: frameCount, sampleRate: 16_000, approximateOrigin: origin), batchStartSample: 0)])
            if let liveFragments {
                let manifest = try await media.registerAuthoredBatch(receipt)
                lineage.register(manifest, rawID: id)
                let pending = try await queries.selectPendingAudio(.reservedFirstPass(id: id, excluding: []))
                let row = try XCTUnwrap(pending)
                let proof = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: encoded.filePath,
                    encodedSHA256: manifest.sha256, frameCount: frameCount, source: source, sampleRate: 16_000,
                    channels: 1, ranges: manifest.sourceRanges, mappingIncomplete: false))
                let output = source == .system ? NativeMutationFence() : nil
                let excerpt: WindowedRecordingExcerpt
                if liveFragments.isEmpty {
                    excerpt = try XCTUnwrap(WindowedRecordingExcerpt(storeID: storeID, recording: proof,
                        text: draft, expiresAt: Date().addingTimeInterval(60), lane: lane, output: output))
                } else {
                    let ledger = preview ?? WindowedRecordingExcerpts(storeID: storeID)
                    let identity = proof.range.source
                    for fragment in liveFragments {
                        let bytes = Int(fragment.samples.lowerBound * 2)..<Int(fragment.samples.upperBound * 2)
                        let absolute = (startSample + fragment.samples.lowerBound)..<(startSample + fragment.samples.upperBound)
                        let complete = try XCTUnwrap(ledger.submit(identity: identity, samples: absolute,
                            pcm: Data(pcm[bytes]), source: source, lane: lane, output: output))
                        complete(.init(source: identity, startSample: absolute.lowerBound,
                            endSample: absolute.upperBound, text: fragment.text, tokens: [], isFinal: false))
                    }
                    excerpt = try XCTUnwrap(ledger.take(for: proof, originalPCM: pcm))
                    XCTAssertEqual(excerpt.text, draft)
                }
                let published = try await queries.publishWindowedExcerpt(excerpt, for: row,
                    registeredMedia: manifest, mediaIsCurrent: { true })
                XCTAssertTrue(published)
            } else {
                try await queries.updateBatchOutcome(id: id, text: draft, transcriptStatus: "pending",
                    detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
            }
            let current = try await queries.getContextEntry(id: id)
            let selected = try XCTUnwrap(current.flatMap(WindowedExcerptAudioSelection.init))
            return (selected, receipt)
        }

        func read(_ selection: WindowedExcerptAudioSelection, storeID: UUID? = nil) async throws -> Data {
            try await WindowedExcerptAudio.read(selection, storeID: storeID ?? self.storeID,
                queries: queries, markers: markers, media: media)
        }

        func rawRecording(start: Int64, lowEnergy: Bool = false, register: Bool = true,
                          expectsManifest: Bool = false) async throws -> AudioTranscription {
            let picked = try await write(source: .microphone, startSample: start, expectsManifest: expectsManifest)
            if register { try await media.registerAuthoredBatch(picked.receipt) }
            try await queries.updateBatchOutcome(id: picked.selection.rowID, text: "", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: lowEnergy ? AudioPreparationMetadata.lowEnergyPending : nil)
            let entry = try await queries.getContextEntry(id: picked.selection.rowID)
            return try XCTUnwrap(entry)
        }

        func manualReader(_ model: QualityFixtureModel) -> AudioBackfillManager {
            AudioBackfillManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root,
                windowedQualityReader: registeredQualityReader())
        }

        // These workers use the provisional transcript's exact media and also
        // need a current privacy permit when the recording is recovery PCM.
        func registeredQualityReader() -> WindowedExcerptQualityReader {
            let privacy = AudioPrivacyOutput()
            let checkedMedia = checkedReader(privacy)
            return WindowedExcerptQualityReader(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }, registeredOriginal: { path in
                    try await markers.audioManifest(relativePath: path, recordMetrics: false) != nil
                }) { batch in
                try await WindowedExcerptAudio.readRegistered(batch, storeID: storeID, queries: queries,
                    markers: markers, media: checkedMedia)
            }
        }

        func registeredReviewReader() -> AudioRefinementMediaReader {
            let privacy = AudioPrivacyOutput()
            let checkedMedia = checkedReader(privacy)
            return AudioRefinementMediaReader(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { path, source in
                guard let manifest = try await markers.audioManifest(relativePath: path, recordMetrics: false),
                      manifest.source == source else { throw MarkerAudioMediaError.invalidMedia }
                let bytes = try await checkedMedia.verifiedBytes(for: manifest, recordMetrics: false)
                if manifest.hasRecoveryPCMOrigin {
                    guard try await queries.recoveryReviewMediaMatches(manifest) else {
                        throw MarkerAudioMediaError.invalidMedia
                    }
                }
                return (manifest, bytes)
            }
        }

        private func checkedReader(_ privacy: AudioPrivacyOutput) -> MarkerAudioMediaService {
            MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID },
                output: privacy, check: { try await database.requireAudioPrivacyAccess(to: $0) })
        }

        // Exercise the normal cache registrations without encoding 180 unrelated recordings.
        func fillRecentTrackWindows(agreement: ExcerptReadingAgreement, fence: NativeMutationFence,
                                    after rawID: Int64, digest: String) throws {
            let systemContinuity = UUID()
            let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 16_000, channels: 1))
            let frameCount: Int64 = 240_000
            let windows = Array(repeating: Int64(0)..<frameCount, count: 7)
            let reading = DetailedTranscriptionResult(text: "The worker packed the green jackets carefully",
                words: [], language: "en", whisperArchitecture: .small)
            for offset in 1...90 {
                let start = origin.addingTimeInterval(Double(offset * 10))
                for source in [AudioSource.microphone, .system] {
                    let id = rawID + Int64(offset * 2) - (source == .microphone ? 1 : 0)
                    let identity = LiveAudioSampleIdentity(recordingGeneration: generation,
                        continuityID: source == .microphone ? continuity : systemContinuity,
                        startSample: Int64(offset * 160_000), sampleCount: frameCount,
                        sampleRate: 16_000, approximateOrigin: origin)
                    let silent = source == .system && offset.isMultiple(of: 10)
                    let manifest = AudioMediaManifest(nativeStoreID: storeID, source: source,
                        relativePath: "audio/later_\(id).m4a", sha256: digest, frameCount: frameCount,
                        sourceRanges: [.init(source: identity, batchStartSample: 0)],
                        originalZeroCoverage: silent ? .init(track: source, samples: identity, originalFormat: format) : nil)
                    lineage.register(manifest, rawID: id)
                    if !silent {
                        let media = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: manifest, privacyFence: fence,
                            isCurrent: { true })
                        agreement.remember(media: media, start: start, saved: "The worker packed the green blankets carefully",
                            windows: windows, reading: reading)
                    }
                }
            }
        }

        func close() async throws {
            try await markers.close()
            try await database.close()
        }
    }
}

private final class AgreementCommitProbe {
    let didRevoke = OSAllocatedUnfairLock(initialState: false)
    private let agreement: ExcerptReadingAgreement

    init(_ agreement: ExcerptReadingAgreement) {
        self.agreement = agreement
    }

    func install(on db: OpaquePointer) throws {
        // Leave production connection observers in place. SQLite invokes this only
        // for a real pass-two insert, before the writer's final freshness check.
        let context = Unmanaged.passRetained(self).toOpaque()
        guard sqlite3_create_function_v2(db, "revoke_excerpt_agreement", 0, SQLITE_UTF8, context,
            { context, _, _ in
                guard let context, let stored = sqlite3_user_data(context) else { return }
                let probe = Unmanaged<AgreementCommitProbe>.fromOpaque(stored).takeUnretainedValue()
                probe.agreement.clear()
                probe.didRevoke.withLock { $0 = true }
                sqlite3_result_null(context)
            }, nil, nil, { context in
                if let context { Unmanaged<AgreementCommitProbe>.fromOpaque(context).release() }
            }) == SQLITE_OK,
            sqlite3_exec(db, """
                CREATE TEMP TRIGGER revoke_excerpt_agreement_after_insert AFTER INSERT ON main.audio_captures
                WHEN NEW.transcription_pass = 2 BEGIN SELECT revoke_excerpt_agreement(); END;
                """, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
    }
}

private actor QualityFixtureGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor QualityFixtureModel: TranscriptionProtocol {
    enum Response { case untimed, timed, failed }
    let response: Response
    let architecture: WhisperModelArchitecture?
    let timing: [Range<Double>]?
    let expectedPrompt: String?
    let uncertainPrefix: Int
    let untimedWordIndex: Int?
    let weakWordIndex: Int?
    let timedWordConfidence: Double
    let expectedWordLevel: Bool
    private var text: String
    let onFirst: @Sendable () async -> Void
    private(set) var inputs: [Data] = []
    init(text: String = "We confirm the approved delivery for tomorrow.", response: Response = .untimed,
         architecture: WhisperModelArchitecture? = nil, timing: [Range<Double>]? = nil, expectedPrompt: String? = nil,
         uncertainPrefix: Int = 0, untimedWordIndex: Int? = nil, weakWordIndex: Int? = nil,
         timedWordConfidence: Double = 0.97, expectedWordLevel: Bool = true,
         onFirst: @escaping @Sendable () async -> Void) {
        self.response = response
        self.architecture = architecture
        self.timing = timing
        self.expectedPrompt = expectedPrompt
        self.uncertainPrefix = uncertainPrefix
        self.untimedWordIndex = untimedWordIndex
        self.weakWordIndex = weakWordIndex
        self.timedWordConfidence = timedWordConfidence
        self.expectedWordLevel = expectedWordLevel
        self.text = text
        self.onFirst = onFirst
    }
    func initialize() {}
    func cleanup() {}
    func setText(_ text: String) { self.text = text }
    func transcribe(_ audioData: Data) throws -> TranscriptionResult { throw MarkerAudioMediaError.unavailable }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        inputs.append(pcm)
        if inputs.count == 1 { await onFirst() }
        if response == .failed { throw TranscriptionError.modelLoadFailed("fixture") }
        XCTAssertEqual(initialPrompt, expectedPrompt)
        if response == .timed {
            XCTAssertEqual(wordLevel, expectedWordLevel)
            let tokens = text.split(separator: " ")
            if let timing, timing.count != tokens.count { throw MarkerAudioMediaError.invalidMedia }
            let words: [TranscriptionWord] = tokens.enumerated().compactMap { index, word in
                guard index != untimedWordIndex else { return nil }
                let start = Double(index) * 0.2
                let range = timing?[index] ?? start..<(start + 0.18)
                let confidence = index == weakWordIndex ? 0.88 : (index < uncertainPrefix ? 0.69 : timedWordConfidence)
                return TranscriptionWord(word: String(word), start: range.lowerBound,
                                         end: range.upperBound, confidence: confidence)
            }
            return .init(text: text, words: words, language: "en", duration: Double(pcm.count) / 32_000,
                         wordTimingCoverage: untimedWordIndex == nil ? .complete : .partial,
                         whisperArchitecture: architecture)
        }
        return .init(text: text, words: [], language: "en",
                     duration: Double(pcm.count) / 32_000, whisperArchitecture: architecture)
    }
}

private actor LimitedQualityPermits: BackgroundProcessingProtocol {
    let released: XCTestExpectation
    let limit: Int
    private var granted = 0
    private var permit: BackgroundProcessingPermit?
    init(released: XCTestExpectation, limit: Int = 1) { self.released = released; self.limit = limit }
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        while granted >= limit { try await Task.sleep(for: .milliseconds(5)) }
        try Task.checkCancellation()
        let value = BackgroundProcessingPermit(threadCount: 1)
        granted += 1
        permit = value
        return value
    }
    var activeIsCancelled: Bool { permit?.cancellation.isCancelled == true }
    func release(_ value: BackgroundProcessingPermit) { permit = nil; released.fulfill() }
}
