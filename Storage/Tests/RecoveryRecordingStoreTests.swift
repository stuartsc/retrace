import AudioToolbox
import Foundation
import Shared
import XCTest
@testable import Storage

final class RecoveryRecordingStoreTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let day = "2027/01/15"
    private let pcm = Data([1, 0, 255, 255, 0, 128, 255, 127])

    func testNativeFallbackCreatesPrivateJournalAndResumesSyncedTemporaryFile() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let recording = try await save(with: writer)
        let store = RecoveryRecordingStore(root: root)
        XCTAssertTrue(try store.contains(recording.relativePath))
        let journal = journalURL(root: root, recording: recording)
        XCTAssertEqual(try permissions(journal), 0o600)
        XCTAssertEqual(try permissions(journal.deletingLastPathComponent()), 0o700)
        let metadata = try JSONDecoder().decode(RecoveryRecordingStore.Entry.self, from: Data(contentsOf: journal))
        XCTAssertEqual(metadata.recording, recording)
        XCTAssertEqual(metadata.commitment, recording.commitment)
        let file = root.appendingPathComponent(recording.relativePath)
        let temporary = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent)
        let encoded = try Data(contentsOf: file)

        // Recreate the disk state after the writer synced the exact bytes and
        // before it reached the exclusive publication rename.
        try FileManager.default.moveItem(at: file, to: temporary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let restartedWriter = AudioSegmentWriter(storageRoot: root)
        let page = try await restartedWriter.pendingRecoveryRecordings()
        XCTAssertEqual(page.ready, [recording])
        XCTAssertFalse(page.incomplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        XCTAssertEqual(try Data(contentsOf: file), encoded)
        XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: file).data, pcm)
        XCTAssertEqual(try permissions(file), 0o600)

        try await restartedWriter.finishRecoveryRecording(recording)
        XCTAssertFalse(try store.contains(recording.relativePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let after = try await restartedWriter.pendingRecoveryRecordings()
        XCTAssertTrue(after.ready.isEmpty)
        XCTAssertFalse(after.incomplete)
        XCTAssertEqual(try Data(contentsOf: file), encoded)
    }

    func testMissingChangedHardlinkedAndSymlinkedMediaAreRetainedButNeverReturned() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let valid = try await save(with: writer)
        let missing = try await save(with: writer)
        let changed = try await save(with: writer)
        let hardlinked = try await save(with: writer)
        let symlinked = try await save(with: writer)
        let files = FileManager.default
        try files.removeItem(at: root.appendingPathComponent(missing.relativePath))
        let changedFile = root.appendingPathComponent(changed.relativePath)
        var changedBytes = try Data(contentsOf: changedFile)
        changedBytes[changedBytes.index(before: changedBytes.endIndex)] ^= 1
        try changedBytes.write(to: changedFile)
        let hardlink = root.appendingPathComponent("hardlink.wav")
        try files.linkItem(at: root.appendingPathComponent(hardlinked.relativePath), to: hardlink)
        let link = root.appendingPathComponent(symlinked.relativePath)
        let symlinkTarget = root.appendingPathComponent("symlink-target.wav")
        try files.moveItem(at: link, to: symlinkTarget)
        try files.createSymbolicLink(at: link, withDestinationURL: symlinkTarget)

        let page = try await writer.pendingRecoveryRecordings()
        XCTAssertEqual(page.ready, [valid])
        XCTAssertTrue(page.incomplete)
        for value in [missing, changed, hardlinked, symlinked] {
            XCTAssertTrue(files.fileExists(atPath: journalURL(root: root, recording: value).path))
        }
        XCTAssertEqual(try Data(contentsOf: changedFile), changedBytes)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), symlinkTarget.path)
        XCTAssertEqual(try Data(contentsOf: hardlink), try Data(contentsOf: root.appendingPathComponent(hardlinked.relativePath)))
    }

    func testConflictingPublicAndTemporaryFilesAreBothPreserved() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let recording = try await save(with: writer)
        let file = root.appendingPathComponent(recording.relativePath)
        let temporary = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: temporary)
        let verified = try Data(contentsOf: temporary)
        let conflicting = Data("another writer's file".utf8)
        try conflicting.write(to: file)

        let page = try await writer.pendingRecoveryRecordings()
        XCTAssertTrue(page.ready.isEmpty)
        XCTAssertTrue(page.incomplete)
        XCTAssertEqual(try Data(contentsOf: file), conflicting)
        XCTAssertEqual(try Data(contentsOf: temporary), verified)
        XCTAssertTrue(try RecoveryRecordingStore(root: root).contains(recording.relativePath))
    }

    func testOnlyJournalledRecordingsEnterBoundedPages() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let ordinary = try await writer.recoverUnsupportedAAC(Self.formatRejection, pcm: pcm, sampleRate: 16_000,
            channels: 1, source: .microphone, timestampMs: timestampMs, day: day)
        XCTAssertNil(ordinary.recovery)
        let noJournal = try await writer.pendingRecoveryRecordings()
        XCTAssertTrue(noJournal.ready.isEmpty)
        XCTAssertFalse(noJournal.incomplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("audio/" + RecoveryRecordingStore.directory).path))

        let one = try await save(with: writer)
        let two = try await save(with: writer)
        let three = try await save(with: writer)
        let zero = try await writer.pendingRecoveryRecordings(limit: 0)
        XCTAssertTrue(zero.ready.isEmpty)
        XCTAssertTrue(zero.incomplete)
        let first = try await writer.pendingRecoveryRecordings(limit: 2)
        XCTAssertEqual(first.ready.count, 2)
        XCTAssertTrue(first.incomplete)
        for recording in first.ready { try await writer.finishRecoveryRecording(recording) }
        let next = try await writer.pendingRecoveryRecordings(limit: 2)
        XCTAssertEqual(next.ready.count, 1)
        XCTAssertFalse(next.incomplete)
        XCTAssertEqual(Set((first.ready + next.ready).map(\.id)), Set([one.id, two.id, three.id]))
        XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(ordinary.filePath)).data, pcm)
    }

    func testRecoveryWalkReachesLaterPageWithoutAcknowledgingEarlierEntries() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        var staged: [RecoveryRecording] = []
        for _ in 0..<9 {
            staged.append(try await save(with: writer))
        }

        // All jobs on the first two pages remain valid and unacknowledged.
        // Choose the healthy job by its observed page, independent of readdir order.
        let first = try await writer.nextRecoveryRecordings()
        let second = try await writer.nextRecoveryRecordings()
        let third = try await writer.nextRecoveryRecordings()
        XCTAssertEqual(first.ready.count, 4)
        XCTAssertEqual(second.ready.count, 4)
        XCTAssertEqual(third.ready.count, 1)
        XCTAssertTrue(first.incomplete)
        XCTAssertTrue(second.incomplete)
        let visited = first.ready + second.ready + third.ready
        XCTAssertEqual(Set(visited.map(\.id)), Set(staged.map(\.id)))

        let healthy = try XCTUnwrap(third.ready.first)
        try await writer.finishRecoveryRecording(healthy)
        let store = RecoveryRecordingStore(root: root)
        XCTAssertFalse(try store.contains(healthy.relativePath))
        for blocked in first.ready + second.ready {
            XCTAssertTrue(try store.contains(blocked.relativePath))
        }
        XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(healthy.relativePath)).data, pcm)
    }

    func testJournalBindsTheExactCaptureMetadataAndRejectsUnsafeJournalLinks() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let altered = try await save(with: writer)
        let linked = try await save(with: writer)
        let valid = try await save(with: writer)
        let store = RecoveryRecordingStore(root: root)
        let replacement = RecoveryRecording(id: altered.id, relativePath: altered.relativePath, bytes: altered.bytes,
            start: altered.start, end: altered.end, source: altered.source, frameCount: altered.frameCount,
            sha256: altered.sha256, sourceRanges: altered.sourceRanges, sourceMappingIncomplete: altered.sourceMappingIncomplete,
            privacySampleMap: altered.privacySampleMap, deferForLowEnergy: !altered.deferForLowEnergy)
        XCTAssertTrue(replacement.isValid)
        XCTAssertThrowsError(try store.finish(replacement))
        XCTAssertTrue(try store.contains(altered.relativePath))
        let wrongPath = altered.relativePath.replacingOccurrences(of: day, with: "2027/01/16")
        XCTAssertThrowsError(try store.contains(wrongPath))

        let tampered = RecoveryRecordingStore.Entry(recording: replacement, commitment: altered.commitment)
        let journal = journalURL(root: root, recording: altered)
        try JSONEncoder().encode(tampered).write(to: journal)
        let linkedJournal = journalURL(root: root, recording: linked)
        let target = root.appendingPathComponent("linked-journal")
        try FileManager.default.moveItem(at: linkedJournal, to: target)
        try FileManager.default.createSymbolicLink(at: linkedJournal, withDestinationURL: target)
        let page = try await writer.pendingRecoveryRecordings()
        XCTAssertEqual(page.ready, [valid])
        XCTAssertTrue(page.incomplete)
        XCTAssertThrowsError(try store.contains(altered.relativePath))
        XCTAssertThrowsError(try store.contains(linked.relativePath))
    }

    func testRegisteredAACRetainsExactIdentityAndRestartsFromPrivateStage() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root, compactContainerPadding: true)
        let recording = try await saveAAC(with: writer, zero: true, clockRollback: true)
        let file = root.appendingPathComponent(recording.relativePath)
        let bytes = try Data(contentsOf: file)
        XCTAssertTrue(recording.isValid)
        XCTAssertTrue(recording.isRegisteredAAC)
        XCTAssertFalse(AudioRecoveryPath.isRecording(recording.relativePath))
        XCTAssertEqual(RegisteredAACPath.journalID(recording.relativePath), recording.id)
        XCTAssertLessThan(recording.end, recording.start)
        XCTAssertNotNil(recording.originalZeroCoverage)
        XCTAssertEqual(RecoveryRecordingStore.hash(bytes), recording.sha256)
        XCTAssertEqual(try AudioFileDecoder.decodeOriginalAAC(bytes, expectedFrames: recording.frameCount).data.count,
                       Int(recording.frameCount) * 2)
        XCTAssertEqual(try permissions(file), 0o600)
        XCTAssertEqual(try AudioSegmentWriter.stagedRecoveryRecording(storageRoot: root, relativePath: recording.relativePath), recording)
        let contains = try await writer.hasStagedRecoveryRecording(relativePath: recording.relativePath)
        XCTAssertTrue(contains)

        // Simulate a process stop after the AAC and its receipt were written,
        // when the original still occupied its private directory.
        let staged = try moveToAACStage(file)
        let restart = AudioSegmentWriter(storageRoot: root)
        let page = try await restart.pendingRecoveryRecordings()
        XCTAssertEqual(page.ready, [recording])
        XCTAssertFalse(page.incomplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try await restart.finishRecoveryRecording(recording)
        XCTAssertNil(try AudioSegmentWriter.stagedRecoveryRecording(storageRoot: root, relativePath: recording.relativePath))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testAACReplayRejectsMissingDigestMismatchWrongFramesAndPublicPeer() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let valid = try await saveAAC(with: writer)
        let missing = try await saveAAC(with: writer)
        let changed = try await saveAAC(with: writer)
        let conflict = try await saveAAC(with: writer)
        let incorrect = try await saveAAC(with: writer)
        let files = FileManager.default
        try files.removeItem(at: root.appendingPathComponent(missing.relativePath))
        let changedFile = root.appendingPathComponent(changed.relativePath)
        var changedBytes = try Data(contentsOf: changedFile)
        changedBytes[changedBytes.index(before: changedBytes.endIndex)] ^= 1
        try changedBytes.write(to: changedFile)
        let conflictFile = root.appendingPathComponent(conflict.relativePath)
        let staged = try moveToAACStage(conflictFile)
        let original = try Data(contentsOf: staged)
        let peer = Data("another writer's file".utf8)
        try peer.write(to: conflictFile)
        let conflictingFrames = try AudioFileDecoder.decodeOriginalAAC(original, expectedFrames: conflict.frameCount)
        XCTAssertEqual(conflictingFrames.data.count, Int(conflict.frameCount) * 2)

        // The bytes and digest can match the receipt while the claimed frame
        // count is wrong. A bounded replay must check the native frame count.
        let source = try XCTUnwrap(incorrect.sourceRanges.first?.source)
        let shorterSource = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, startSample: source.startSample,
            sampleCount: source.sampleCount - 1, sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin)
        let wrongFrames = RecoveryRecording(id: incorrect.id, relativePath: incorrect.relativePath,
            bytes: incorrect.bytes, start: incorrect.start, end: incorrect.end, source: incorrect.source,
            frameCount: incorrect.frameCount - 1, sha256: incorrect.sha256, sourceRanges: [.init(source: shorterSource, batchStartSample: 0)],
            sourceMappingIncomplete: false, privacySampleMap: nil, deferForLowEnergy: false)
        let store = RecoveryRecordingStore(root: root)
        try store.finish(incorrect)
        try store.begin(wrongFrames)

        let page = try await writer.pendingRecoveryRecordings(limit: 8)
        XCTAssertEqual(page.ready, [valid])
        XCTAssertTrue(page.incomplete)
        for value in [missing, changed, conflict, wrongFrames] {
            XCTAssertTrue(try store.contains(value.relativePath))
        }
        XCTAssertEqual(try Data(contentsOf: changedFile), changedBytes)
        XCTAssertEqual(try Data(contentsOf: conflictFile), peer)
        XCTAssertEqual(try Data(contentsOf: staged), original)
    }

    func testRegisteredAACPreflightsJournalAndRejectsInvalidIdentityBeforeMediaTouchesDisk() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let journal = root.appendingPathComponent("audio/" + RecoveryRecordingStore.directory)
        let actualStart = start
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        do {
            _ = try await writer.writeRecording(audioData: Data(count: 8192), sampleRate: 16_000, channels: 1,
                timestamp: start, source: .microphone, requiresAACRegistration: true) { id, path, bytes, hash in
                XCTFail("An unsafe journal should stop before encoding or building a receipt")
                return Self.aacIntent(id: id, path: path, bytes: bytes, hash: hash, start: actualStart, frames: 4096)
            }
            XCTFail("An unsafe journal cannot stage an original")
        } catch RecoveryRecordingStore.Failure.unsafe {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: journal.path)

        let id = UUID()
        let relative = "audio/\(day)/batch_\(timestampMs)_microphone_\(id.uuidString.lowercased())\(RegisteredAACPath.suffix)"
        let store = RecoveryRecordingStore(root: root)
        do {
            _ = try store.writeRegisteredAAC(id: id, relativePath: relative, start: start, frameCount: 4096,
                compact: false, makeIntent: { id, path, bytes, hash in
                    Self.aacIntent(id: id, path: path, bytes: bytes + 1, hash: hash, start: actualStart, frames: 4096)
                }, verifyZero: { false }, encode: { Data(count: 8192) })
            XCTFail("The writer must reject a receipt with a different size")
        } catch RecoveryRecordingStore.Failure.unsafe {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: journal.path), [])
        let scan = try await writer.stagedRecoveryRecordingsForErasurePage()
        XCTAssertTrue(scan.ready.isEmpty)
        XCTAssertFalse(scan.incomplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path))
    }

    #if DEBUG
    func testCompleteAACWriteWithSyncFailureStaysOwnedAndCannotCreateRowlessWords() throws {
        let root = try makeRoot()
        let id = UUID()
        let start = self.start
        let relative = "audio/\(day)/batch_\(timestampMs)_microphone_\(id.uuidString.lowercased())\(RegisteredAACPath.suffix)"
        let store = RecoveryRecordingStore(root: root)
        // An opaque payload makes the failed-sync ownership test independent
        // of codec availability. Recovery must still refuse non-audio.
        let bytes = Data(repeating: 7, count: 4096)
        XCTAssertThrowsError(try RecoveryRecordingStore.$failAACSyncForTesting.withValue(true) {
            try store.writeRegisteredAAC(id: id, relativePath: relative, start: start, frameCount: 4096,
                compact: false, makeIntent: { id, path, length, hash in
                    Self.aacIntent(id: id, path: path, bytes: length, hash: hash, start: start, frames: 4096)
                }, verifyZero: { false }, encode: { bytes })
        }) { failure in
            guard let interrupted = failure as? InterruptedRecordingWrite else {
                return XCTFail("A possibly complete file must stay owned by its journal")
            }
            XCTAssertEqual(interrupted.recording.id, id)
            XCTAssertEqual(interrupted.recording.relativePath, relative)
            XCTAssertEqual(interrupted.recording.sha256, RecoveryRecordingStore.hash(bytes))
        }
        let stage = root.appendingPathComponent("audio/" + RecoveryRecordingStore.directory)
            .appendingPathComponent(RecoveryRecordingStore.stageName(id))
        let staged = stage.appendingPathComponent(RecoveryRecordingStore.stagedAACFilename)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        let page = try RecoveryRecordingStore(root: root).pending(limit: 2)
        XCTAssertTrue(page.incomplete)
        XCTAssertTrue(page.ready.isEmpty)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path))
    }
    #endif

    #if DEBUG
    func testRetryPublishesTheSameVerifiedOriginalAfterACompleteWriteAndFailedSync() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let original = try await saveAAC(with: writer)
        let bytes = try Data(contentsOf: root.appendingPathComponent(original.relativePath))
        try await writer.finishRecoveryRecording(original)
        let id = UUID()
        let relative = "audio/\(day)/batch_\(timestampMs)_microphone_\(id.uuidString.lowercased())\(RegisteredAACPath.suffix)"
        let store = RecoveryRecordingStore(root: root)
        let start = self.start
        let value: RecoveryRecording
        do {
            _ = try RecoveryRecordingStore.$failAACSyncForTesting.withValue(true) {
                try store.writeRegisteredAAC(id: id, relativePath: relative, start: start, frameCount: original.frameCount,
                    compact: false, makeIntent: { id, path, length, hash in
                        Self.aacIntent(id: id, path: path, bytes: length, hash: hash, start: start, frames: original.frameCount)
                    }, verifyZero: { false }, encode: { bytes })
            }
            return XCTFail("Injected sync failure should leave a private receipt")
        } catch let failure as InterruptedRecordingWrite {
            value = failure.recording
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path))
        let page = try store.pending(limit: 3)
        XCTAssertEqual(page.ready, [value])
        XCTAssertFalse(page.incomplete)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(relative)), bytes)
        try store.finish(value)
        XCTAssertTrue(try store.pending(limit: 3).ready.isEmpty)
    }
    #endif

    func testRestartsAfterPrivateAACSyncBeforeReceiptRename() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let value = try await saveAAC(with: writer)
        let file = root.appendingPathComponent(value.relativePath)
        let bytes = try Data(contentsOf: file)
        let receipt = journalURL(root: root, recording: value)
        let stage = try moveToAACStage(file).deletingLastPathComponent()
        try FileManager.default.moveItem(at: receipt, to: stage.appendingPathComponent(RecoveryRecordingStore.stagedReceipt))
        let restart = AudioSegmentWriter(storageRoot: root)
        let page = try await restart.pendingRecoveryRecordings()
        XCTAssertFalse(page.incomplete)
        XCTAssertEqual(page.ready, [value])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        try await restart.finishRecoveryRecording(value)
        let after = try await restart.pendingRecoveryRecordings()
        XCTAssertTrue(after.ready.isEmpty)
        XCTAssertFalse(after.incomplete)
    }

    func testPreparationWithoutAudioCannotBlockErasureOrRemoveUncertainBytes() async throws {
        let root = try makeRoot()
        let journal = root.appendingPathComponent("audio/" + RecoveryRecordingStore.directory)
        let files = FileManager.default
        try files.createDirectory(at: journal, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func preparation() throws -> URL {
            let stage = journal.appendingPathComponent(RecoveryRecordingStore.stageName(UUID()))
            try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return stage
        }
        func privateFile(_ stage: URL, _ name: String, _ bytes: Data) throws -> URL {
            let file = stage.appendingPathComponent(name)
            try bytes.write(to: file, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file
        }
        _ = try preparation()
        _ = try privateFile(preparation(), RecoveryRecordingStore.stagedReceipt, Data("partial identity".utf8))
        let empty = try preparation()
        _ = try privateFile(empty, RecoveryRecordingStore.stagedReceipt, Data("identity".utf8))
        _ = try privateFile(empty, RecoveryRecordingStore.stagedAACFilename, Data())
        let restart = AudioSegmentWriter(storageRoot: root)
        let page = try await restart.stagedRecoveryRecordingsForErasurePage()
        XCTAssertFalse(page.incomplete)
        XCTAssertTrue(page.ready.isEmpty)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: journal.path), [])
        let partial = try privateFile(preparation(), RecoveryRecordingStore.stagedAACFilename, Data([1]))
        let unknown = try privateFile(preparation(), "unknown", Data([2]))
        let source = try privateFile(root, "linked", Data())
        let link = try preparation().appendingPathComponent(RecoveryRecordingStore.stagedAACFilename)
        try files.linkItem(at: source, to: link)
        let uncertain = try await restart.pendingRecoveryRecordings()
        XCTAssertTrue(uncertain.incomplete)
        XCTAssertTrue(uncertain.ready.isEmpty)
        XCTAssertEqual(try Data(contentsOf: partial), Data([1]))
        XCTAssertEqual(try Data(contentsOf: unknown), Data([2]))
        XCTAssertTrue(files.fileExists(atPath: link.path))
    }

    func testMarkedAACWithoutBuilderKeepsOldPathAndHistoricalWAVCommitmentStillDecodes() async throws {
        let root = try makeRoot()
        let writer = AudioSegmentWriter(storageRoot: root)
        let result = try await writer.writeRecording(audioData: Data(count: 8192), sampleRate: 16_000, channels: 1,
            timestamp: start, source: .microphone, requiresAACRegistration: true, makeIntent: nil)
        XCTAssertNil(result.recovery)
        if AudioRecoveryPath.isRecording(result.filePath) {
            let file = root.appendingPathComponent(result.filePath)
            XCTAssertEqual(try RecordingPCM.decode(Data(contentsOf: file), expectedFrames: 4096), Data(count: 8192))
        } else {
            XCTAssertTrue(RegisteredAACPath.requiresManifest(result.filePath))
        }
        XCTAssertNil(RegisteredAACPath.journalID(result.filePath))
        let page = try await writer.pendingRecoveryRecordings()
        XCTAssertTrue(page.ready.isEmpty)
        XCTAssertFalse(page.incomplete)

        let historical = """
        {"bytes":60,"deferForLowEnergy":false,"end":821692801,"frameCount":4,
        "id":"1D226052-CE33-41C3-BCA7-8926776F5DD7",
        "relativePath":"audio/2027/01/15/batch_1800000000000_microphone_1d226052-ce33-41c3-bca7-8926776f5dd7_recovery.wav",
        "sha256":"0000000000000000000000000000000000000000000000000000000000000000","source":"microphone",
        "sourceMappingIncomplete":false,"sourceRanges":[],"start":821692800}
        """
        let wav = try JSONDecoder().decode(RecoveryRecording.self, from: Data(historical.utf8))
        XCTAssertTrue(wav.isValid)
        XCTAssertFalse(wav.isRegisteredAAC)
        XCTAssertNil(wav.originalZeroCoverage)
        XCTAssertEqual(wav.commitment, "4cd37fbe473bc9a887dd18025cbcc165b6dc70439e083754621782697812329f")
    }

    private static func aacIntent(id: UUID, path: String, bytes: Int64, hash: String, start: Date, frames: Int64,
                                  zero: Bool = false, clockRollback: Bool = false) -> RecoveryRecording {
        let boot = UUID()
        let interval = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: UUID(), startSample: 128,
            sampleCount: frames, sampleRate: 16_000, approximateOrigin: start.addingTimeInterval(-0.008))
        let proof = (zero ? OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2) : nil).map {
            OriginalZeroAudioCoverage(track: .microphone, samples: interval, originalFormat: $0)
        }
        return RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: start,
            end: start.addingTimeInterval(clockRollback ? -1 : Double(frames) / 16_000), source: .microphone,
            frameCount: frames, sha256: hash, sourceRanges: [.init(source: interval, batchStartSample: 0)],
            sourceMappingIncomplete: false,
            privacySampleMap: .init(boot: boot, packets: [.init(frame: 0, count: frames, nanos: 42_000, uncertainty: 0)]),
            deferForLowEnergy: zero, originalZeroCoverage: proof)
    }

    private func saveAAC(with writer: AudioSegmentWriter, zero: Bool = false,
                         clockRollback: Bool = false) async throws -> RecoveryRecording {
        let start = self.start
        let frames: Int64 = 4096
        let audio = Data(repeating: zero ? 0 : 10, count: Int(frames) * 2)
        let root = writer.storageRoot
        let result = try await writer.writeRecording(audioData: audio, sampleRate: 16_000, channels: 1,
            timestamp: start, source: .microphone, requiresAACRegistration: true) { id, path, bytes, hash in
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
            return Self.aacIntent(id: id, path: path, bytes: bytes, hash: hash, start: start, frames: frames,
                                  zero: zero && RegisteredAACPath.requiresManifest(path),
                                  clockRollback: clockRollback && RegisteredAACPath.requiresManifest(path))
        }
        let recovery = try XCTUnwrap(result.recovery)
        XCTAssertEqual(recovery.relativePath, result.filePath)
        XCTAssertEqual(recovery.bytes, result.fileSize)
        if AudioRecoveryPath.isRecording(result.filePath) {
            let stored = try Data(contentsOf: root.appendingPathComponent(result.filePath))
            let decoded = try RecordingPCM.decode(stored, expectedFrames: frames)
            guard decoded == audio else {
                XCTFail("Capture fallback lost raw PCM samples")
                return recovery
            }
            do {
                _ = try RegisteredAACEncoder.encode(audio)
                XCTFail("A working AAC encoder should have saved registered AAC")
            } catch let error as NSError {
                guard error.domain == NSOSStatusErrorDomain,
                      error.code == Int(kAudioConverterErr_FormatNotSupported) else { throw error }
                throw XCTSkip("Native AAC unavailable. Exact wave fallback and native format refusal verified.")
            }
        }
        return recovery
    }

    private func moveToAACStage(_ file: URL) throws -> URL {
        let id = try XCTUnwrap(RegisteredAACPath.journalID(file.lastPathComponent))
        let audio = (0..<4).reduce(file) { url, _ in url.deletingLastPathComponent() }
        let stage = audio.appendingPathComponent(RecoveryRecordingStore.directory)
            .appendingPathComponent(RecoveryRecordingStore.stageName(id), isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let staged = stage.appendingPathComponent(RecoveryRecordingStore.stagedAACFilename)
        try FileManager.default.moveItem(at: file, to: staged)
        return staged
    }

    private static var formatRejection: NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioConverterErr_FormatNotSupported))
    }

    private var timestampMs: Int { Int(start.timeIntervalSince1970 * 1_000) }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio/" + day),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func save(with writer: AudioSegmentWriter) async throws -> RecoveryRecording {
        let start = self.start
        let frames = Int64(pcm.count / 2)
        let boot = UUID()
        let identity = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: UUID(), startSample: 32,
            sampleCount: frames, sampleRate: 16_000, approximateOrigin: start.addingTimeInterval(-0.002))
        let clock = AudioPrivacySampleMap(boot: boot, packets: [.init(frame: 0, count: frames, nanos: 42_000, uncertainty: 0)])
        let result = try await writer.recoverUnsupportedAAC(Self.formatRejection, pcm: pcm, sampleRate: 16_000,
            channels: 1, source: .microphone, timestampMs: timestampMs, day: day) { id, path, bytes, digest in
            RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: start,
                end: start.addingTimeInterval(Double(frames) / 16_000), source: .microphone,
                frameCount: frames, sha256: digest, sourceRanges: [.init(source: identity, batchStartSample: 0)],
                sourceMappingIncomplete: false, privacySampleMap: clock, deferForLowEnergy: false)
        }
        let recovery = try XCTUnwrap(result.recovery)
        XCTAssertEqual(recovery.relativePath, result.filePath)
        XCTAssertEqual(recovery.bytes, result.fileSize)
        return recovery
    }

    private func journalURL(root: URL, recording: RecoveryRecording) -> URL {
        root.appendingPathComponent("audio/" + RecoveryRecordingStore.directory).appendingPathComponent(recording.id.uuidString)
    }

    private func permissions(_ file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }
}
