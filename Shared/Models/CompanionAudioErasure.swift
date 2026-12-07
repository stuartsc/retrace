import Foundation

extension CompanionJobRequest {
    public func touchesErasure(from lower: Date, to upper: Date) -> Bool {
        func overlaps(_ start: Date, _ end: Date) -> Bool { start < upper && (start == end ? start >= lower : end > lower) }
        if let context { return overlaps(observedAt,observedAt) || context.evidence.contains { overlaps($0.start,$0.end) } }
        guard let speaker else { return true }
        return [speaker.sourceIdentity,speaker.firstPassSourceIdentity].compactMap { $0 }.contains {
            let lo = $0.approximateOrigin.addingTimeInterval(Double($0.startSample)/Double($0.sampleRate))
            return overlaps(lo,lo.addingTimeInterval(Double($0.sampleCount)/Double($0.sampleRate)))
        }
    }

    /// A receiver may fence an uncertain match. Physically retiring ASR requires coverage of its
    /// complete request and first-pass input, with exact source, recording generations and continuity.
    public func hasErasedSamples(_ ranges: [NativeAudioSampleRange], complete: Bool) -> Bool {
        guard let speaker else { return false }
        let clocks = [speaker.sourceIdentity,speaker.firstPassSourceIdentity].compactMap { $0 }
        func covered(_ clock: LiveAudioSampleIdentity) -> Bool {
            let spans = ranges.filter { $0.nativeStoreID==sourceStoreID && $0.source==speaker.captureTrack &&
                $0.identity.recordingGeneration==clock.recordingGeneration && $0.identity.continuityID==clock.continuityID &&
                $0.identity.sampleRate==clock.sampleRate }.map(\.identity).sorted { $0.startSample < $1.startSample }
            let end=clock.startSample+clock.sampleCount
            var cursor=clock.startSample
            for span in spans {
                let next=span.startSample+span.sampleCount
                if !complete, span.startSample<end && next>clock.startSample { return true }
                if span.startSample>cursor { break }
                cursor=max(cursor,next)
                if complete, cursor>=end { return true }
            }
            return false
        }
        return complete ? clocks.allSatisfy(covered) : clocks.contains(where:covered)
    }
}
