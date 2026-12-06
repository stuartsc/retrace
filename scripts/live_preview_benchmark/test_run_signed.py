from copy import deepcopy
import json
import unittest

from run_signed import ORACLE, checked_receipt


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

    def excerpt_receipt(self):
        frames = 19_200
        tracks = [{"search": {"source": source, "rawRecordingID": index, "recordedFrames": frames,
                              "encodedSHA256": f"{index:064x}", "provisional": False,
                              "lastCaptureOfferToPostCommitLookupMilliseconds": 13},
                   "outcome": "lateWordsStayedLiveOnly", "nonemptyWindowsReturnedAfterLookup": 1,
                   "firstLateWindowMilliseconds": 20, "decodedAudioMatch": {"sourceCosine": .98, "otherTrackCosine": .1}}
                  for index, source in enumerate(("microphone", "system"), start=501)]
        workload = {"initialPending": 500, "finalPending": 502, "qualityModelLoad": "modelLoadFailed",
                    "recordedFrames": {"microphone": frames, "system": frames},
                    "savedExcerpts": {"mode": "stop-at-first-window", "tracks": tracks,
                                      "searchPath": "Timeline native full-text search and exact selection"}}
        return self.replay(engine="dualSourceWindowedExcerptReplay", workload=workload, visibleDraws=0,
                           fixtureSHA256=json.loads(ORACLE.read_bytes())["fileSHA256"], sampleRate=16_000)

    def test_early_stop_receipt_must_prove_two_distinct_short_files(self):
        receipt = self.excerpt_receipt()
        checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")
        for other in [None, "full-recording"]:
            with self.subTest(mode=other), self.assertRaises(ValueError):
                checked_receipt(receipt, "conversation", True, None, other)
        receipt["workload"]["savedExcerpts"]["tracks"][1]["search"]["rawRecordingID"] = 501
        with self.assertRaises(ValueError):
            checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")

    def test_search_is_independent_of_the_other_tracks_genuinely_late_result(self):
        receipt = self.excerpt_receipt()
        row = receipt["workload"]["savedExcerpts"]["tracks"][0]
        row.update(outcome="correctSourceSearchAndRecording", nonemptyWindowsReturnedAfterLookup=0)
        del row["firstLateWindowMilliseconds"]
        row["search"].update(savedText="Groove", actualSearchTerm="groove", passStage="preview", provisional=True,
                             commitToExactSearchLowerMilliseconds=4, commitToExactSearchUpperMilliseconds=17)
        checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")
        for change in [{"provisional": False}, {"actualSearchTerm": "approve"}, {"matchedReferenceTerm": "groove"},
                       {"commitToExactSearchLowerMilliseconds": float("nan")}, {"commitToExactSearchUpperMilliseconds": 2},
                       {"encodedSHA256": "malformed"}, {"localPath": "unexpected"}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                altered = deepcopy(receipt)
                altered["workload"]["savedExcerpts"]["tracks"][0]["search"].update(change)
                checked_receipt(altered, "conversation", True, None, "stop-at-first-window")
        for key in ("outcome", "decodedAudioMatch", "nonemptyWindowsReturnedAfterLookup"):
            with self.subTest(missing=key), self.assertRaises(ValueError):
                altered = deepcopy(receipt)
                del altered["workload"]["savedExcerpts"]["tracks"][1][key]
                checked_receipt(altered, "conversation", True, None, "stop-at-first-window")

    def test_missing_or_misindexed_previews_are_reported_explicitly(self):
        receipt = self.excerpt_receipt()
        saved, missing = receipt["workload"]["savedExcerpts"]["tracks"]
        saved["outcome"] = "savedTextMissingFromIndex"
        saved["search"].update(savedText="approve", passStage="preview", provisional=True)
        missing.update(outcome="noEligibleOrObservedLateWindow", nonemptyWindowsReturnedAfterLookup=0)
        del missing["firstLateWindowMilliseconds"]
        checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")
        for value in [False, -1, float("inf")]:
            with self.subTest(first_late=value), self.assertRaises(ValueError):
                saved["firstLateWindowMilliseconds"] = value
                checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")

    def test_stale_harness_or_mismatched_selection_cannot_attest_a_comparison(self):
        for change in [{"schemaVersion": 2}, {"engine": "nativeStreaming"}, {"windowedMetalRequested": False},
                       {"previewModelSHA256": "stale"},
                       {"windowedDecoder": {"route": "fixtureOverride", "state": "decoded", "requestsMetal": True}},
                       {"windowedDecoder": {"route": "audioSettings", "state": "decoded", "requestsMetal": False}}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                checked_receipt(self.replay(**change), "conversation", True, "requested")
