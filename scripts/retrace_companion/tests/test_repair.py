import unittest
from retrace_companion.repair import needs_repair, accept_repair, review_reasons


class RepairTests(unittest.TestCase):
    def test_third_pass_only_for_uncertainty(self):
        self.assertFalse(
            needs_repair({"text": "Clear speech", "unplacedWords": 0}, -0.3)
        )
        self.assertTrue(
            needs_repair({"text": "Faint speech", "unplacedWords": 0}, -1.2)
        )
        self.assertTrue(needs_repair({"text": "Words", "unplacedWords": 2}))

    def test_failed_or_critical_change_cannot_replace_good_text(self):
        old = {"text": "Do not pay 125 dollars", "unplacedWords": 1}
        for text in ["", "Pay 125 dollars", "Do not pay 150 dollars"]:
            self.assertFalse(
                accept_repair(old, {"text": text, "unplacedWords": 0}, -2, -0.1)
            )
        self.assertTrue(
            accept_repair(
                old,
                {"text": "Please do not pay 125 dollars", "unplacedWords": 0},
                -2,
                -0.1,
            )
        )

    def test_targeted_disagreement_and_overlap_preserve_critical_words(self):
        quality = {
            "text": "Please approve the payment",
            "unplacedWords": 0,
            "turns": [],
        }
        self.assertTrue(
            needs_repair(quality, -0.4, preview="Please disapprove the payment")
        )
        self.assertFalse(
            needs_repair(quality, -0.4, preview="Please approve the payment")
        )
        self.assertFalse(
            accept_repair(
                quality, dict(quality, text="Please prove the payment"), -1.4, -0.2
            )
        )
        self.assertTrue(needs_repair(quality, -0.4, faint=True))
        quality["turns"] = [
            {"start": 0, "end": 1.4, "cluster": "A"},
            {"start": 1.1, "end": 2, "cluster": "B"},
        ]
        self.assertTrue(needs_repair(quality, -0.4))
        self.assertFalse(
            accept_repair(
                {"text": "", "turns": []},
                {"text": "Thank you", "words": []},
                None,
                -0.3,
            )
        )


    def test_specific_reasons_and_unchanged_retry(self):
        ordinary = {"text": "Send it to Stuart.", "words": [{"asrProbability": .22}], "turns": []}
        self.assertEqual(review_reasons(ordinary, -.4, preview="Send it to Stewart"), ["disagreement", "lowConfidence"])
        self.assertNotIn("disagreement", review_reasons(ordinary, preview="send it to stuart"))
        self.assertFalse(accept_repair(ordinary, dict(ordinary), -2, -.1))

    def test_acoustic_retry_preserves_typographic_negations_spoken_values_and_currency(self):
        for old, changed in (("We can’t approve the payment", "We can approve the payment"),
                             ("transfer fifteen thousand dollars", "transfer fifty thousand dollars"),
                             ("send one hundred euros", "send one hundred dollars"),
                             ("They won’t confirm", "They will confirm")):
            self.assertFalse(accept_repair({"text": old, "unplacedWords": 1}, {"text": changed, "unplacedWords": 0}, -.6, -.1))
        self.assertFalse(accept_repair({"text":"release the parcel", "unplacedWords": 1},
                                       {"text":"release the marble", "unplacedWords": 0}, -.2, -2))
