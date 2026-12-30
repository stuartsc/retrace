import Foundation

/// Canonical RIFF/WAVE for recordings preserved after an AAC encoder failure.
/// The required RTp1 chunk distinguishes these snapshots from arbitrary WAV input.
enum RecordingPCM {
    private static let headerBytes = 52
    private static let maximumPCMBytes = 960_000 * 2
    static let maximumFileBytes = headerBytes + maximumPCMBytes

    private static let riff = Data("RIFF".utf8)
    private static let wave = Data("WAVE".utf8)
    private static let marker = Data("RTp1".utf8)

    static func identifies(_ bytes: Data) -> Bool {
        bytes.prefix(4) == riff && bytes.dropFirst(8).prefix(4) == wave &&
            bytes.dropFirst(36).prefix(4) == marker
    }

    static func encode(_ pcm: Data) throws -> Data {
        try Task.checkCancellation()
        guard (2...maximumPCMBytes).contains(pcm.count), pcm.count.isMultiple(of: 2) else {
            throw ExactAudioDecodeError.invalidInput
        }
        var bytes = header(pcmBytes: pcm.count)
        bytes.reserveCapacity(headerBytes + pcm.count)
        bytes.append(pcm)
        return bytes
    }

    static func decode(_ bytes: Data, expectedFrames: Int64? = nil) throws -> Data {
        try Task.checkCancellation()
        guard (headerBytes + 2...maximumFileBytes).contains(bytes.count),
              bytes.count.isMultiple(of: 2) else {
            throw ExactAudioDecodeError.invalidInput
        }
        let pcmBytes = bytes.count - headerBytes
        guard bytes.prefix(headerBytes) == header(pcmBytes: pcmBytes) else {
            throw ExactAudioDecodeError.unsupportedFormat
        }
        guard expectedFrames.map({ $0 == Int64(pcmBytes / 2) }) != false else {
            throw ExactAudioDecodeError.frameCountMismatch
        }
        return Data(bytes.dropFirst(headerBytes))
    }

    /// Convert low-byte-first signed 16-bit samples by shifting eight bits left.
    static func canonical24(_ bytes: Data, expectedFrames: Int64) throws -> Data {
        let pcm = try decode(bytes, expectedFrames: expectedFrames)
        let frameCount = pcm.count / 2
        var result = Data(count: frameCount * 3)
        try pcm.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            try result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                for start in stride(from: 0, to: frameCount, by: 8_192) {
                    try Task.checkCancellation()
                    for frame in start..<min(frameCount, start + 8_192) {
                        output[frame * 3] = 0
                        output[frame * 3 + 1] = input[frame * 2]
                        output[frame * 3 + 2] = input[frame * 2 + 1]
                    }
                }
            }
        }
        return result
    }

    // Playback buffers are ordinary untagged WAVs. They cannot be mistaken
    // for the writer's tagged 16-bit recovery files.
    static func playbackWave(_ pcm: Data, bytesPerSample: Int, frames: Int64, range: Range<Int64>) throws -> Data {
        try Task.checkCancellation()
        guard (2...3).contains(bytesPerSample), (1...1_920_000).contains(frames),
              !range.isEmpty, range.lowerBound >= 0, range.upperBound <= frames,
              pcm.count == Int(frames) * bytesPerSample else { throw ExactAudioDecodeError.invalidInput }
        let start = pcm.startIndex + Int(range.lowerBound) * bytesPerSample
        let end = pcm.startIndex + Int(range.upperBound) * bytesPerSample
        var bytes = header(pcmBytes: end - start, bytesPerSample: bytesPerSample, tagged: false)
        bytes.append(pcm[start..<end])
        // RIFF chunks are word aligned. Padding belongs to the container,
        // never to the data chunk or the verified sample count.
        if !(end - start).isMultiple(of: 2) { bytes.append(0) }
        return bytes
    }

    private static func header(pcmBytes: Int, bytesPerSample: Int = 2, tagged: Bool = true) -> Data {
        var bytes = riff
        appendLE(UInt32((tagged ? headerBytes : 44) + pcmBytes + pcmBytes % 2 - 8), to: &bytes)
        bytes.append(wave)
        bytes.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &bytes) // PCM format chunk size
        appendLE(UInt16(1), to: &bytes) // Integer PCM
        appendLE(UInt16(1), to: &bytes) // Mono
        appendLE(UInt32(16_000), to: &bytes)
        appendLE(UInt32(16_000 * bytesPerSample), to: &bytes)
        appendLE(UInt16(bytesPerSample), to: &bytes)
        appendLE(UInt16(8 * bytesPerSample), to: &bytes)
        if tagged {
            bytes.append(marker)
            appendLE(UInt32(0), to: &bytes) // Marker needs no payload
        }
        bytes.append(contentsOf: "data".utf8)
        appendLE(UInt32(pcmBytes), to: &bytes)
        return bytes
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to bytes: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
}
