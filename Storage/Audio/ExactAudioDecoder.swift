import AudioToolbox
import Foundation
import Shared

public enum ExactAudioDecodeError: Error, Equatable, Sendable {
    case invalidInput, unsupportedFormat, frameCountMismatch, decodeFailed
}

/// Decodes immutable native AAC, 24-bit ALAC, or recording recovery PCM snapshots.
/// No filesystem path is reopened after identity validation and no resampling changes source offsets.
public enum ExactAudioDecoder {
    /// Compatibility entry point for existing recordings and playback callers.
    public static func decode(aac: Data, expectedFrames: Int64) throws -> Data {
        if RecordingPCM.identifies(aac) { return try RecordingPCM.decode(aac, expectedFrames: expectedFrames) }
        return try read(media: aac, expectedFrames: expectedFrames, format: .playback)
    }

    /// Original recordings require the native AAC packet table or an exact recovery PCM frame count.
    public static func decodeRecording(_ bytes: Data, expectedFrames: Int64) throws -> Data {
        if RecordingPCM.identifies(bytes) { return try RecordingPCM.decode(bytes, expectedFrames: expectedFrames) }
        return try decodeRegisteredAAC(bytes, expectedFrames: expectedFrames)
    }

    static func decodeLegacyAAC(_ bytes: Data) throws -> Data {
        try read(media: bytes, expectedFrames: nil, format: .legacyAAC)
    }

    /// Original overlapping capture windows require an AAC packet table that agrees with their sample clock.
    public static func decodeRegisteredAAC(_ bytes: Data, expectedFrames: Int64) throws -> Data {
        try read(media: bytes, expectedFrames: expectedFrames, format: .registeredAAC)
    }

    /// Privacy replacements must be the 24-bit ALAC geometry that the writer verified.
    static func decodeRegisteredALAC(_ bytes: Data, expectedFrames: Int64) throws -> Data {
        try read(media: bytes, expectedFrames: expectedFrames, format: .registeredALAC)
    }

    /// Validate every decoded, priming-adjusted frame against a conservative
    /// bound of zero at 24-bit resolution, including speech far below the VAD threshold.
    public static func hasDigitalZeroPCM(_ media: Data, expectedFrames: Int64) throws -> Bool {
        let pcm = try read(media: media, expectedFrames: expectedFrames, format: .canonical24)
        return pcm.count == Int(expectedFrames) * 3 && pcm.allSatisfy { $0 == 0 }
    }

    private enum Output { case playback, legacyAAC, registeredAAC, registeredALAC, canonical24, verifyALAC24 }

    /// Little-endian, packed, clamped signed 24-bit PCM. Verification additionally
    /// requires the M4A container to identify a 24-bit Apple Lossless source.
    static func canonical24(_ media: Data, expectedFrames: Int64, requireALAC: Bool = false) throws -> Data {
        if !requireALAC, RecordingPCM.identifies(media) {
            return try RecordingPCM.canonical24(media, expectedFrames: expectedFrames)
        }
        return try read(media: media, expectedFrames: expectedFrames, format: requireALAC ? .verifyALAC24 : .canonical24)
    }

    private static let nativeQueue = DispatchQueue(label: "io.retrace.exact-audio-decode", qos: .utility)

    private static let maximumFrames: Int64 = 120 * 16_000

    private static func read(media aac: Data, expectedFrames: Int64?, format output: Output) throws -> Data {
        try Task.checkCancellation()
        guard !aac.isEmpty, aac.count <= 16 * 1_024 * 1_024,
              expectedFrames.map({ (1...maximumFrames).contains($0) }) != false else {
            throw ExactAudioDecodeError.invalidInput
        }
        // Running the same AAC converter from different Swift task execution contexts can
        // change a few rounded samples. Use one native execution context for exact readers.
        let state = NativeDecodeState()
        nativeQueue.async {
            state.finish(Result {
                try nativeRead(aac, expectedFrames: expectedFrames, output: output, cancellation: state.cancellation)
            })
        }
        return try state.wait()
    }

    private static func nativeRead(_ aac: Data, expectedFrames: Int64?, output: Output,
                                   cancellation: BackgroundProcessingCancellation) throws -> Data {
        if cancellation.isCancelled { throw CancellationError() }
        let bytes = ExactAudioBytes(aac)
        let context = Unmanaged.passRetained(bytes).toOpaque()
        defer { Unmanaged<ExactAudioBytes>.fromOpaque(context).release() }
        var opened: AudioFileID?
        guard AudioFileOpenWithCallbacks(context, exactAudioRead, nil, exactAudioSize, nil,
            kAudioFileM4AType, &opened) == noErr, let file = opened else {
            throw ExactAudioDecodeError.decodeFailed
        }
        defer { AudioFileClose(file) }
        var wrapped: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(file, false, &wrapped) == noErr, let reader = wrapped else {
            throw ExactAudioDecodeError.decodeFailed
        }
        defer { ExtAudioFileDispose(reader) }
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(reader, kExtAudioFileProperty_FileDataFormat, &formatSize, &format) == noErr,
              format.mSampleRate == 16_000,
              format.mChannelsPerFrame == 1 else { throw ExactAudioDecodeError.unsupportedFormat }
        let isALAC24 = format.mFormatID == kAudioFormatAppleLossless && format.mFormatFlags == kAppleLosslessFormatFlag_24BitSourceData
        guard format.mFormatID == kAudioFormatMPEG4AAC || isALAC24,
              (output != .registeredALAC && output != .verifyALAC24) || isALAC24,
              (output != .registeredAAC && output != .legacyAAC) || format.mFormatID == kAudioFormatMPEG4AAC else {
            throw ExactAudioDecodeError.unsupportedFormat
        }
        if let expectedFrames, output != .playback, format.mFormatID == kAudioFormatMPEG4AAC {
            // ExtAudioFile returns valid frames with codec priming and remainder
            // already removed. Validate the packet table; do not trim them again.
            var table = AudioFilePacketTableInfo(), packets: UInt64 = 0
            var tableSize = UInt32(MemoryLayout.size(ofValue: table))
            var packetSize = UInt32(MemoryLayout.size(ofValue: packets))
            guard AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &tableSize, &table) == noErr,
                  AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &packetSize, &packets) == noErr,
                  table.mNumberValidFrames == expectedFrames, table.mPrimingFrames >= 0, table.mRemainderFrames >= 0,
                  format.mFramesPerPacket > 0, packets > 0, packets <= UInt64(Int64.max) / UInt64(format.mFramesPerPacket),
                  UInt64(expectedFrames + Int64(table.mPrimingFrames) + Int64(table.mRemainderFrames)) == packets * UInt64(format.mFramesPerPacket)
            else { throw ExactAudioDecodeError.frameCountMismatch }
        }
        var length: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        guard ExtAudioFileGetProperty(reader, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &length) == noErr,
              (1...maximumFrames).contains(length), length == (expectedFrames ?? length) else { throw ExactAudioDecodeError.frameCountMismatch }
        if output == .playback || output == .legacyAAC || output == .registeredAAC || output == .registeredALAC {
            return try playbackPCM(reader, expectedFrames: length, cancellation: cancellation)
        }
        return try canonicalPCM(reader, expectedFrames: length, cancellation: cancellation)
    }

    /// Preserve the native signed Int16 playback conversion and its exact buffer geometry.
    private static func playbackPCM(_ reader: ExtAudioFileRef, expectedFrames: Int64, cancellation: BackgroundProcessingCancellation) throws -> Data {
        var client = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
            mBitsPerChannel: 16, mReserved: 0)
        guard ExtAudioFileSetProperty(reader, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client) == noErr else {
            throw ExactAudioDecodeError.decodeFailed
        }
        var result = Data()
        result.reserveCapacity(Int(expectedFrames) * 2)
        var samples = [Int16](repeating: 0, count: 8_192)
        while true {
            if cancellation.isCancelled { throw CancellationError() }
            var count: UInt32 = 8_192
            let status = samples.withUnsafeMutableBytes { storage in
                var buffers = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(storage.count), mData: storage.baseAddress))
                return ExtAudioFileRead(reader, &count, &buffers)
            }
            guard status == noErr, count <= 8_192 else { throw ExactAudioDecodeError.decodeFailed }
            if count == 0 { break }
            guard result.count + Int(count) * 2 <= Int(expectedFrames) * 2 else {
                throw ExactAudioDecodeError.frameCountMismatch
            }
            samples.withUnsafeBytes { result.append(contentsOf: $0.prefix(Int(count) * 2)) }
        }
        guard result.count == Int(expectedFrames) * 2 else { throw ExactAudioDecodeError.frameCountMismatch }
        return result
    }

    private static func canonicalPCM(_ reader: ExtAudioFileRef, expectedFrames: Int64, cancellation: BackgroundProcessingCancellation) throws -> Data {
        var client = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1,
            mBitsPerChannel: 32, mReserved: 0)
        guard ExtAudioFileSetProperty(reader, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client) == noErr else {
            throw ExactAudioDecodeError.decodeFailed
        }
        let expectedBytes = Int(expectedFrames) * 3
        var result = Data()
        result.reserveCapacity(expectedBytes)
        var samples = [Float](repeating: 0, count: 8_192)
        while true {
            if cancellation.isCancelled { throw CancellationError() }
            var count: UInt32 = 8_192
            let status = samples.withUnsafeMutableBytes { storage in
                var buffers = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(storage.count), mData: storage.baseAddress))
                return ExtAudioFileRead(reader, &count, &buffers)
            }
            guard status == noErr, count <= 8_192 else { throw ExactAudioDecodeError.decodeFailed }
            if count == 0 { break }
            guard result.count + Int(count) * 3 <= expectedBytes else { throw ExactAudioDecodeError.frameCountMismatch }
            for sample in samples.prefix(Int(count)) {
                guard sample.isFinite else { throw ExactAudioDecodeError.decodeFailed }
                let scaled = (Double(sample) * 8_388_608).rounded(.toNearestOrEven)
                let integer = Int32(max(-8_388_608, min(8_388_607, scaled)))
                result.append(UInt8(truncatingIfNeeded: integer))
                result.append(UInt8(truncatingIfNeeded: integer >> 8))
                result.append(UInt8(truncatingIfNeeded: integer >> 16))
            }
        }
        guard result.count == expectedBytes else { throw ExactAudioDecodeError.frameCountMismatch }
        return result
    }
}

/// The semaphore publishes a single result and joins native work before releasing its inputs.
private final class NativeDecodeState: @unchecked Sendable {
    let cancellation = BackgroundProcessingCancellation()
    private let completed = DispatchSemaphore(value: 0)
    private var result: Result<Data, Error>?

    func finish(_ result: Result<Data, Error>) {
        self.result = result
        completed.signal()
    }

    func wait() throws -> Data {
        while completed.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
            if Task.isCancelled { cancellation.cancel() }
        }
        try Task.checkCancellation()
        guard let result else { throw ExactAudioDecodeError.decodeFailed }
        return try result.get()
    }
}

private final class ExactAudioBytes {
    let data: Data
    init(_ data: Data) { self.data = data }
}
private let exactAudioRead: AudioFile_ReadProc = { context, position, requested, buffer, actual in
    actual.pointee = 0
    let bytes = Unmanaged<ExactAudioBytes>.fromOpaque(context).takeUnretainedValue().data
    guard position >= 0, position <= Int64(bytes.count) else { return kAudioFilePositionError }
    let count = min(Int(requested), bytes.count - Int(position))
    if count > 0 { bytes.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), from: Int(position)..<(Int(position) + count)) }
    actual.pointee = UInt32(count)
    return noErr
}
private let exactAudioSize: AudioFile_GetSizeProc = { context in
    Int64(Unmanaged<ExactAudioBytes>.fromOpaque(context).takeUnretainedValue().data.count)
}
