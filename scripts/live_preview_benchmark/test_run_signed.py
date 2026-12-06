import unittest

from run_signed import checked_receipt


class ReceiptTests(unittest.TestCase):
    def replay(self, **changes):
        return {"schemaVersion": 3, "engine": "productionDualSource", "windowedMetalRequested": True, **changes}

    def test_only_a_confirmed_decode_attests_the_requested_file(self):
        for state, matched in [("selected", False), ("decoded", True), ("decoded", False), ("unavailable", False)]:
            with self.subTest(state=state, matched=matched):
                decoder = {"route": "audioSettings", "state": state, "requestsMetal": True, "requestedFileDecoded": matched}
                receipt = checked_receipt(self.replay(windowedDecoder=decoder), "conversation", True, "requested")
                self.assertEqual(receipt["requestedPreviewModelSHA256"], "requested")
                self.assertEqual("previewModelSHA256" in receipt, state == "decoded" and matched)

    def test_native_conversation_can_complete_without_using_the_requested_local_model(self):
        receipt = checked_receipt(self.replay(), "conversation", True, "requested")
        self.assertNotIn("previewModelSHA256", receipt)

    def test_stale_harness_or_mismatched_selection_cannot_attest_a_comparison(self):
        for change in [{"schemaVersion": 2}, {"engine": "nativeStreaming"}, {"windowedMetalRequested": False},
                       {"previewModelSHA256": "stale"},
                       {"windowedDecoder": {"route": "fixtureOverride", "state": "decoded", "requestsMetal": True}},
                       {"windowedDecoder": {"route": "audioSettings", "state": "decoded", "requestsMetal": False}}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                checked_receipt(self.replay(**change), "conversation", True, "requested")
