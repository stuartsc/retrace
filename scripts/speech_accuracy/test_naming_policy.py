"""Synthetic aggregate receipts exercise gating arithmetic. They do not qualify a speaker."""
import copy
import unittest

from audio_worker.contract import naming_fingerprint
from speech_accuracy.naming_policy import TRACK_ROUTES, make_policy
from speech_accuracy.score import InputError


class NamingPolicyTests(unittest.TestCase):
    def report(self):
        observations = {"missing_results": 0, "names": {
            "open_set_precision": {"numerator": 75, "denominator": 76},
            "enrolled_recall": {"numerator": 75, "denominator": 100},
            "supported_turn_recall": {"numerator": 75, "denominator": 100},
            "unknown_false_claim_rate": {"numerator": 1, "denominator": 6}}}
        return {"reference_kind": "human-held-out", "name_basis": "offline_fixed_threshold",
                "name_threshold": .93, "model_and_enrolment_fingerprint": "a"*64,
                "capture_routes": {s: {r: copy.deepcopy(observations) for r in routes} for s, routes in TRACK_ROUTES.items()}}

    def test_route_failure_does_not_promote_unmeasured_or_unrelated_sources(self):
        report = self.report()
        self.assertEqual(len(make_policy(report)["profiles"]), 2)
        report["capture_routes"]["microphone"]["wideband_microphone"]["names"]["open_set_precision"]["denominator"] = 79
        self.assertEqual([p["source"] for p in make_policy(report)["profiles"]], ["system"])
        report["capture_routes"]["system"]["unreported"]["names"]["enrolled_recall"]["denominator"] = 101
        self.assertEqual(make_policy(report)["profiles"], [])

    def test_a_passing_name_claim_on_a_single_sample_does_not_name_a_whole_turn(self):
        report = self.report()
        for cohorts in report["capture_routes"].values():
            for row in cohorts.values():
                row["names"].update(open_set_precision={"numerator": 1, "denominator": 1},
                                    enrolled_recall={"numerator": 1, "denominator": 1},
                                    supported_turn_recall={"numerator": 0, "denominator": 1})
        self.assertEqual(make_policy(report)["profiles"], [])

    def test_unlabelled_authored_and_missing_provenance_cannot_be_promoted(self):
        for key, value in (("reference_kind","authored"), ("model_and_enrolment_fingerprint",None),
                           ("name_threshold",None), ("name_basis","worker_abstains")):
            with self.subTest(key=key), self.assertRaises(InputError):
                make_policy(self.report() | {key:value})
        report = self.report()
        del report["capture_routes"]["system"]["voip"]
        report["capture_routes"]["microphone"]["wideband_microphone"]["names"]["unknown_false_claim_rate"]["denominator"] = 0
        self.assertEqual(make_policy(report)["profiles"], [])

    def test_reference_set_is_part_of_worker_and_report_identity(self):
        result = {"models": {"embedding":"test"}}
        a = naming_fingerprint(result | {"voiceLibraryFingerprint":"0"*64})
        self.assertNotEqual(a, naming_fingerprint(result))
        self.assertNotEqual(a, naming_fingerprint(result | {"voiceLibraryFingerprint":"1"*64}))
        self.assertNotEqual(a, naming_fingerprint({"models":{"embedding":"changed"}, "voiceLibraryFingerprint":"0"*64}))
