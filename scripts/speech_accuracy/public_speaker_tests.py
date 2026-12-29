"""Small denominator and clock checks for the public speaker experiment."""

from tempfile import TemporaryDirectory
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
import wave

import public_speaker_eval as evaluator
from public_speaker_eval import ROUTES, account, frame_count, recording, scored_segments, source_rows, summarise
from speech_accuracy.score import RATE, Span, Totals, Turn


class FakeEnrollmentBackend:
    def __init__(self, unusable=None, embeddings=None):
        self.calls = []
        self.unusable = unusable
        self.embeddings = {} if embeddings is None else embeddings

    def transcribe(self, wav, duration):
        name, route = wav.read_text().splitlines()
        self.calls.append((name, route))
        coordinate = ROUTES.index(route)
        vector = tuple(float(i == coordinate) for i in range(256))
        self.clean_embeddings = (
            self.embeddings if (name, route) == self.unusable else {"A": (0, RATE, vector)}
        )


class PublicSpeakerChecks(unittest.TestCase):
    def test_disjoint_enrolment_and_fixed_download(self):
        spec, files = source_rows()
        self.assertEqual(35, len(files))
        self.assertEqual(6_542_614, sum(row["length"] for row, _, _ in files.values()))
        self.assertEqual(6, sum(enrol for _, _, enrol in files.values()))
        self.assertEqual(12, sum(person in spec["unknown_speakers"] for _, person, _ in files.values()))
        self.assertFalse(any(enrol for _, person, enrol in files.values() if person in spec["unknown_speakers"]))

    def collect_enrolment(self, files, backend, mode):
        def render(source, destination, route):
            destination.write_text(f"{source.name}\n{route}\n")

        with TemporaryDirectory() as directory:
            with patch.object(evaluator, "recording", side_effect=render), patch.object(
                evaluator, "frame_count", return_value=RATE
            ):
                return evaluator.enrolment_vectors(backend, Path(directory), files, mode)

    def test_experiment_enrols_exactly_two_representations_of_each_original(self):
        _, files = source_rows()
        backend = FakeEnrollmentBackend()
        vectors, independent = self.collect_enrolment(files, backend, "studio-plus-phone")

        names = [name for name, (_, _, enrol) in files.items() if enrol]
        self.assertEqual([(name, route) for name in names for route in ROUTES[:2]], backend.calls)
        self.assertEqual({"p326": 3, "p374": 3}, dict(independent))
        self.assertEqual({"p326": 6, "p374": 6}, {person: len(rows) for person, rows in vectors.items()})
        for rows in vectors.values():
            self.assertEqual([(1.0, 0.0), (0.0, 1.0)] * 3, [vector[:2] for vector in rows])

    def test_legacy_studio_uses_available_clean_samples(self):
        _, files = source_rows()
        backend = FakeEnrollmentBackend(("p326_002_mic1.flac", ROUTES[0]))
        vectors, independent = self.collect_enrolment(files, backend, "studio")

        self.assertEqual([ROUTES[0]] * 6, [route for _, route in backend.calls])
        self.assertEqual({"p326": 2, "p374": 3}, dict(independent))
        self.assertEqual([2, 3], sorted(len(rows) for rows in vectors.values()))

    def test_failed_conversion_leaves_preexisting_audio_alone(self):
        _, files = source_rows()
        with TemporaryDirectory() as directory, patch.object(evaluator, "recording", side_effect=OSError):
            root = Path(directory)
            existing = root / "turn.wav"
            existing.write_bytes(b"held out")
            with self.assertRaises(OSError):
                evaluator.enrolment_vectors(FakeEnrollmentBackend(), root, files, "studio-plus-phone")
            self.assertEqual(existing.read_bytes(), b"held out")

    def test_experiment_rejects_an_unusable_representation_on_either_route(self):
        _, files = source_rows()
        name = "p374_004_mic1.flac"
        for route in ROUTES[:2]:
            for embeddings in ({}, {"A": (0, RATE, (float("nan"),) * 256)},
                               {"A": (0, RATE, (1.0,) * 256), "B": (0, RATE, (1.0,) * 256)}):
                with self.subTest(route=route, embeddings=len(embeddings)):
                    backend = FakeEnrollmentBackend((name, route), embeddings)
                    with self.assertRaisesRegex(ValueError, f"{name}.*{route}"):
                        self.collect_enrolment(files, backend, "studio-plus-phone")

    def test_experiment_rejects_changed_original_files_before_enrolment(self):
        _, files = source_rows()
        original = "p326_002_mic1.flac"
        row, person, _ = files[original]
        replacement = next(name for name, (_, speaker, enrol) in files.items()
                           if speaker == person and not enrol)
        changed_files = [
            {**files, original: ({**row, "sha256": "0" * 64}, person, True)},
            {**files, original: (row, person, False),
             replacement: (files[replacement][0], person, True)},
        ]
        for changed in changed_files:
            backend = FakeEnrollmentBackend()
            with self.assertRaisesRegex(ValueError, "fixed enrolment"):
                self.collect_enrolment(changed, backend, "studio-plus-phone")
            self.assertEqual([], backend.calls)

    def test_cli_passes_enrolment_mode_to_sandbox_and_inner_evaluation(self):
        for options, mode in (([], "studio"), (["--enrolment-mode", "studio-plus-phone"], "studio-plus-phone")):
            with self.subTest(mode=mode):
                with patch.object(sys, "argv", ["eval", "--outlook-code", "/tmp/outlook", *options]), \
                     patch.object(evaluator, "available"), patch.object(evaluator, "prepare"), \
                     patch.object(evaluator.subprocess, "run") as sandbox:
                    evaluator.main()
                command = sandbox.call_args.args[0]
                self.assertIn("/usr/bin/sandbox-exec", command)
                self.assertEqual(mode, command[command.index("--enrolment-mode") + 1])

                with patch.object(sys, "argv", ["eval", "--evaluate", "/tmp/scratch", *options]), \
                     patch.object(evaluator, "evaluate", return_value={}) as evaluate, patch("builtins.print"):
                    evaluator.main()
                evaluate.assert_called_once_with(Path("/tmp/scratch"), mode)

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
