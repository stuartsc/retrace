import AVFoundation
import Darwin
import Foundation
import Shared

/// Decodes saved batch audio to signed Int16 PCM for transcription and backfill.
public enum AudioFileDecoder {

    public struct DecodedAudio: Sendable {
        public let data: Data
        public let sampleRate: Int
        public let duration: TimeInterval
    }

    /// Decode an immutable recording using its registered frame count.
    public static func decodeVerified(_ bytes: Data, expectedFrames: Int64) throws -> DecodedAudio {
        let pcm = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: expectedFrames)
        return .init(data: pcm, sampleRate: 16_000, duration: Double(expectedFrames) / 16_000)
    }

    /// A raw AAC recording needs the capture packet table, including valid frames
    /// after priming and remainder. A playback-compatible replacement is not enough.
    package static func decodeOriginalAAC(_ bytes: Data, expectedFrames: Int64) throws -> DecodedAudio {
        let pcm = try ExactAudioDecoder.decodeRegisteredAAC(bytes, expectedFrames: expectedFrames)
        return .init(data: pcm, sampleRate: 16_000, duration: Double(expectedFrames) / 16_000)
    }

    /// Decode a registered privacy replacement without admitting a different codec.
    package static func decodeVerifiedALAC(_ bytes: Data, expectedFrames: Int64) throws -> DecodedAudio {
        let pcm = try ExactAudioDecoder.decodeRegisteredALAC(bytes, expectedFrames: expectedFrames)
        return .init(data: pcm, sampleRate: 16_000, duration: Double(expectedFrames) / 16_000)
    }

    /// Build a bounded, immutable playback buffer. A file replaced after
    /// authentication can never be re-opened by the player. Preserve all 24
    /// bits of a privacy replacement and the exact 16-bit recovery samples.
    package static func playbackWave(fromVerified bytes: Data, isOriginalPCM: Bool,
                                     frames: Int64, range: Range<Int64>) throws -> Data {
        guard (1...1_920_000).contains(frames), range.lowerBound >= 0,
              range.upperBound <= frames, !range.isEmpty else { throw ExactAudioDecodeError.invalidInput }
        let pcm = isOriginalPCM ? try RecordingPCM.decode(bytes, expectedFrames: frames)
                                : try ExactAudioDecoder.canonical24(bytes, expectedFrames: frames, requireALAC: true)
        return try RecordingPCM.playbackWave(pcm, bytesPerSample: isOriginalPCM ? 2 : 3, frames: frames, range: range)
    }

    /// Native legacy AAC carries its frame count in the container when no registration exists.
    public static func decodeLegacyAAC(_ bytes: Data) throws -> DecodedAudio {
        let pcm = try ExactAudioDecoder.decodeLegacyAAC(bytes)
        return .init(data: pcm, sampleRate: 16_000, duration: Double(pcm.count) / 32_000)
    }

    /// Decode tagged recovery PCM for a caller that has independently verified its file identity.
    public static func decodeRecoveryPCM(_ bytes: Data) throws -> DecodedAudio {
        try decodeRecoveryPCM(bytes, expectedFrames: nil)
    }

    package static func decodeRecoveryPCM(_ bytes: Data, expectedFrames: Int64?) throws -> DecodedAudio {
        let pcm = try RecordingPCM.decode(bytes, expectedFrames: expectedFrames)
        return .init(data: pcm, sampleRate: 16_000, duration: Double(pcm.count) / 32_000)
    }

    /// Decode a saved file to PCM Int16 data at 16 kHz mono.
    public static func decodeToPCM(fileURL: URL) throws -> DecodedAudio {
        if AudioRecoveryPath.isRecording(fileURL.lastPathComponent) {
            return try decodeRecoveryPCM(readRecoveryPCM(fileURL))
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "File not found")
        }

        let audioFile = try AVAudioFile(forReading: fileURL)

        // Target format: 16kHz mono Int16 PCM (what whisper expects)
        let targetSampleRate: Double = 16000
        let targetChannels: AVAudioChannelCount = 1
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: targetChannels,
            interleaved: true
        ) else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Failed to create target audio format")
        }

        // Read source file into a float buffer first (AVAudioFile requires float for processing)
        let sourceFormat = audioFile.processingFormat
        let sourceLength = audioFile.length
        guard sourceLength > 0, let sourceFrameCount = AVAudioFrameCount(exactly: sourceLength) else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Invalid audio frame count")
        }

        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceFrameCount) else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Failed to create source buffer")
        }

        try audioFile.read(into: sourceBuffer)

        // Convert to target format using AVAudioConverter
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Failed to create audio converter from \(sourceFormat) to \(targetFormat)")
        }

        // Calculate target frame count based on sample rate ratio
        let sampleRateRatio = targetSampleRate / sourceFormat.sampleRate
        let targetFrameCount = AVAudioFrameCount(Double(sourceFrameCount) * sampleRateRatio)

        guard let targetBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: targetFrameCount) else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Failed to create target buffer")
        }

        var conversionError: NSError?
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        let status = converter.convert(to: targetBuffer, error: &conversionError, withInputFrom: inputBlock)

        if let error = conversionError {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Audio conversion failed: \(error.localizedDescription)")
        }

        guard status != .error else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Audio conversion returned error status")
        }

        // Extract Int16 PCM data from buffer
        guard let int16Data = targetBuffer.int16ChannelData else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Failed to get Int16 channel data from converted buffer")
        }

        let frameCount = Int(targetBuffer.frameLength)
        let byteCount = frameCount * MemoryLayout<Int16>.size
        let data = Data(bytes: int16Data[0], count: byteCount)

        let duration = Double(frameCount) / targetSampleRate

        return DecodedAudio(
            data: data,
            sampleRate: Int(targetSampleRate),
            duration: duration
        )
    }

    private static func readRecoveryPCM(_ fileURL: URL) throws -> Data {
        try Task.checkCancellation()
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw StorageError.fileReadFailed(path: fileURL.path, underlying: "Could not open recovery audio")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(RecordingPCM.maximumFileBytes)).contains(info.st_size) else {
            throw ExactAudioDecodeError.invalidInput
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try file.read(upToCount: Int(info.st_size) + 1) ?? Data()
        guard bytes.count == info.st_size else { throw ExactAudioDecodeError.invalidInput }
        return bytes
    }
}
