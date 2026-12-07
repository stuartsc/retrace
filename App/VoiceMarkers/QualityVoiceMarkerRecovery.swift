import Foundation
import Shared

/// Recover literal marker phrases only from published quality wording.
enum QualityVoiceMarkerRecovery {
    static let minimumWordProbability = 0.95

    static func apply(request: CompanionJobRequest, result: CompanionResult, jobID: String, markers: TimelineMarkerService) async throws {
        guard request.kind == .speaker,
              let speaker = request.speaker, speaker.captureTrack == .microphone,
              let enhancement = result.speakerEnrichment, enhancement.captureTrack == .microphone,
              request.processingStage != .repair || enhancement.publishedStage(for: request) == .repair,
              result.sourceStoreID == request.sourceStoreID else { return }
        try request.validate()
        try CompanionWire.validate(result, request: request, id: jobID)
        guard enhancement.turns.contains(where: { $0.speakerStatus != .overlap && $0.words?.isEmpty == false }) else { return }
        let clock = speaker.sourceIdentity
        let manifests = try await markers.audioManifests(intersecting: .init(nativeStoreID: request.sourceStoreID, source: .microphone, identity: clock), limit: 100)
        var material: [(manifest: AudioMediaManifest, ranges: [Range<Int64>], spans: [VoiceMarkerCaptureSpan])] = []
        var stamps = Set<VoiceMarkerRuleStamp>()
        for manifest in manifests {
            let slices = speaker.media.filter { $0.mediaID == CompanionController.mediaID(manifest) && $0.sha256 == manifest.sha256 }
            guard !slices.isEmpty else { continue }
            let spans = try await markers.recoveryCaptureSpans(for: manifest.id)
            guard !spans.isEmpty else { continue }
            let ranges = slices.compactMap { slice -> Range<Int64>? in
                let end = slice.sourceStartSample + slice.countSamples
                let mapped = manifest.sourceRanges.contains { mapping in
                    let s = mapping.source
                    return s.recordingGeneration == clock.recordingGeneration && s.continuityID == clock.continuityID &&
                        CompanionWire.sameWireDate(s.approximateOrigin, clock.approximateOrigin) &&
                        s.startSample <= slice.sourceStartSample && s.startSample + s.sampleCount >= end &&
                        mapping.batchStartSample + slice.sourceStartSample - s.startSample == slice.offsetSamples
                }
                return mapped ? slice.sourceStartSample..<end : nil
            }
            guard ranges.count == slices.count else { continue }
            for span in spans { stamps.formUnion(span.rules) }
            material.append((manifest, ranges.sorted { $0.lowerBound < $1.lowerBound }, spans))
        }
        guard !material.isEmpty, !stamps.isEmpty else { return }
        let rules = try await enabledRules(markers).filter { stamps.contains(VoiceMarkerRuleStamp($0)) }
        guard !rules.isEmpty else { return }
        let phrases = rulePhrases(rules)
        let overlap = overlapIntervals(enhancement.turns)
        for turn in enhancement.turns where turn.speakerStatus != .overlap {
            guard let words = turn.words else { continue }
            let tokens = words.map { word -> String? in
                let values = VoicePhraseMatcher.words(word.text)
                return values.count == 1 && (word.asrProbability ?? 0) >= minimumWordProbability ? values[0] : nil
            }
            var next = [UUID: Int]()
            for i in words.indices {
                try Task.checkCancellation()
                guard let first = tokens[i], let alternatives = phrases[first] else { continue }
                for phrase in alternatives where i >= next[phrase.rule.id, default: 0] {
                    let end = i + phrase.words.count
                    guard end <= words.count, zip(tokens[i..<end], phrase.words).allSatisfy({ $0 == $1 }),
                          zip(words[i..<end], words[(i+1)..<end]).allSatisfy({ $1.start - $0.end <= 1.0 }) else { continue }
                    let startTime = words[i].start, endTime = words[end-1].end
                    guard !intersects(overlap, start: startTime, end: endTime) else { continue }
                    let low = Int64((startTime * 16_000).rounded(.down))
                    let high = Int64((endTime * 16_000).rounded(.up))
                    guard low >= 0, low < high, high <= clock.sampleCount else { continue }
                    let range = (clock.startSample + low)..<(clock.startSample + high)
                    let stamp = VoiceMarkerRuleStamp(phrase.rule)
                    for item in material where covered(range, by: item.ranges) {
                        guard let source = item.spans.first(where: { $0.rules.contains(stamp) &&
                              $0.source.recordingGeneration == clock.recordingGeneration && $0.source.continuityID == clock.continuityID &&
                              CompanionWire.sameWireDate($0.source.approximateOrigin, clock.approximateOrigin) })?.source else { continue }
                        let admitted = item.spans.filter { $0.rules.contains(stamp) && $0.source.recordingGeneration == source.recordingGeneration &&
                            $0.source.continuityID == source.continuityID && $0.source.approximateOrigin == source.approximateOrigin }
                            .map { $0.source.startSample..<($0.source.startSample + $0.source.sampleCount) }.sorted { $0.lowerBound < $1.lowerBound }
                        guard covered(range, by: admitted) else { continue }
                        let anchor = SpokenMarkerAnchor(nativeStoreID: request.sourceStoreID, recordingGeneration: source.recordingGeneration,
                            continuityID: source.continuityID, startSample: range.lowerBound, endSample: range.upperBound,
                            approximateOrigin: source.approximateOrigin, timingPrecision: .phraseAligned)
                        do {
                            _ = try await markers.recoverQualityMarker(.init(anchor: anchor, rule: phrase.rule, phrase: phrase.phrase, manifestID: item.manifest.id))
                        } catch ContextStoreError.markerNotFound {
                            // A concurrent privacy hold can withhold this marker independently of other admitted turns.
                            continue
                        } catch ContextStoreError.confirmedAnchorConflict { continue }
                        next[phrase.rule.id] = end
                        break
                    }
                }
            }
        }
    }

    private struct Phrase {
        let rule: KeywordRule
        let phrase: String
        let words: [String]
    }

    private static func overlapIntervals(_ turns: [CompanionSpeakerTurn]) -> [Range<Double>] {
        guard turns.count > 1 else { return [] }
        var events = [Double: Int]()
        for turn in turns {
            events[turn.start, default: 0] += 1
            events[turn.end, default: 0] -= 1
        }
        var intervals = [Range<Double>](), active = 0, previous = 0.0
        for time in events.keys.sorted() {
            if active > 1 && previous < time { intervals.append(previous..<time) }
            active += events[time] ?? 0
            previous = time
        }
        return intervals
    }

    private static func intersects(_ intervals: [Range<Double>], start: Double, end: Double) -> Bool {
        var lower = 0, upper = intervals.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if intervals[middle].upperBound <= start { lower = middle + 1 } else { upper = middle }
        }
        return lower < intervals.count && intervals[lower].lowerBound < end
    }

    private static func rulePhrases(_ rules: [KeywordRule]) -> [String: [Phrase]] {
        var phrases = [String: [Phrase]]()
        for rule in rules {
            for phrase in [rule.phrase] + rule.aliases {
                let tokens = VoicePhraseMatcher.words(phrase)
                if let first = tokens.first { phrases[first, default: []].append(.init(rule: rule, phrase: phrase, words: tokens)) }
            }
        }
        return phrases.mapValues { $0.sorted { $0.words.count > $1.words.count } }
    }

    private static func enabledRules(_ markers: TimelineMarkerService) async throws -> [KeywordRule] {
        var all: [KeywordRule] = [], after: UUID?
        repeat {
            let page = try await markers.listKeywordRules(afterID: after, limit: 100)
            all += page
            guard all.count <= 128 else { return [] }
            guard page.count == 100 else { break }
            after = page.last?.id
        } while after != nil
        return all.filter(\.enabled)
    }

    private static func covered(_ target: Range<Int64>, by ranges: [Range<Int64>]) -> Bool {
        var end = target.lowerBound
        for range in ranges {
            if range.lowerBound > end { break }
            end = max(end, range.upperBound)
            if end >= target.upperBound { return true }
        }
        return false
    }
}
