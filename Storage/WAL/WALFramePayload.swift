import Compression
import Foundation
import Shared

/// How one frame's pixels are stored in `frames.bin`.
///
/// A payload of exactly bytesPerRow * height bytes is the raw pixels, as every earlier
/// version wrote them. Any other size must carry the signature and unpack to exactly the
/// raw size: damage must never turn a short payload into a purported raw frame.
/// LZ4 is lossless, which matters because OCR reads unfinished frames from here.
enum WALFramePayload {
    static let signature = Data("RWZ4".utf8)
    // Supports an 8K BGRA frame, with a hard bound against corrupt allocation sizes.
    static let maximumFrameBytes: UInt64 = 256 * 1024 * 1024

    /// Size of the raw pixels a header describes, or nil when no BGRA frame can match it.
    static func rawSize(width: UInt32, height: UInt32, bytesPerRow: UInt32, dataSize: UInt32) -> UInt64? {
        guard width > 0, height > 0, UInt64(bytesPerRow) >= UInt64(width) * 4 else { return nil }
        let rawSize = UInt64(bytesPerRow) * UInt64(height)
        if UInt64(dataSize) == rawSize { return rawSize }
        // Compression is only kept when it saves space, so anything larger is damage.
        guard UInt64(dataSize) > UInt64(signature.count), UInt64(dataSize) < rawSize,
              rawSize <= maximumFrameBytes else { return nil }
        return rawSize
    }

    /// The signed LZ4 payload, or nil when the frame must be written raw because
    /// compression failed or would not make it smaller.
    static func compress(_ frame: CapturedFrame) -> Data? {
        let rawSize = frame.imageData.count
        guard rawSize == frame.bytesPerRow * frame.height, rawSize > signature.count + 1,
              UInt64(rawSize) <= maximumFrameBytes, let buffer = malloc(rawSize - 1) else { return nil }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        signature.copyBytes(to: bytes, count: signature.count)
        let packed = frame.imageData.withUnsafeBytes { raw in
            compression_encode_buffer(bytes + signature.count, rawSize - 1 - signature.count,
                                      raw.bindMemory(to: UInt8.self).baseAddress!, rawSize, nil, COMPRESSION_LZ4)
        }
        guard packed > 0 else {
            free(buffer)
            return nil
        }
        return Data(bytesNoCopy: buffer, count: signature.count + packed, deallocator: .free)
    }

    /// The exact original pixels. `rawSize` must come from `rawSize(width:height:bytesPerRow:dataSize:)`.
    static func pixels(from payload: Data, rawSize: UInt64, path: String) throws -> Data {
        if UInt64(payload.count) == rawSize { return payload }
        guard payload.starts(with: signature) else { throw damage("Unknown WAL pixel format", path) }
        // One spare byte shows a payload that would unpack to more than the raw size.
        guard let buffer = malloc(Int(rawSize) + 1) else { throw damage("No memory to unpack a WAL frame", path) }
        let unpacked = payload.withUnsafeBytes { packed in
            compression_decode_buffer(buffer.assumingMemoryBound(to: UInt8.self), Int(rawSize) + 1,
                                      packed.bindMemory(to: UInt8.self).baseAddress! + signature.count,
                                      payload.count - signature.count, nil, COMPRESSION_LZ4)
        }
        guard unpacked == Int(rawSize) else {
            free(buffer)
            throw damage("Compressed WAL frame unpacked to \(unpacked) bytes, expected \(rawSize)", path)
        }
        return Data(bytesNoCopy: buffer, count: unpacked, deallocator: .free)
    }

    private static func damage(_ detail: String, _ path: String) -> StorageError {
        .fileReadFailed(path: path, underlying: detail)
    }
}
