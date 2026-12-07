import Shared
import XCTest
@testable import App

final class CompanionNamingCalibrationTests: XCTestCase {
    func testSourceEnrolmentUnknownsThresholdAndRecallGateNaming() throws {
        let hash = String(repeating: "a", count: 64)
        let turn = CompanionSpeakerTurn(start: 0, end: 4, text: "Fixture", speakerID: "fixture:cluster:A",
            speakerLabel: "Speaker A", speakerStatus: .suggested, candidateName: "Harper",
            personID: "authored", similarity: 0.92)
        let good = ["voip", "unreported"].map { route in
            CompanionNamingCalibration.Cohort(route: route, correct: 75, predictions: 76, eligible: 100, supportedTurns: 75, scoredTurns: 100, unknownFalseNames: 1, unknown: 8)
        }
        func allows(_ cohorts: [CompanionNamingCalibration.Cohort], _ threshold: Double = 0.90,
                    _ source: AudioSource = .system, _ fingerprint: String = String(repeating: "a", count: 64)) -> Bool {
            let policy = CompanionNamingCalibration(version: 1, profiles: [.init(source: "system", fingerprint: hash,
                                                                                threshold: threshold, cohorts: cohorts)])
            return policy.admits(turn, source: source, fingerprint: fingerprint)
        }
        XCTAssertTrue(allows(good))
        XCTAssertFalse(allows(good, 0.93))
        XCTAssertFalse(allows(good, 0.90, .microphone))
        XCTAssertFalse(allows(good, 0.90, .system, String(repeating: "b", count: 64)))
        XCTAssertFalse(allows([good[0]]))
        XCTAssertFalse(allows([good[0], .init(route: "unreported", correct: 74, predictions: 74, eligible: 100, supportedTurns: 74, scoredTurns: 100, unknownFalseNames: 0, unknown: 8)]))
        XCTAssertFalse(allows([good[0], .init(route: "unreported", correct: 75, predictions: 78, eligible: 90, supportedTurns: 75, scoredTurns: 90, unknownFalseNames: 3, unknown: 8)]))
        XCTAssertFalse(allows([good[0], .init(route: "unreported", correct: 75, predictions: 75, eligible: 90, supportedTurns: 75, scoredTurns: 90, unknownFalseNames: 0, unknown: 0)]))
        XCTAssertFalse(allows([good[0], .init(route: "unreported", correct: 1, predictions: 1, eligible: 1,
                                             supportedTurns: 0, scoredTurns: 1, unknownFalseNames: 0, unknown: 1)]))
        XCTAssertFalse(CompanionNamingCalibration(version: 1, profiles: []).admits(turn, source: .system, fingerprint: hash))
    }
}
