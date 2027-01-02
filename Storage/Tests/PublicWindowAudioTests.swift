import CryptoKit
import Darwin
import Foundation
import Shared
import Storage
import XCTest

final class PublicWindowAudioTests: XCTestCase {
    private enum Pack {
        case first, second
        var size: Int { self == .first ? 3_235_934 : 3_693_962 }
        var count: Int { self == .first ? 24 : 23 }
        var digest: String {
            switch self {
            case .first: return "eeb03b89b2e9cf708135d98e12d0f0295005ea644403a86670ca74bfca0774eb"
            case .second: return "75421b9c7b2d7172bd51ceff7d6d3fd483e7fc4d2bf2029f5d742f678eff1176"
            }
        }
    }

    // Measured from the additional public room replay, with an independent sample clock.
    private static let secondRoom = [
        0..<240_000, 160_000..<400_320, 320_320..<560_640, 480_640..<720_960,
        640_960..<881_280, 801_280..<1_041_600, 961_600..<1_201_920,
        1_121_920..<1_362_240, 1_282_240..<1_522_560, 1_442_560..<1_682_880,
        1_602_880..<1_843_200, 1_763_200..<2_003_520, 1_923_520..<2_042_135
    ]
    private static let sampleRate = 16_000
    private static let bytesPerFrame = 2
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    // Sample offsets from scripts/product_quality/public_windows.py, including final partial recordings.
    private static let sharedWindows = [
        0..<240_480, 160_480..<400_800, 320_800..<561_120, 481_120..<721_440,
        641_440..<881_760, 801_760..<1_042_080, 962_080..<1_202_400,
        1_122_400..<1_362_720, 1_282_720..<1_523_040
    ]

    private enum Failure: Error {
        case invalidEnvironment, invalidPath, invalidPack, invalidWindow(String)
        case fileOperation(String, Int32)
    }

    private struct Artifact: Encodable {
        let file: String
        let bytes: Int
        let sha256: String
    }

    private struct Window: Encodable {
        let cohort: String
        let index: Int
        let startFrame: Int
        let endFrame: Int
        let pcm: Artifact
        let media: Artifact
    }

    private struct Receipt: Encodable {
        let version = 1
        let packSHA256: String
        let sampleRate = PublicWindowAudioTests.sampleRate
        let channels = 1
        let pcmFormat = "s16le"
        let windows: [Window]
    }

    func testExportPublicAACWindows() async throws {
        try await exportPublicAAC(to: "RETRACE_PUBLIC_AAC_EXPORT", isolated: false)
    }

    func testExportPublicAACUtterances() async throws {
        try await exportPublicAAC(to: "RETRACE_PUBLIC_AAC_UTTERANCES", isolated: true)
    }

    func testExportSecondPublicAACWindows() async throws {
        try await exportPublicAAC(to: "RETRACE_PUBLIC_AAC_SECOND_ROOM", isolated: false, source: .second)
    }

    private func exportPublicAAC(to key: String, isolated: Bool, source: Pack = .first) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let exportPath = env[key] else {
            throw XCTSkip("Set \(key) to measure the AAC path on the pinned public speech pack")
        }
        guard env["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1", env["RETRACE_TEST_NONINTERACTIVE"] == "1",
              let packPath = env["RETRACE_RECORDED_PASS_DIR"] else { throw Failure.invalidEnvironment }

        let pack = try Self.pathComponents(packPath)
        let target = try Self.pathComponents(exportPath)
        guard pack.dropLast() == target.dropLast(), let packName = pack.last, let exportName = target.last,
              packName != exportName else { throw Failure.invalidPath }
        let parent = try Self.openDirectory(target.dropLast())
        defer { Darwin.close(parent) }

        let clips = try Self.loadClips(in: parent, packName: packName, source: source)
        guard mkdirat(parent, String(exportName), 0o700) == 0 else {
            throw Failure.fileOperation("create exclusive export directory", errno)
        }
        let output = openat(parent, String(exportName), Self.directoryFlags)
        guard output >= 0 else { throw Failure.fileOperation("open export directory", errno) }
        defer { Darwin.close(output) }

        let windows = try await Self.encodeWindows(clips: clips, output: output, isolated: isolated, source: source)
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let receipt = try encoder.encode(Receipt(packSHA256: source.digest, windows: windows))
        let stagedName = ".receipt-staged"
        try Self.write(receipt, named: stagedName, in: output)
        defer { _ = unlinkat(output, stagedName, 0) }
        guard linkat(output, stagedName, output, "receipt.json", 0) == 0 else {
            throw Failure.fileOperation("publish completed export receipt", errno)
        }
    }

    private static func pathComponents(_ path: String) throws -> [Substring] {
        let components = path.split(separator: "/")
        guard path.hasPrefix("/"), !path.utf8.contains(0), !components.isEmpty,
              !components.contains("."), !components.contains("..") else { throw Failure.invalidPath }
        return components
    }

    private static func openDirectory(_ components: ArraySlice<Substring>) throws -> Int32 {
        var directory = open("/", directoryFlags)
        guard directory >= 0 else { throw Failure.fileOperation("open root directory", errno) }
        for component in components {
            let next = openat(directory, String(component), directoryFlags)
            let error = errno
            Darwin.close(directory)
            guard next >= 0 else { throw Failure.fileOperation("open export parent without symlinks", error) }
            directory = next
        }
        return directory
    }

    private static func loadClips(in parent: Int32, packName: Substring, source: Pack) throws -> [Data] {
        let pack = openat(parent, String(packName), directoryFlags)
        guard pack >= 0 else { throw Failure.fileOperation("open public pack directory", errno) }
        defer { Darwin.close(pack) }
        let pcm = openat(pack, "holdout.bin", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard pcm >= 0 else { throw Failure.fileOperation("open pinned public PCM", errno) }
        let file = FileHandle(fileDescriptor: pcm, closeOnDealloc: true)
        var info = stat()
        guard fstat(pcm, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == Int64(source.size),
              let data = try file.read(upToCount: source.size + 1), data.count == source.size,
              digest(data) == source.digest else { throw Failure.invalidPack }

        // Match only this replay’s length-prefixed Int16 LE clips. Never load reference text here.
        var offset = 0
        var clips: [Data] = []
        for _ in 0..<source.count {
            guard offset + 4 <= data.count else { throw Failure.invalidPack }
            let size = data.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) * bytesPerFrame
            }
            offset += 4
            guard size > 0, size <= data.count - offset else { throw Failure.invalidPack }
            clips.append(data.subdata(in: offset..<(offset + size)))
            offset += size
        }
        guard offset == data.count else { throw Failure.invalidPack }
        return clips
    }

    private static func encodeWindows(clips: [Data], output: Int32, isolated: Bool, source: Pack) async throws -> [Window] {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("retrace-public-aac-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(scratch.path, 0o700) == 0 else {
            throw Failure.fileOperation("create private writer staging directory", errno)
        }
        var scratchNeedsCleanup = true
        defer {
            if scratchNeedsCleanup { try? files.removeItem(at: scratch) }
        }
        let writer = AudioSegmentWriter(storageRoot: scratch, compactContainerPadding: true)
        let leading = Data(count: isolated ? 0 : 6_400 * bytesPerFrame)
        let trailing = Data(count: isolated ? 0 : 48_000 * bytesPerFrame)
        // Use the original clip boundaries so a restart test can deliver
        // a recording and its verified neighbour as two separate files.
        var offset = 0
        let utterances = clips.map { clip in
            let start = offset
            offset += clip.count / bytesPerFrame
            return start..<offset
        }
        let cohorts: [(String, [Range<Int>])]
        if isolated {
            cohorts = [("utterance", utterances)]
        } else if source == .second {
            cohorts = [("room", secondRoom)]
        } else {
            cohorts = [
                ("adjacent", sharedWindows + [1_443_040..<1_672_319]),
                ("room", sharedWindows + [1_443_040..<1_683_360, 1_603_360..<1_819_519])
            ]
        }

        var windows: [Window] = []
        for (cohort, ranges) in cohorts {
            var stream = leading
            for (index, clip) in clips.enumerated() {
                if index > 0 && cohort == "room" { stream.append(leading) }
                stream.append(clip)
            }
            stream.append(trailing)
            guard let last = ranges.last, stream.count == last.upperBound * bytesPerFrame else {
                throw Failure.invalidPack
            }
            for (index, range) in ranges.enumerated() {
                let start = range.lowerBound * bytesPerFrame
                let end = range.upperBound * bytesPerFrame
                let stem = "\(cohort)-" + String(format: "%02d", index)
                let original = stream.subdata(in: start..<end)
                let saved = try await writer.writeFullBatch(audioData: original, sampleRate: sampleRate, channels: 1,
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000), source: .microphone)
                let savedURL = scratch.appendingPathComponent(saved.filePath)
                guard savedURL.pathExtension == "m4a" else { throw Failure.invalidWindow(stem) }
                let media = try Data(contentsOf: savedURL)
                let decoded = try ExactAudioDecoder.decodeRegisteredAAC(media, expectedFrames: Int64(range.count))
                guard Int64(media.count) == saved.fileSize, decoded.count == original.count else {
                    throw Failure.invalidWindow(stem)
                }
                let mediaArtifact = try export(media, named: stem + ".m4a", in: output)
                let pcmArtifact = try export(decoded, named: stem + ".pcm", in: output)
                windows.append(Window(cohort: cohort, index: index, startFrame: range.lowerBound,
                    endFrame: range.upperBound, pcm: pcmArtifact, media: mediaArtifact))
            }
        }
        try files.removeItem(at: scratch)
        scratchNeedsCleanup = false
        return windows
    }

    private static func export(_ data: Data, named name: String, in directory: Int32) throws -> Artifact {
        try write(data, named: name, in: directory)
        return Artifact(file: name, bytes: data.count, sha256: digest(data))
    }

    private static func write(_ data: Data, named name: String, in directory: Int32) throws {
        let descriptor = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.fileOperation("create exclusive export file", errno) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
