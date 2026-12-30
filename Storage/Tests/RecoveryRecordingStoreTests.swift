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
