import Foundation
import Shared

/// Only compare words that refer to the same converted source samples.
struct AudioWordOverlap {
    let identity: LiveAudioSampleIdentity
    let words: [TranscriptionWord]

    init(identity: LiveAudioSampleIdentity, words: [TranscriptionWord]) {
        self.identity = identity
        let start = Double(identity.sampleCount) / Double(identity.sampleRate) - 5
        self.words = Array(words.filter { $0.end > start }.suffix(96))
    }

    func removingPreviouslySaved(_ current: [TranscriptionWord], identity next: LiveAudioSampleIdentity,
                                 pcm: Data) -> [TranscriptionWord] {
        guard identity.isValid, next.isValid, identity.recordingGeneration == next.recordingGeneration,
              identity.continuityID == next.continuityID, identity.sampleRate == next.sampleRate,
              next.startSample > identity.startSample else { return current }
        let overlapFrames = identity.startSample + identity.sampleCount - next.startSample
        guard overlapFrames == 5 * Int64(next.sampleRate), next.sampleCount >= overlapFrames,
              pcm.count / 2 == next.sampleCount else { return current }
        let offset = Double(next.startSample - identity.startSample) / Double(next.sampleRate)
        let incoming = Array(current.prefix(while: { $0.start < 5 }))
        guard !incoming.isEmpty, incoming.count <= 96, !words.isEmpty else { return current }
        let pause = Self.midpointPause(pcm, rate: next.sampleRate, prior: words, offset: offset, incoming: incoming)
        let reference = words.map { ($0, Self.token($0.word)) }, candidate = incoming.map { ($0, Self.token($0.word)) }
        let width = candidate.count + 1
        // Each match contributes more than all possible time penalties combined.
        // Backtracking guarantees order and that a prior "yes" can only account for one "yes".
        var scores = [Int](repeating: 0, count: (reference.count + 1) * width)
        var matched = [Bool](repeating: false, count: scores.count)
        for (j, ref) in reference.enumerated() {
            let a = ref.0.start - offset, b = ref.0.end - offset
            guard a.isFinite, b.isFinite, b > a else { return current }
            for (i, word) in candidate.enumerated() {
                let k = (j + 1) * width + i + 1
                scores[k] = max(scores[k - 1], scores[k - width])
                let c = word.0.start, d = word.0.end
                guard !ref.1.isEmpty, ref.1 == word.1, c.isFinite, d.isFinite, d > c,
                      min(b, d) > max(a, c) - 0.04, abs(a-c) <= 0.30,
                      pause.map({ ((a+b)/2 < $0) == ((c+d)/2 < $0) }) ?? true else { continue }
                let error = abs((a + b - c - d) / 2)
                guard error <= 0.30 else { continue }
                let aligned = scores[k - width - 1] + 100_000 - Int((error * 1000).rounded())
                if aligned > scores[k] {
                    scores[k] = aligned
                    matched[k] = true
                }
            }
        }
        var j = reference.count, i = candidate.count
        var duplicates = Set<Int>()
        while i > 0 && j > 0 {
            let k = j * width + i
            if matched[k] {
                duplicates.insert(i - 1)
                j -= 1
                i -= 1
            } else if scores[k - width] > scores[k - 1] { j -= 1 } else { i -= 1 }
        }
        return current.enumerated().compactMap { duplicates.contains($0.offset) ? nil : $0.element }
    }

    private static func token(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: .punctuationCharacters).lowercased()
    }

    static func midpointPause(_ pcm: Data, rate: Int, prior: [TranscriptionWord], offset: Double,
                              incoming: [TranscriptionWord]) -> Double? {
        guard rate == 16_000, pcm.count >= rate * 10 else { return nil }
        return pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Double? in
            var best: (time: Double, energy: Int64)?
            let block = rate / 50
            for first in stride(from: 2 * rate - rate / 4, to: 3 * rate + rate / 4, by: block) {
                let middle = Double(first + block / 2) / Double(rate)
                guard !prior.contains(where: { $0.start-offset-0.04 < middle && $0.end-offset+0.04 > middle }),
                      !incoming.contains(where: { $0.start-0.04 < middle && $0.end+0.04 > middle }) else { continue }
                var energy: Int64 = 0
                for i in first..<(first + block) {
                    let value = Int64(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                    energy += value * value
                }
                if best == nil || energy < best!.energy ||
                    (energy == best!.energy && abs(middle-2.5) < abs(best!.time-2.5)) {
                    best = (middle, energy)
                }
            }
            return best?.time
        }
    }
}
