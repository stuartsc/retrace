import Darwin
import Foundation

/// The boot session is part of the identity: a monotonic number from another boot cannot select audio.
public struct AudioPrivacyInstant: Codable, Equatable, Sendable {
    public let boot: UUID
    public let nanos: UInt64
    public let date: Date
    public init(boot: UUID, nanos: UInt64, date: Date) { self.boot = boot; self.nanos = nanos; self.date = date }

    public static let bootID: UUID? = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, (1...256).contains(size) else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0, bytes.last == 0 else { return nil }
        return UUID(uuidString: String(cString: bytes))
    }()

    public static func now() -> Self? {
        guard let bootID else { return nil }
        let first = AudioCaptureClock.nowNanos(), date = Date(), last = AudioCaptureClock.nowNanos()
        guard last >= first else { return nil }
        return .init(boot: bootID, nanos: first + (last - first)/2, date: date)
    }
}

public struct AudioPrivacySampleMap: Codable, Equatable, Sendable {
    public struct Packet: Codable, Equatable, Sendable {
        public let frame: Int64
        public let count: Int64
        public let nanos: UInt64
        public let uncertainty: UInt64
        public init(frame: Int64, count: Int64, nanos: UInt64, uncertainty: UInt64) {
            self.frame = frame; self.count = count; self.nanos = nanos; self.uncertainty = uncertainty
        }
    }
    public let boot: UUID
    public let packets: [Packet]
    public init(boot: UUID, packets: [Packet]) { self.boot = boot; self.packets = packets }

    /// At 16 kHz one sample is exactly 62,500 ns. Both extremes of each measured bracket must
    /// select the same sample. A missing packet, clock reversal, or uncertain cutoff remains pending.
    public func frames(in interval: Range<UInt64>, boot expectedBoot: UUID, frameCount: Int64) -> Range<Int64>? {
        guard boot == expectedBoot, !interval.isEmpty, !packets.isEmpty, packets.count <= 4096,
              (1...1_920_000).contains(frameCount) else { return nil }
        let tick: UInt64 = 62_500
        var next: Int64 = 0, lastStart: UInt64?, cut: Range<Int64>?
        func index(_ value: UInt64, origin: UInt64, count: Int64) -> Int64 {
            if value <= origin { return 0 }
            let delta = value - origin
            return Int64(min(UInt64(count), delta/tick + (delta % tick == 0 ? 0 : 1)))
        }
        for p in packets {
            guard p.frame == next, next < frameCount, (1...(frameCount-next)).contains(p.count), p.uncertainty <= 10_000_000,
                  p.nanos >= p.uncertainty, p.nanos <= UInt64.max - p.uncertainty,
                  lastStart.map({ p.nanos > $0 }) ?? true else { return nil }
            let earliest = p.nanos - p.uncertainty, latest = p.nanos + p.uncertainty
            let lo = index(interval.lowerBound, origin: earliest, count: p.count)
            let hi = index(interval.upperBound, origin: earliest, count: p.count)
            guard lo == index(interval.lowerBound, origin: latest, count: p.count),
                  hi == index(interval.upperBound, origin: latest, count: p.count) else { return nil }
            if lo < hi {
                let portion = (next + lo)..<(next + hi)
                guard cut.map({ $0.upperBound == portion.lowerBound }) ?? true else { return nil }
                cut = (cut?.lowerBound ?? portion.lowerBound)..<portion.upperBound
            }
            lastStart = p.nanos; next += p.count
        }
        guard next == frameCount else { return nil }
        return cut ?? 0..<0
    }

    public func retaining(_ spans: [Range<Int64>]) -> Self? {
        var kept: [Packet] = [], next: Int64 = 0
        for span in spans {
            for packet in packets {
                guard packet.frame >= 0, packet.count > 0, packet.frame <= Int64.max - packet.count else { return nil }
                let lo = max(span.lowerBound, packet.frame), hi = min(span.upperBound, packet.frame + packet.count)
                guard lo < hi else { continue }
                guard lo - packet.frame <= 1_920_000 else { return nil }
                let advance = UInt64(lo - packet.frame) * 62_500
                guard packet.nanos <= UInt64.max - advance else { return nil }
                kept.append(.init(frame: next, count: hi-lo, nanos: packet.nanos + advance, uncertainty: packet.uncertainty))
                next += hi-lo
            }
        }
        return .init(boot: boot, packets: kept)
    }
}

extension AudioPrivacySampleMap {
    private enum Keys: String, CodingKey { case boot, data }
    public func encode(to encoder: Encoder) throws {
        var bytes = Data(), previous: UInt64 = 0
        guard packets.count <= 4096 else { throw EncodingError.invalidValue(packets.count, .init(codingPath: [], debugDescription: "Packet limit")) }
        func append(_ value: UInt64) {
            var n = value
            while n >= 128 { bytes.append(UInt8(n & 127) | 128); n >>= 7 }
            bytes.append(UInt8(n))
        }
        for p in packets {
            guard p.frame >= 0, p.frame <= 1_920_000, p.count > 0, p.count <= 1_920_000, p.nanos >= previous else {
                throw EncodingError.invalidValue(p.frame, .init(codingPath: [], debugDescription: "Invalid packet map"))
            }
            append(UInt64(p.frame)); append(UInt64(p.count)); append(p.nanos - previous); append(p.uncertainty)
            previous = p.nanos
        }
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(boot, forKey: .boot); try container.encode(bytes, forKey: .data)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let boot = try container.decode(UUID.self, forKey: .boot), bytes = try container.decode(Data.self, forKey: .data)
        func invalid() -> DecodingError { .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid packet clock map")) }
        guard bytes.count <= 49_152 else { throw invalid() }
        var offset = 0
        func read() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard offset < bytes.count else { throw invalid() }
                let b = bytes[offset]; offset += 1
                guard shift < 63 || b <= 1 else { throw invalid() }
                value |= UInt64(b & 127) << shift
                if b < 128 { return value }
            }
            throw invalid()
        }
        var prior: UInt64 = 0, result: [Packet] = []
        while offset < bytes.count {
            let frame = try read(), count = try read(), delta = try read(), uncertainty = try read()
            guard result.count < 4096, frame <= 1_920_000, (1...1_920_000).contains(count), prior <= UInt64.max - delta else { throw invalid() }
            prior += delta
            result.append(.init(frame: Int64(frame), count: Int64(count), nanos: prior, uncertainty: uncertainty))
        }
        self.init(boot: boot, packets: result)
    }
}
