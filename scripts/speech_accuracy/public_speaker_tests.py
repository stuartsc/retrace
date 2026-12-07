"""Small denominator and clock checks for the public speaker experiment."""

from tempfile import TemporaryDirectory
from pathlib import Path
import unittest
import wave

from public_speaker_eval import ROUTES, account, frame_count, recording, scored_segments, source_rows, summarise
from speech_accuracy.score import RATE, Span, Totals, Turn


class PublicSpeakerChecks(unittest.TestCase):
    def test_disjoint_enrolment_and_fixed_download(self):
        spec, files = source_rows()
        self.assertEqual(35, len(files))
        self.assertEqual(6_542_614, sum(row["length"] for row, _, _ in files.values()))
        self.assertEqual(6, sum(enrol for _, _, enrol in files.values()))
        self.assertEqual(12, sum(person in spec["unknown_speakers"] for _, person, _ in files.values()))
        self.assertFalse(any(enrol for _, person, enrol in files.values() if person in spec["unknown_speakers"]))

    def test_turn_scoring_preserves_unknowns_abstentions_and_partial_coverage(self):
        frames = 4 * RATE
        enrolled = Turn(Span(0, frames), "enrolled", "voice-a", True)
        unknown = Turn(Span(0, frames), "unknown", None, True)
        def result(who, score, end):
            sample = {"turns": [{"cluster": "A", "start": 0, "end": end, "candidateName": who,
                                  "personID": who, "score": score}]}
            return scored_segments(sample, frames)
        totals = Totals()
        account(totals, enrolled, result("voice-a", .8, 1), .65)
        account(totals, enrolled, result("voice-a", .6, 4), .65)
        account(totals, enrolled, [], .65)
        account(totals, unknown, result("voice-a", .7, 4), .65)
        report = summarise(totals)
        self.assertEqual(3, report["eligible_enrolled_turns"])
        expected = {"at_0_55": (2, 3, 1), "at_0_65": (1, 2, 0)}
        for field, (correct, claimed, supported) in expected.items():
            result = report[field]
            self.assertEqual((correct, claimed), (result["open_set_precision"]["numerator"], result["open_set_precision"]["denominator"]))
            self.assertEqual(supported, result["supported_turn_recall"]["numerator"])
            self.assertEqual(1, result["unknown_false_claim_rate"]["numerator"])
            self.assertEqual(1, result["insufficient_correct_coverage"])

    def test_recording_routes_keep_source_sample_count(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            original = root / "signal.wav"
            with wave.open(str(original), "wb") as f:
                f.setparams((1, 2, 16_000, 0, "NONE", "not compressed"))
                f.writeframes(bytes(2 * 48_001))
            for route in ROUTES:
                destination = root / (route + ".wav")
                recording(original, destination, route)
                self.assertLessEqual(abs(frame_count(destination) - 48_001), 2)


if __name__ == "__main__":
    unittest.main()
