from copy import deepcopy
import json
import unittest

from run_signed import INCLUDED_TINY_SHA256, ORACLE, check_saved_permit_contention, checked_receipt


class ReceiptTests(unittest.TestCase):
    def replay(self, **changes):
        return {"schemaVersion": 3, "engine": "productionDualSource", "windowedMetalRequested": True, **changes}

    def test_untouched_defaults_require_an_actual_decode_with_the_signed_bundled_model(self):
        decoder = {"route": "bundledDefaults", "state": "decoded", "requestsMetal": True, "requestedFileDecoded": True}
        def check(data=decoder, digest=INCLUDED_TINY_SHA256):
            return checked_receipt(self.replay(windowedDecoder=data), "conversation", True, digest, bundled_defaults=True)
        result = check()
        self.assertEqual(result["previewModelSHA256"], INCLUDED_TINY_SHA256)
        self.assertNotIn("requestedPreviewModelSHA256", result)
        with self.assertRaises(ValueError):
            check(digest="wrong")
        for changed in (None, dict(decoder, state="selected"), dict(decoder, requestedFileDecoded=False), dict(decoder, route="audioSettings")):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                check(changed)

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

    def test_held_saved_permit_requires_observed_cancellation_and_bounded_unwind(self):
        held = {"permitKind": "freshTranscription", "realPermitAcquired": True, "cancellationObserved": True,
                "syntheticUnwindSeconds": .41, "cancelAfterPacingStartSeconds": .8,
                "releaseAfterPacingStartSeconds": 1.22}
        check_saved_permit_contention(held)
        for change in ({"permitKind": "livePreview"}, {"cancellationObserved": False}, {"syntheticUnwindSeconds": .7},
                       {"cancelAfterPacingStartSeconds": float("nan")}, {"releaseAfterPacingStartSeconds": 1.1}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                check_saved_permit_contention(held | change)
        with self.assertRaisesRegex(ValueError, "Unrequested held-permit"):
            checked_receipt(self.replay(heldSavedPermit=held), "conversation", True, None)

    def excerpt_receipt(self):
        frames = 19_200
        tracks = [{"search": {"source": source, "rawRecordingID": index, "recordedFrames": frames,
                              "encodedSHA256": f"{index:064x}", "provisional": False,
                              "lastCaptureOfferToPostCommitLookupMilliseconds": 13, "rawInsertToPostCommitLookupMilliseconds": 5},
                   "initialSnapshotHadWords": False, "acceptedLateReservation": False,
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
        row.update(outcome="correctSourceSearchAndRecording", initialSnapshotHadWords=True, nonemptyWindowsReturnedAfterLookup=0)
        del row["firstLateWindowMilliseconds"]
        row["search"].update(savedText="Groove", actualSearchTerm="groove", passStage="preview", provisional=True,
                             commitToExactSearchLowerMilliseconds=4, commitToExactSearchUpperMilliseconds=17, commitToExactSearchMilliseconds=9)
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
        saved.update(outcome="savedTextMissingFromIndex", initialSnapshotHadWords=True)
        saved["search"].update(savedText="approve", passStage="preview", provisional=True)
        missing.update(outcome="noEligibleOrObservedLateWindow", nonemptyWindowsReturnedAfterLookup=0)
        del missing["firstLateWindowMilliseconds"]
        checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")
        for value in [False, -1, float("inf")]:
            with self.subTest(first_late=value), self.assertRaises(ValueError):
                saved["firstLateWindowMilliseconds"] = value
                checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")

    def test_late_search_requires_an_observed_native_return_and_real_commit(self):
        receipt = self.excerpt_receipt()
        row = receipt["workload"]["savedExcerpts"]["tracks"][0]
        row.update(outcome="confirmedLateWordsBecameSearchable", acceptedLateReservation=True,
                   matchingNativeReturnToExactSearchMilliseconds=2)
        row["search"].update(savedText="approve", actualSearchTerm="approve", matchedReferenceTerm="approve",
                             passStage="preview", provisional=True, commitToExactSearchLowerMilliseconds=22,
                             commitToExactSearchMilliseconds=27, commitToExactSearchUpperMilliseconds=35)
        checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")
        for key, value in [("acceptedLateReservation", False), ("matchingNativeReturnToExactSearchMilliseconds", -1),
                           ("initialSnapshotHadWords", True)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                altered = deepcopy(receipt)
                altered["workload"]["savedExcerpts"]["tracks"][0][key] = value
                checked_receipt(altered, "conversation", True, None, "stop-at-first-window")
        row["search"]["commitToExactSearchMilliseconds"] = 1
        with self.assertRaises(ValueError):
            checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")

    def test_stop_requires_an_actual_reservation_and_observed_empty_row(self):
        receipt = self.excerpt_receipt()
        report = receipt["workload"]["savedExcerpts"]
        report["mode"] = "revoke-at-first-window"
        for row in report["tracks"]:
            row.update(outcome="stoppedWithReservedWindowAndEmptySearch", acceptedLateReservation=True,
                       nonemptyWindowsReturnedAfterLookup=0, stopRequestedAfterLookupMilliseconds=1.25,
                       savedBeforeStopObserved=False)
            del row["firstLateWindowMilliseconds"]
        checked_receipt(receipt, "conversation", True, None, "revoke-at-first-window")
        for key, value in [("savedBeforeStopObserved", True), ("acceptedLateReservation", False),
                           ("stopRequestedAfterLookupMilliseconds", float("nan"))]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                altered = deepcopy(receipt)
                altered["workload"]["savedExcerpts"]["tracks"][1][key] = value
                checked_receipt(altered, "conversation", True, None, "revoke-at-first-window")

    def test_search_after_an_unsettled_stop_keeps_the_order_uncertain(self):
        receipt = self.excerpt_receipt()
        report = receipt["workload"]["savedExcerpts"]
        report["mode"] = "revoke-at-first-window"
        for row in report["tracks"]:
            row.update(stopRequestedAfterLookupMilliseconds=1, savedBeforeStopObserved=False,
                       acceptedLateReservation=True, outcome="stoppedWithReservedWindowAndEmptySearch")
        row = report["tracks"][0]
        row.update(outcome="publicationOrderAtStopUnresolved", matchingNativeReturnToExactSearchMilliseconds=2)
        row["search"].update(savedText="approve", actualSearchTerm="approve", matchedReferenceTerm="approve",
                             passStage="preview", provisional=True, commitToExactSearchLowerMilliseconds=22,
                             commitToExactSearchMilliseconds=27, commitToExactSearchUpperMilliseconds=35)
        checked_receipt(receipt, "conversation", True, None, "revoke-at-first-window")
        for change in ({"outcome": "confirmedLateWordsBecameSearchable"},
                       {"matchingNativeReturnToExactSearchMilliseconds": float("nan")},
                       {"matchingNativeReturnToExactSearchMilliseconds": -1}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                altered = deepcopy(receipt)
                altered["workload"]["savedExcerpts"]["tracks"][0].update(change)
                checked_receipt(altered, "conversation", True, None, "revoke-at-first-window")

    def test_matching_native_return_cannot_precede_the_first_observed_return(self):
        receipt = self.excerpt_receipt()
        row = receipt["workload"]["savedExcerpts"]["tracks"][0]
        row.update(outcome="confirmedLateWordsBecameSearchable", acceptedLateReservation=True,
                   matchingNativeReturnToExactSearchMilliseconds=2)
        row["search"].update(savedText="approve", actualSearchTerm="approve", matchedReferenceTerm="approve",
                             passStage="preview", provisional=True, commitToExactSearchLowerMilliseconds=22,
                             commitToExactSearchMilliseconds=27, commitToExactSearchUpperMilliseconds=35)
        for count, first in [(1, 3), (1, 21), (2, 21)]:
            with self.subTest(count=count, first=first), self.assertRaises(ValueError):
                row.update(nonemptyWindowsReturnedAfterLookup=count, firstLateWindowMilliseconds=first)
                checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")
        row.update(nonemptyWindowsReturnedAfterLookup=2, firstLateWindowMilliseconds=3)
        checked_receipt(receipt, "conversation", True, None, "stop-at-first-window")

    def test_stale_harness_or_mismatched_selection_cannot_attest_a_comparison(self):
        for change in [{"schemaVersion": 2}, {"engine": "nativeStreaming"}, {"windowedMetalRequested": False},
                       {"previewModelSHA256": "stale"},
                       {"windowedDecoder": {"route": "fixtureOverride", "state": "decoded", "requestsMetal": True}},
                       {"windowedDecoder": {"route": "audioSettings", "state": "decoded", "requestsMetal": False}}]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                checked_receipt(self.replay(**change), "conversation", True, "requested")
