import AudioToolbox
import AVFoundation
import Foundation
import Shared

/// Creates a complete native M4A snapshot without opening a filesystem path.
enum RegisteredAACEncoder {
    enum Failure: Error, Equatable {
        case invalidPCM
        case invalidContainer
        case nativeCall(String, OSStatus)
    }

    private static let sampleRate = 16_000.0
    private static let sampleBytes = MemoryLayout<Int16>.size

    static func encode(_ pcm: Data) throws -> Data {
        try Task.checkCancellation()
        let frames = pcm.count / sampleBytes
        guard pcm.count.isMultiple(of: sampleBytes),
              (1...RecoveryRecording.registeredAACMaximumFrames).contains(Int64(frames)) else {
            throw Failure.invalidPCM
        }

        var fileFormat = AudioStreamBasicDescription()
        fileFormat.mSampleRate = sampleRate
        fileFormat.mChannelsPerFrame = 1
        fileFormat.mFormatID = kAudioFormatMPEG4AAC
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &formatSize, &fileFormat),
                  "Describe AAC", detectsUnavailableEncoder: true)

        let buffer = try floatBuffer(pcm, frames: frames)
        let output = EncodedAACBuffer(capacity: RecoveryRecording.registeredAACMaximumBytes)
        let context = Unmanaged.passRetained(output).toOpaque()
        defer { Unmanaged<EncodedAACBuffer>.fromOpaque(context).release() }

        try write(buffer, fileFormat: fileFormat, context: context, output: output)
        try Task.checkCancellation()
        try verify(context: context, output: output, frames: Int64(frames))
        try Task.checkCancellation()
        return output.snapshot()
    }

    private static func floatBuffer(_ pcm: Data, frames: Int) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData?[0] else { throw Failure.invalidPCM }

        try pcm.withUnsafeBytes { input in
            for start in stride(from: 0, to: frames, by: 8_192) {
                try Task.checkCancellation()
                for frame in start..<min(frames, start + 8_192) {
                    let sample = input.loadUnaligned(fromByteOffset: frame * sampleBytes, as: Int16.self)
                    samples[frame] = Float(Int16(littleEndian: sample)) / 32768.0
                }
            }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    private static func write(_ buffer: AVAudioPCMBuffer, fileFormat: AudioStreamBasicDescription,
                              context: UnsafeMutableRawPointer, output: EncodedAACBuffer) throws {
        var fileFormat = fileFormat
        var fileToClose: AudioFileID?
        defer { if let fileToClose { _ = AudioFileClose(fileToClose) } }
        try check(AudioFileInitializeWithCallbacks(context, readAAC, writeAAC, sizeAAC, resizeAAC,
                        kAudioFileM4AType, &fileFormat, [], &fileToClose),
                  "Create M4A", output: output)
        guard let file = fileToClose else { throw Failure.invalidContainer }

        var writerToDispose: ExtAudioFileRef?
        // Wrapping leaves ownership of the AudioFileID with this function.
        defer { if let writerToDispose { _ = ExtAudioFileDispose(writerToDispose) } }
        try check(ExtAudioFileWrapAudioFileID(file, true, &writerToDispose), "Wrap M4A writer", output: output)
        guard let writer = writerToDispose else { throw Failure.invalidContainer }

        var client = buffer.format.streamDescription.pointee
        try check(ExtAudioFileSetProperty(writer, kExtAudioFileProperty_ClientDataFormat,
                        UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client),
                  "Set PCM format", output: output, detectsUnavailableEncoder: true)

        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        try check(ExtAudioFileGetProperty(writer, kExtAudioFileProperty_AudioConverter, &size, &converter),
                  "Get AAC converter", output: output)
        guard let converter else { throw Failure.invalidContainer }
        var quality = UInt32(AVAudioQuality.medium.rawValue)
        try check(AudioConverterSetProperty(converter, kAudioConverterCodecQuality,
                        UInt32(MemoryLayout<UInt32>.size), &quality),
                  "Set AAC quality", output: output)
        // A null converter configuration asks ExtAudioFile to synchronise the
        // native writer's format after changing an AudioConverter property.
        var configuration: UnsafeRawPointer?
        try check(ExtAudioFileSetProperty(writer, kExtAudioFileProperty_ConverterConfig,
                        UInt32(MemoryLayout<UnsafeRawPointer?>.size), &configuration),
                  "Synchronise AAC format", output: output)

        try check(ExtAudioFileWrite(writer, buffer.frameLength, buffer.audioBufferList),
                  "Encode AAC", output: output, detectsUnavailableEncoder: true)
        writerToDispose = nil
        try check(ExtAudioFileDispose(writer), "Finish AAC packets", output: output, detectsUnavailableEncoder: true)
        fileToClose = nil
        try check(AudioFileClose(file), "Finalise M4A", output: output)
    }

    private static func verify(context: UnsafeMutableRawPointer, output: EncodedAACBuffer, frames: Int64) throws {
        let length = output.length
        guard length >= 8 else { throw Failure.invalidContainer }
        var fileToClose: AudioFileID?
        defer { if let fileToClose { _ = AudioFileClose(fileToClose) } }
        try check(AudioFileOpenWithCallbacks(context, readAAC, nil, sizeAAC, nil, kAudioFileM4AType, &fileToClose),
                  "Reopen encoded M4A", output: output)
        guard let file = fileToClose else { throw Failure.invalidContainer }

        var fileType: AudioFileTypeID = 0
        var format = AudioStreamBasicDescription()
        var table = AudioFilePacketTableInfo()
        var packets: UInt64 = 0
        var dataBytes: UInt64 = 0
        try readProperty(file, kAudioFilePropertyFileFormat, into: &fileType)
        try readProperty(file, kAudioFilePropertyDataFormat, into: &format)
        try readProperty(file, kAudioFilePropertyPacketTableInfo, into: &table)
        try readProperty(file, kAudioFilePropertyAudioDataPacketCount, into: &packets)
        try readProperty(file, kAudioFilePropertyAudioDataByteCount, into: &dataBytes)
        let (packetFrames, overflow) = packets.multipliedReportingOverflow(by: UInt64(format.mFramesPerPacket))
        guard fileType == kAudioFileM4AType, format.mFormatID == kAudioFormatMPEG4AAC,
              format.mSampleRate == sampleRate, format.mChannelsPerFrame == 1,
              table.mNumberValidFrames == frames, table.mPrimingFrames >= 0, table.mRemainderFrames >= 0,
              !overflow, packets > 0, packetFrames == UInt64(frames + Int64(table.mPrimingFrames) + Int64(table.mRemainderFrames)),
              packets <= dataBytes, dataBytes < UInt64(length) else { throw Failure.invalidContainer }
        fileToClose = nil
        try check(AudioFileClose(file), "Close verified M4A", output: output)
    }

    private static func readProperty<T>(_ file: AudioFileID, _ property: AudioFilePropertyID, into value: inout T) throws {
        let expectedSize = UInt32(MemoryLayout<T>.size)
        var size = expectedSize
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioFileGetProperty(file, property, &size, UnsafeMutableRawPointer(pointer))
        }
        try check(status, "Read finalised M4A property \(property)")
        guard size == expectedSize else { throw Failure.invalidContainer }
    }

    private static func check(_ status: OSStatus, _ operation: String,
                              output: EncodedAACBuffer? = nil, detectsUnavailableEncoder: Bool = false) throws {
        if output?.failed == true { throw Failure.invalidContainer }
        guard status != noErr else { return }
        if detectsUnavailableEncoder, status == kAudioConverterErr_FormatNotSupported {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        throw Failure.nativeCall(operation, status)
    }
}

/// The storage and its callbacks stay owned by one synchronous encoder invocation.
/// Locking also protects reads and seeks made by Core Audio during finalisation.
private final class EncodedAACBuffer {
    private let storage: UnsafeMutableRawPointer
    private let capacity: Int
    private let lock = NSLock()
    private var count = 0
    private var rejected = false

    init(capacity: Int) {
        self.capacity = capacity
        storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    }

    deinit { storage.deallocate() }

    var length: Int { lock.withLock { count } }
    var failed: Bool { lock.withLock { rejected } }

    func snapshot() -> Data {
        lock.withLock { Data(bytes: storage, count: count) }
    }

    func read(offset: Int64, length: UInt32, into destination: UnsafeMutableRawPointer,
              actual: UnsafeMutablePointer<UInt32>) -> OSStatus {
        lock.withLock {
            actual.pointee = 0
            guard offset >= 0 else { return reject() }
            guard offset < count else { return noErr }
            let readCount = min(Int(length), count - Int(offset))
            if readCount > 0 {
                destination.copyMemory(from: storage.advanced(by: Int(offset)), byteCount: readCount)
                actual.pointee = UInt32(readCount)
            }
            return noErr
        }
    }

    func write(offset: Int64, length: UInt32, from source: UnsafeRawPointer,
               actual: UnsafeMutablePointer<UInt32>) -> OSStatus {
        lock.withLock {
            actual.pointee = 0
            guard offset >= 0, offset <= capacity, length <= capacity - Int(offset) else { return reject() }
            guard length > 0 else { return noErr }
            extend(to: Int(offset))
            storage.advanced(by: Int(offset)).copyMemory(from: source, byteCount: Int(length))
            count = max(count, Int(offset) + Int(length))
            actual.pointee = length
            return noErr
        }
    }

    func resize(to requestedCount: Int64) -> OSStatus {
        lock.withLock {
            guard requestedCount >= 0, requestedCount <= capacity else { return reject() }
            extend(to: Int(requestedCount))
            count = Int(requestedCount)
            return noErr
        }
    }

    private func extend(to offset: Int) {
        if offset > count {
            storage.advanced(by: count).initializeMemory(as: UInt8.self, repeating: 0, count: offset - count)
        }
    }

    private func reject() -> OSStatus {
        rejected = true
        return kAudioFilePositionError
    }
}

private let readAAC: AudioFile_ReadProc = { context, offset, count, destination, actual in
    Unmanaged<EncodedAACBuffer>.fromOpaque(context).takeUnretainedValue()
        .read(offset: offset, length: count, into: destination, actual: actual)
}

private let writeAAC: AudioFile_WriteProc = { context, offset, count, source, actual in
    Unmanaged<EncodedAACBuffer>.fromOpaque(context).takeUnretainedValue()
        .write(offset: offset, length: count, from: source, actual: actual)
}

private let sizeAAC: AudioFile_GetSizeProc = { context in
    Int64(Unmanaged<EncodedAACBuffer>.fromOpaque(context).takeUnretainedValue().length)
}

private let resizeAAC: AudioFile_SetSizeProc = { context, size in
    Unmanaged<EncodedAACBuffer>.fromOpaque(context).takeUnretainedValue().resize(to: size)
}
