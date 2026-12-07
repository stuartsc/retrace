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
        var evidence = [VoiceMarkerRuleStamp: [Date: [SampleSlice]]]()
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
            for span in spans {
                let source = span.source
                guard source.recordingGeneration == clock.recordingGeneration, source.continuityID == clock.continuityID,
                      CompanionWire.sameWireDate(source.approximateOrigin, clock.approximateOrigin) else { continue }
                for range in ranges {
                    let start = max(source.startSample, range.lowerBound)
                    let end = min(source.startSample + source.sampleCount, range.upperBound)
                    guard start < end else { continue }
                    let slice = SampleSlice(range: start..<end, manifest: manifest.id)
                    for stamp in span.rules { evidence[stamp, default: [:]][source.approximateOrigin, default: []].append(slice) }
                }
            }
        }
        guard !evidence.isEmpty else { return }
        let sources = evidence.mapValues { $0.mapValues { $0.sorted { $0.range.lowerBound < $1.range.lowerBound } } }
        let rules = try await enabledRules(markers).filter { sources[VoiceMarkerRuleStamp($0)] != nil }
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
                    guard let clocks = sources[stamp], clocks.count == 1, let (origin, slices) = clocks.first,
                          let ids = coveringManifests(range, slices) else { continue }
                    let anchor = SpokenMarkerAnchor(nativeStoreID: request.sourceStoreID, recordingGeneration: clock.recordingGeneration,
                        continuityID: clock.continuityID, startSample: range.lowerBound, endSample: range.upperBound,
                        approximateOrigin: origin, timingPrecision: .phraseAligned)
                    do {
                        _ = try await markers.recoverQualityMarker(.init(anchor: anchor, rule: phrase.rule, phrase: phrase.phrase, manifestIDs: ids))
                    } catch ContextStoreError.markerNotFound {
                        // A concurrent privacy hold can withhold this marker independently of other admitted turns.
                        continue
                    } catch ContextStoreError.confirmedAnchorConflict { continue }
                    next[phrase.rule.id] = end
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

    private struct SampleSlice {
        let range: Range<Int64>
        let manifest: UUID
    }

    private static func coveringManifests(_ target: Range<Int64>, _ slices: [SampleSlice]) -> [UUID]? {
        var end = target.lowerBound
        var used = Set<UUID>()
        for slice in slices {
            let range = slice.range
            if range.lowerBound > end { break }
            guard range.upperBound > end else { continue }
            used.insert(slice.manifest)
            end = range.upperBound
            if end >= target.upperBound { return Array(used) }
        }
        return nil
    }
}
