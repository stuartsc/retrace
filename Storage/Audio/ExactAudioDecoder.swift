import AudioToolbox
import Foundation

public enum ExactAudioDecodeError: Error, Equatable, Sendable {
    case invalidInput, unsupportedFormat, frameCountMismatch, decodeFailed
}

/// Decodes an immutable, already verified native AAC or 24-bit ALAC snapshot. No filesystem path is
/// reopened after identity validation and no resampling changes source offsets.
public enum ExactAudioDecoder {
    /// Compatibility entry point for existing recordings and playback callers.
    public static func decode(aac: Data, expectedFrames: Int64) throws -> Data {
        try read(media: aac, expectedFrames: expectedFrames, format: .playback)
    }

    private enum Output { case playback, canonical24, verifyALAC24 }

    /// Little-endian, packed, clamped signed 24-bit PCM. Verification additionally
    /// requires the M4A container to identify a 24-bit Apple Lossless source.
    static func canonical24(_ media: Data, expectedFrames: Int64, requireALAC: Bool = false) throws -> Data {
        try read(media: media, expectedFrames: expectedFrames, format: requireALAC ? .verifyALAC24 : .canonical24)
    }

    private static func read(media aac: Data, expectedFrames: Int64, format output: Output) throws -> Data {
        try Task.checkCancellation()
        guard !aac.isEmpty, aac.count <= 16 * 1_024 * 1_024,
              expectedFrames > 0, expectedFrames <= 120 * 16_000 else {
            throw ExactAudioDecodeError.invalidInput
        }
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
              output != .verifyALAC24 || isALAC24 else { throw ExactAudioDecodeError.unsupportedFormat }
        if output != .playback, format.mFormatID == kAudioFormatMPEG4AAC {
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
              length == expectedFrames else { throw ExactAudioDecodeError.frameCountMismatch }
        let canonical = output != .playback
        let stride: UInt32 = canonical ? 4 : 2
        let flags = canonical ? kLinearPCMFormatFlagIsFloat : kLinearPCMFormatFlagIsSignedInteger
        var client = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: stride, mFramesPerPacket: 1, mBytesPerFrame: stride, mChannelsPerFrame: 1,
            mBitsPerChannel: 8 * stride, mReserved: 0)
        guard ExtAudioFileSetProperty(reader, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client) == noErr else {
            throw ExactAudioDecodeError.decodeFailed
        }
        var result = Data()
        let expectedBytes = Int(expectedFrames) * (canonical ? 3 : 2)
        result.reserveCapacity(expectedBytes)
        // UInt32 storage supplies native Float32 alignment for the canonical conversion.
        var samples = [UInt32](repeating: 0, count: 8_192)
        while true {
            try Task.checkCancellation()
            var count: UInt32 = 8_192
            let status = samples.withUnsafeMutableBytes { storage in
                var buffers = AudioBufferList(mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(storage.count), mData: storage.baseAddress))
                return ExtAudioFileRead(reader, &count, &buffers)
            }
            guard status == noErr, count <= 8_192 else { throw ExactAudioDecodeError.decodeFailed }
            if count == 0 { break }
            guard result.count + Int(count) * (canonical ? 3 : 2) <= expectedBytes else {
                throw ExactAudioDecodeError.frameCountMismatch
            }
            if canonical {
                for bits in samples.prefix(Int(count)) {
                    let sample = Float(bitPattern: bits)
                    guard sample.isFinite else { throw ExactAudioDecodeError.decodeFailed }
                    let scaled = (Double(sample) * 8_388_608).rounded(.toNearestOrEven)
                    let integer = Int32(max(-8_388_608, min(8_388_607, scaled)))
                    result.append(UInt8(truncatingIfNeeded: integer))
                    result.append(UInt8(truncatingIfNeeded: integer >> 8))
                    result.append(UInt8(truncatingIfNeeded: integer >> 16))
                }
            } else {
                samples.withUnsafeBytes { result.append(contentsOf: $0.prefix(Int(count) * 2)) }
            }
        }
        guard result.count == expectedBytes else { throw ExactAudioDecodeError.frameCountMismatch }
        return result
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
