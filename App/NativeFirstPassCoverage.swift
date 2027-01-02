import Foundation
import Shared

/// Ordered native-result ledger. Only explicit native finalization advances
/// coverage; a result's text range, wall time or absence of words never does.
struct NativeFirstPassCoverage {
    private var source: LiveAudioSampleIdentity?
    private var lowerBound: Int64 = 0
    private(set) var finalizedThrough: Int64 = 0
    private var spans: [VoiceRecognitionUpdate] = []

    mutating func reset() { self = .init() }
    mutating func receive(_ event: VoiceRecognitionEvent) throws {
        switch event {
        case .ready: return
        case .discontinuity: reset(); throw VoiceRecognitionError.discontinuity
        case .update(let update):
            guard update.source.isValid, update.startSample >= update.source.startSample,
                  update.endSample > update.startSample, update.text.utf8.count <= 8_192 else {
                reset(); throw VoiceRecognitionError.invalidInput
            }
            if let source {
                guard sameSource(source, update.source) else { reset(); throw VoiceRecognitionError.discontinuity }
            } else {
                source = update.source; lowerBound = update.source.startSample; finalizedThrough = lowerBound
            }
            // Even a partially settled span (or a previously silent interval)
            // cannot be rewritten after a covered batch may have consumed it.
            if update.startSample < finalizedThrough {
                guard spans.contains(where: { $0.startSample == update.startSample &&
                    $0.endSample == update.endSample && $0.text == update.text && $0.tokens == update.tokens }) else {
                    reset(); throw VoiceRecognitionError.invalidInput
                }
            }
            guard !update.isCueOverlappingProtectedWords(in: spans) else { return }
            spans.removeAll { Self.overlaps($0, update) }
            spans.append(update); spans.sort { $0.startSample < $1.startSample }
            while spans.count > 128 { lowerBound = max(lowerBound, spans.removeFirst().endSample) }
        case .finalized(let generation, let continuity, let through):
            guard let source, source.recordingGeneration == generation, source.continuityID == continuity,
                  through >= finalizedThrough else { return }
            finalizedThrough = through
            lowerBound = max(lowerBound, through - 16_000 * 60)
            spans.removeAll { $0.endSample < lowerBound }
        }
    }

    /// Determine when waiting longer cannot produce an intact answer. This
    /// never grants permission, advances coverage, or publishes partial text.
    func unavailableReason(for batch: NativeFirstPassBatch) -> NativeDraftReceipt.Lookup? {
        let request = batch.range.source
        guard let source else { return nil }
        guard sameSource(source, request), request.startSample >= lowerBound else { return .intervalGap }
        let start = request.startSample, end = start + request.sampleCount
        if end <= finalizedThrough { return result(for: batch) == nil ? .unsliceable : nil }

        // The five-second overlap can start inside a sealed speech update.
        // An acknowledgement of the following tail cannot repair that cut.
        guard start < finalizedThrough,
              let crossing = spans.first(where: { $0.startSample < start && $0.endSample > start }),
              crossing.endSample <= finalizedThrough,
              TranscriptDisplayText.spokenWords(crossing.text) != nil else { return nil }
        guard Self.hasExactTiming(crossing),
              Self.timedSlice(crossing, samples: start..<end, cues: Self.soundLabels(in: crossing.text)) != nil
        else { return .unsliceable }
        return nil
    }

    func covers(_ batch: NativeFirstPassBatch) -> Bool {
        let request = batch.range.source
        guard let source, sameSource(source, request) else { return false }
        return request.startSample >= lowerBound && request.startSample + request.sampleCount <= finalizedThrough
    }

    func result(for batch: NativeFirstPassBatch) -> NativeFirstPassText? {
        result(for: batch, requiresTimedSpeech: false)
    }

    func lateResult(for batch: NativeFirstPassBatch) -> NativeFirstPassText? {
        result(for: batch, requiresTimedSpeech: true)
    }

    private func result(for batch: NativeFirstPassBatch, requiresTimedSpeech: Bool) -> NativeFirstPassText? {
        guard covers(batch) else { return nil }
        let request = batch.range.source, start = request.startSample, end = start + request.sampleCount
        var pieces: [String] = []
        var recognisedRanges: [Range<Int64>] = []
        var nativeUpdates: [Range<Int64>] = []
        for span in spans where span.startSample < end && span.endSample > start {
            // Keep decoder events in the ledger for exact replay checks. Only
            // spoken text can contribute words or coverage to a saved draft.
            guard TranscriptDisplayText.spokenWords(span.text) != nil else { continue }
            let whole = span.startSample >= start && span.endSample <= end
            let cues = Self.soundLabels(in: span.text)
            if whole && cues.isEmpty {
                pieces.append(span.text)
                recognisedRanges.append(span.startSample..<span.endSample)
            } else if Self.hasExactTiming(span) {
                guard let slice = Self.timedSlice(span, samples: start..<end, cues: cues) else { return nil }
                guard let words = slice.text else { continue }
                pieces.append(words)
                if whole { nativeUpdates.append(span.startSample..<span.endSample) }
                recognisedRanges.append(contentsOf: slice.ranges)
            } else {
                // We can replace this exact native update but cannot say
                // which part was speech, or safely split it across batches.
                guard whole, !requiresTimedSpeech else { return nil }
                guard Self.hasSpeech(span.text, at: 0, excluding: cues) else { continue }
                pieces.append(span.text)
                nativeUpdates.append(span.startSample..<span.endSample)
            }
        }
        let text = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 32_768 else { return nil }
        if requiresTimedSpeech {
            guard !text.isEmpty, !recognisedRanges.isEmpty, recognisedRanges.count <= 128 else { return nil }
        }
        // Complete update identities are bounded by the ledger independently
        // of the number of timed runs supplied by the recogniser.
        return .init(batch: batch, text: text, recognisedRanges: recognisedRanges.count <= 128 ? recognisedRanges : [],
                     nativeUpdateRanges: nativeUpdates)
    }

    /// A recogniser handoff must obey the same text and timing boundaries
    /// as a saved recording. Never make the tail of a sound label into words.
    static func canCut(_ span: VoiceRecognitionUpdate, at boundary: Int64) -> Bool {
        guard hasExactTiming(span) else { return false }
        var offset = 0
        for run in span.tokens {
            if run.startSample >= boundary { break }
            guard run.endSample <= boundary else { return false }
            offset += run.text.utf16.count
        }
        return !soundLabels(in: span.text).rangeView.contains {
            $0.lowerBound < offset && offset < $0.upperBound
        }
    }

    private static func hasExactTiming(_ span: VoiceRecognitionUpdate) -> Bool {
        guard !span.tokens.isEmpty, span.tokens.count <= 2_048 else { return false }
        var previous = span.startSample
        for run in span.tokens {
            guard run.hasStartBoundary, run.hasEndBoundary, run.startSample >= previous,
                  run.endSample <= span.endSample, run.endSample > run.startSample else { return false }
            previous = run.endSample
        }
        // Offsets below use the original UTF-16 representation, so canonical
        // equivalence alone is insufficient.
        return span.tokens.map(\.text).joined().utf16.elementsEqual(span.text.utf16)
    }

    private static let brackets = try? NSRegularExpression(pattern: #"\[[^\[\]]*\]|\([^()]*\)"#)

    private static func soundLabels(in text: String) -> IndexSet {
        var labels = IndexSet()
        guard text.contains("[") || text.contains("("), let brackets else { return labels }
        let string = text as NSString
        for match in brackets.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            if TranscriptDisplayText.spokenWords(string.substring(with: match.range)) == nil {
                labels.insert(integersIn: match.range.location..<NSMaxRange(match.range))
            }
        }
        return labels
    }

    private static func hasSpeech(_ text: String, at start: Int, excluding cues: IndexSet) -> Bool {
        let bounds = start..<(start + text.utf16.count)
        guard cues.intersects(integersIn: bounds) else { return TranscriptDisplayText.spokenWords(text) != nil }
        let characters = IndexSet(integersIn: bounds).subtracting(cues)
        return characters.rangeView.contains { segment in
            let range = NSRange(location: segment.lowerBound - start, length: segment.count)
            return TranscriptDisplayText.spokenWords((text as NSString).substring(with: range)) != nil
        }
    }

    /// A single label can occupy several native runs. Find its complete extent
    /// before slicing so a fragment such as "sic]" never counts as speech.
    private static func timedSlice(_ span: VoiceRecognitionUpdate, samples: Range<Int64>, cues: IndexSet)
        -> (text: String?, ranges: [Range<Int64>])? {
        var offset = 0, first: Int?, last = 0
        var ranges: [Range<Int64>] = []
        for run in span.tokens {
            let start = offset
            offset += run.text.utf16.count
            guard run.startSample < samples.upperBound, run.endSample > samples.lowerBound else { continue }
            guard run.startSample >= samples.lowerBound, run.endSample <= samples.upperBound else { return nil }
            first = first ?? start
            last = offset
            // A run can include the end of a cue and the first spoken word.
            // Only the enclosing audio is known for that word.
            if Self.hasSpeech(run.text, at: start, excluding: cues) {
                ranges.append(run.startSample..<run.endSample)
            }
        }
        guard !ranges.isEmpty, var lower = first else { return (nil, []) }
        for cue in cues.rangeView {
            if cue.lowerBound < lower && lower < cue.upperBound { lower = cue.upperBound }
            if cue.lowerBound < last && last < cue.upperBound { last = cue.lowerBound }
        }
        guard lower < last else { return (nil, []) }
        let text = (span.text as NSString).substring(with: NSRange(location: lower, length: last - lower))
        guard let words = TranscriptDisplayText.spokenWords(text) else { return (nil, []) }
        return (words, ranges)
    }

    private func sameSource(_ lhs: LiveAudioSampleIdentity, _ rhs: LiveAudioSampleIdentity) -> Bool {
        lhs.recordingGeneration == rhs.recordingGeneration && lhs.continuityID == rhs.continuityID &&
        lhs.sampleRate == rhs.sampleRate && lhs.approximateOrigin == rhs.approximateOrigin
    }
    private static func overlaps(_ a: VoiceRecognitionUpdate, _ b: VoiceRecognitionUpdate) -> Bool {
        a.startSample < b.endSample && b.startSample < a.endSample
    }
}
