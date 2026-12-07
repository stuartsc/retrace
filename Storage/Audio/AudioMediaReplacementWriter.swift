import AudioToolbox
import CryptoKit
import Darwin
import Foundation
import Shared

public enum AudioMediaReplacementError: Error, Equatable {
    case invalidRange, originalMismatch, incompleteMapping, writeFailed, verificationFailed, generationExists
}

public struct RetainedAudioFileRange: Equatable, Sendable {
    public let original: Range<Int64>
    public let replacement: Range<Int64>
}

/// An independently verified, staged file. The caller owns the transaction which
/// publishes its mappings and fences the old generation across all overlapping files.
public struct AudioMediaReplacementReceipt: Sendable {
    public let originalMediaID: UUID
    public let newMediaID: UUID
    public let nativeStoreID: UUID
    public let source: AudioSource
    public let fileURL: URL
    public let sha256: String
    public let frameCount: Int64
    public let retained: [RetainedAudioFileRange]
    public let sourceRanges: [AudioBatchSourceRange]

    /// A selection touching the erased interval cannot be substituted or shortened.
    public func translatedFrames(from mediaID: UUID, frames: Range<Int64>) -> Range<Int64>? {
        guard mediaID == originalMediaID, !frames.isEmpty,
              let span = retained.first(where: {
                  $0.original.lowerBound <= frames.lowerBound && frames.upperBound <= $0.original.upperBound
              }) else { return nil }
        let start = span.replacement.lowerBound + (frames.lowerBound - span.original.lowerBound)
        return start..<(start + frames.upperBound - frames.lowerBound)
    }
}

public enum AudioMediaReplacementWriter {
    /// Stage one boundary file under an exclusive new name in an existing, caller-owned
    /// directory. No media database is opened and no original is removed or overwritten.
    public static func stage(original: Data, manifest: AudioMediaManifest, removing cut: Range<Int64>,
                             newMediaID: UUID, directory: URL, recoverVerifiedPublication: Bool = false) throws -> AudioMediaReplacementReceipt {
        try stage(original: original, manifest: manifest, removing: [cut], newMediaID: newMediaID, directory: directory, recoverVerifiedPublication: recoverVerifiedPublication)
    }

    public static func stage(original: Data, manifest: AudioMediaManifest, removing cuts: [Range<Int64>],
                             newMediaID: UUID, directory: URL, recoverVerifiedPublication: Bool = false) throws -> AudioMediaReplacementReceipt {
        try Task.checkCancellation()
        guard newMediaID != manifest.id, manifest.source.isNativeCaptureTrack, manifest.sampleRate == 16_000,
              (1...1_920_000).contains(manifest.frameCount), (1...64).contains(cuts.count) else {
            throw AudioMediaReplacementError.invalidRange
        }
        guard (1...16 * 1_024 * 1_024).contains(original.count), digest(original) == manifest.sha256 else {
            throw AudioMediaReplacementError.originalMismatch
        }
        var kept: [RetainedAudioFileRange] = []
        var length: Int64 = 0
        var cursor: Int64 = 0
        func keep(_ span: Range<Int64>) {
            guard !span.isEmpty else { return }
            let end = length + Int64(span.count)
            kept.append(.init(original: span, replacement: length..<end))
            length = end
        }
        for cut in cuts {
            guard !cut.isEmpty, cursor <= cut.lowerBound, cut.upperBound <= manifest.frameCount else { throw AudioMediaReplacementError.invalidRange }
            keep(cursor..<cut.lowerBound)
            cursor = cut.upperBound
        }
        keep(cursor..<manifest.frameCount)
        guard length > 0 else { throw AudioMediaReplacementError.invalidRange }
        let mappings = try retainedMappings(manifest, kept: kept)
        let decoded = try ExactAudioDecoder.canonical24(original, expectedFrames: manifest.frameCount)
        var surviving = Data()
        surviving.reserveCapacity(Int(length) * 3)
        for span in kept {
            surviving.append(decoded.subdata(in: Int(span.original.lowerBound * 3)..<Int(span.original.upperBound * 3)))
        }

        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw AudioMediaReplacementError.writeFailed }
        defer { Darwin.close(dirFD) }
        let child = ".audio-replacement-" + UUID().uuidString
        guard mkdirat(dirFD, child, 0o700) == 0 else { throw AudioMediaReplacementError.writeFailed }
        defer { unlinkat(dirFD, child, AT_REMOVEDIR) }
        let temporary = child + "/verified.m4a"
        defer { unlinkat(dirFD, temporary, 0) }
        let staged = directory.appendingPathComponent(temporary)
        try encode24(surviving, frames: length, to: staged)
        let fd = openat(dirFD, temporary, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AudioMediaReplacementError.writeFailed }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...16 * 1_024 * 1_024).contains(info.st_size), fchmod(fd, 0o600) == 0, fsync(fd) == 0 else {
            throw AudioMediaReplacementError.writeFailed
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let encoded = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
        guard encoded.count == info.st_size,
              try ExactAudioDecoder.canonical24(encoded, expectedFrames: length, requireALAC: true) == surviving else {
            throw AudioMediaReplacementError.verificationFailed
        }
        try Task.checkCancellation()
        let name = newMediaID.uuidString.lowercased() + ".m4a"
        let created = linkat(dirFD, temporary, dirFD, name, 0) == 0
        var acceptedDigest = digest(encoded)
        if !created {
            guard errno == EEXIST, recoverVerifiedPublication else {
                throw errno == EEXIST ? AudioMediaReplacementError.generationExists : AudioMediaReplacementError.writeFailed
            }
            let existing = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard existing >= 0 else { throw AudioMediaReplacementError.verificationFailed }
            defer { Darwin.close(existing) }
            var existingInfo = stat()
            guard fstat(existing, &existingInfo) == 0, (existingInfo.st_mode & S_IFMT) == S_IFREG,
                  existingInfo.st_nlink == 1, existingInfo.st_uid == geteuid(), existingInfo.st_mode & 0o077 == 0,
                  (1...16 * 1_024 * 1_024).contains(existingInfo.st_size) else { throw AudioMediaReplacementError.verificationFailed }
            let copy = try FileHandle(fileDescriptor: existing, closeOnDealloc: false).read(upToCount: Int(existingInfo.st_size) + 1) ?? Data()
            guard copy.count == existingInfo.st_size,
                  try ExactAudioDecoder.canonical24(copy, expectedFrames: length, requireALAC: true) == surviving else {
                throw AudioMediaReplacementError.verificationFailed
            }
            acceptedDigest = digest(copy)
        }
        do {
            guard fsync(dirFD) == 0 else { throw AudioMediaReplacementError.writeFailed }
            try Task.checkCancellation()
        } catch {
            if created { unlinkat(dirFD, name, 0) }
            _ = fsync(dirFD)
            throw error
        }
        return .init(originalMediaID: manifest.id, newMediaID: newMediaID, nativeStoreID: manifest.nativeStoreID,
            source: manifest.source, fileURL: directory.appendingPathComponent(name), sha256: acceptedDigest,
            frameCount: length, retained: kept, sourceRanges: mappings)
    }

    private static func retainedMappings(_ manifest: AudioMediaManifest, kept: [RetainedAudioFileRange]) throws -> [AudioBatchSourceRange] {
        guard (1...256).contains(manifest.sourceRanges.count) else { throw AudioMediaReplacementError.incompleteMapping }
        struct Clock: Hashable { let generation: UUID; let continuity: UUID }
        var ends: [Clock: (Date, Int64)] = [:]
        var nextFrame: Int64 = 0
        var result: [AudioBatchSourceRange] = []
        for mapping in manifest.sourceRanges {
            let id = mapping.source
            guard id.isValid, id.sampleRate == manifest.sampleRate, mapping.batchStartSample == nextFrame,
                  id.sampleCount <= manifest.frameCount - nextFrame else { throw AudioMediaReplacementError.incompleteMapping }
            let clock = Clock(generation: id.recordingGeneration, continuity: id.continuityID)
            if let previous = ends[clock], previous.0 != id.approximateOrigin || id.startSample < previous.1 {
                throw AudioMediaReplacementError.incompleteMapping
            }
            ends[clock] = (id.approximateOrigin, id.startSample + id.sampleCount)
            let originalStart = nextFrame
            nextFrame += id.sampleCount
            for span in kept {
                let lower = max(originalStart, span.original.lowerBound), upper = min(nextFrame, span.original.upperBound)
                guard lower < upper else { continue }
                let source = LiveAudioSampleIdentity(recordingGeneration: id.recordingGeneration, continuityID: id.continuityID,
                    startSample: id.startSample + (lower - originalStart), sampleCount: upper - lower,
                    sampleRate: id.sampleRate, approximateOrigin: id.approximateOrigin)
                result.append(.init(source: source, batchStartSample: span.replacement.lowerBound + (lower - span.original.lowerBound)))
            }
        }
        guard nextFrame == manifest.frameCount, result.count <= 256 else { throw AudioMediaReplacementError.incompleteMapping }
        return result
    }

    private static func encode24(_ pcm: Data, frames: Int64, to url: URL) throws {
        var alac = AudioStreamBasicDescription()
        alac.mFormatID = kAudioFormatAppleLossless
        alac.mFormatFlags = kAppleLosslessFormatFlag_24BitSourceData
        alac.mSampleRate = 16_000
        alac.mChannelsPerFrame = 1
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &alac) == noErr else {
            throw AudioMediaReplacementError.writeFailed
        }
        var opened: ExtAudioFileRef?
        guard ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &alac, nil, 0, &opened) == noErr, let file = opened else {
            throw AudioMediaReplacementError.writeFailed
        }
        var disposed = false
        defer { if !disposed { ExtAudioFileDispose(file) } }
        var client = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 3,
            mFramesPerPacket: 1, mBytesPerFrame: 3, mChannelsPerFrame: 1, mBitsPerChannel: 24, mReserved: 0)
        guard ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, size, &client) == noErr else {
            throw AudioMediaReplacementError.writeFailed
        }
        try pcm.withUnsafeBytes { bytes in
            var start = 0
            while start < Int(frames) {
                try Task.checkCancellation()
                let count = min(8_192, Int(frames) - start)
                var buffers = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * 3),
                                          mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress!.advanced(by: start * 3))))
                guard ExtAudioFileWrite(file, UInt32(count), &buffers) == noErr else { throw AudioMediaReplacementError.writeFailed }
                start += count
            }
        }
        let closed = ExtAudioFileDispose(file)
        disposed = true
        guard closed == noErr else { throw AudioMediaReplacementError.writeFailed }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
