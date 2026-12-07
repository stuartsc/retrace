import Foundation
import Shared

/// Read from the signed release. Worker-reported names alone can only be suggestions.
struct CompanionNamingCalibration: Decodable {
    struct Profile: Decodable {
        let source: String
        let fingerprint: String
        let threshold: Double
        let cohorts: [Cohort]
    }
    struct Cohort: Decodable {
        let route: String
        let correct: Int
        let predictions: Int
        let eligible: Int
        let supportedTurns: Int
        let scoredTurns: Int
        let unknownFalseNames: Int
        let unknown: Int

        var passes: Bool {
            guard (1...1_000_000_000).contains(predictions), (1...1_000_000_000).contains(eligible),
                  (1...1_000_000_000).contains(unknown), (0...min(eligible, predictions)).contains(correct),
                  scoredTurns == eligible, (0...correct).contains(supportedTurns),
                  (0...unknown).contains(unknownFalseNames) else { return false }
            return correct * 100 >= predictions * 98 && supportedTurns * 100 >= scoredTurns * 75
        }
    }
    let version: Int
    let profiles: [Profile]

    static let shipped: Self? = {
        let packaged = Bundle.main.url(forResource: "Retrace_Retrace", withExtension: "bundle").flatMap(Bundle.init(url:))
        guard let url = (packaged ?? .main).url(forResource: "SpeakerNamingCalibration", withExtension: "json"),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16_384,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }()

    func admits(_ turn: CompanionSpeakerTurn, source: AudioSource, fingerprint: String) -> Bool {
        measuredPrecision(for: turn, source: source, fingerprint: fingerprint) != nil
    }

    /// The lowest observed open-set precision in the accepted cohorts, not a per-person probability.
    func measuredPrecision(for turn: CompanionSpeakerTurn, source: AudioSource, fingerprint: String) -> Double? {
        guard version == 1, profiles.count <= 2, source.isNativeCaptureTrack, fingerprint.utf8.count == 64,
              turn.speakerStatus == .suggested, turn.candidateName != nil, turn.personID != nil,
              let score = turn.similarity, score.isFinite else { return nil }
        let candidates = profiles.filter { $0.source == source.rawValue && $0.fingerprint == fingerprint }
        guard candidates.count == 1, let p = candidates.first, (-1...1).contains(p.threshold),
              score >= p.threshold, p.cohorts.count <= 5, p.cohorts.allSatisfy(\.passes) else { return nil }
        let measured = Set(p.cohorts.map(\.route))
        let required: Set<String> = source == .microphone ? ["wideband_microphone", "narrowband_bluetooth", "unreported"] : ["voip", "unreported"]
        guard measured.count == p.cohorts.count, required.isSubset(of: measured) else { return nil }
        return p.cohorts.map { Double($0.correct) / Double($0.predictions) }.min()
    }
}
