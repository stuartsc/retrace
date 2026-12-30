# Conversation checks for 2612.30.15

**30 December 2026.** The [recorder candidate](https://github.com/stuartsc/retrace/commit/088b4a6e19d130242f7a65fc3c5b1f8ada34f1ba) passed the companion Mac's clean tests and optimised build. The recording laptop still ran `2612.29.1` during these checks. Installing the recorder and timing real speech on screen remain open.

## From a draft to a saved conversation

1. **Show the words.** A draft can appear while earlier recordings wait. The [search test](../../../../App/Tests/SavedDraftSearchLatencyTests.swift#L15) gave the quality worker no processing time and left 500 entries waiting. All five microphone drafts and five Mac audio drafts were searchable on the first check. Maximum time after commit was 7.005 ms and 6.526 ms respectively on the companion Mac.
2. **Check the original.** Recent speech has priority, followed by missed speech from the previous day. The oldest work gets a turn after three newer attempts. A healthy independent reviewer can take over a disputed draft after one clean first reading. A failed model load or interrupted attempt leaves a retry available.
3. **Revisit uncertainty.** Where earlier speech can help, the third pass looks for an independent sentence on the same track. Repeated words in the five-second recording overlap cannot supply that evidence. A review may keep the earlier text.

The [timing and permission tests](../../../../App/Tests/WindowedExcerptAudioTests.swift#L46) check that independent readings support a correction on the same part of the original recording. They also check that a change in permission invalidates the result. [Counterexamples](../../../../Processing/Tests/TranscriptRevisionQualityTests.swift#L187) protect names, numbers, instructions and ambiguous wording. In one earlier public replay two large models agreed on an incorrect preposition. Model agreement alone cannot settle a dispute.

## Getting past hours of blank entries

A background turn can inspect three pages for missed speech. The previous reader spent that entire allowance on completed entries with no text. The new reader may move past up to 2,048 more consecutive completed empty entries after each full page. It spends at most 40 ms of the existing deadline on that extra check. A hidden, unfinished or uncertain entry stops the shortcut. Nothing in this check labels audio as silent or changes a file.

| Check | Previous candidate | This candidate |
| --- | ---: | ---: |
| Empty pages before speech in a 3,600-entry test, for each pass | 28 | 2 |
| Empty pages during eight quality searches over the same time ranges | 39 | 18 |
| Empty pages in a separate context search | 51 | 27 |

Both versions found the same counts in each time range. The quality searches counted 490 candidates across eight separate observations. One recording might appear in two windows. The context check found 31 usable earlier passages. The comparison used read-only database queries over the preceding day up to 15 minutes before a fixed reference time. It opened no media and ran no recognition. Aggregate database time was similar. These results show how far one turn can reach, leaving the rate of completed reviews to be measured after installation.

The [regressions](../../../../Processing/Tests/RecordingLevelTimingTests.swift#L504) exercise both passes. A [privacy test](../../../../Processing/Tests/RecordingLevelTimingTests.swift#L560) restores a hidden sentence by cancelling a hold and checks that the next read finds it.

## Reading without losing your place

The companion Mac rendered the native [conversation and paging tests](../../../../UI/Tests/LiveTranscriptReadingViewTests.swift) in hidden windows with fictional speakers. One passage changed from “West Pear” to “West Pier” in place. The reading position stayed pinned during revisions. Scrolling across 60 recordings without text reached the previous day's Mac audio and its playback control. [The earlier illustrations](../2612.30.13/README.md#one-passage-through-two-revisions) use the same fixtures. The tests supply the speaker names and cannot establish automatic naming accuracy.

## Build evidence

The M3 companion passed 2,415 of 2,455 debug tests, skipped 40 and failed none. All 118 release checks passed. The separate optimised build took 330.33 seconds. The full test log and build receipts matched the source, host, dependencies and executable.

| M3 artefact | SHA-256 |
| --- | --- |
| Clean debug test log | `ae05904917ceb14d2f6c145563f3ecea4443cc1917c63bc27a6764d2b9bb46dc` |
| Optimised executable before signing | `33c6a369ae83bae02343d1f0ddb5d9230ae07befa795eb057b716e990e6f27bf` |

The [verification guide](../../../../scripts/product_quality/README.md) separates the checks for a local build, a signed candidate, rollback and the installed recorder.

## First words on the recording laptop

The M1 Max ran 20 fresh starts and 20 warmed starts on the same pinned pair of authored recordings. Each run had 500 private pending entries and an unavailable quality model. The fallback used the Tiny model with a CPU request. The clock starts at the beginning of the file, including its leading silence, and stops at the Live controller. These checks do not measure the physical microphone or the first visible frame.

| Track | Cold p95 | Warm p95 | Correct first words | Correct endings |
| --- | ---: | ---: | ---: | ---: |
| Microphone | 931 ms | 850 ms | 40/40 | 39/40 |
| Mac audio | 940 ms | 848 ms | 40/40 | 40/40 |

**The warm run failed.** Trial eight showed “s” in place of “station”. The microphone feed was up to 923 ms late. Six reads started and five completed before the last snapshot. This cannot establish what the remaining read would have produced. The original report discarded both timings because XCTest used the singular “1 failure”. Rescoring the unmodified logs recovered both timings and kept the failure. The later test also records whether each final block reached the reader. The original binary did not provide that evidence.

## Saved wording

Two independent checks used a 32-word authored recording. The companion Mac wrote AAC and read it back. On the laptop, CPU Turbo received the exact decoded samples and recognition settings. The companion verified the input bytes and prompt again before applying each measured response to a private database. Pass two recovered “exact”. With an independent earlier sentence, pass three corrected “account” to “amount”. Both saved versions matched all 32 words and all four critical phrases. The recording remained byte-identical and the revised passage was searchable.

The repeated-context control made zero model requests. The saved second reading still contained its original error. A second copy of the same words gave no independent evidence to fix it. The two CPU inferences together took 117.6 seconds in the debug harness. This split experiment tests saved results. It gives no estimate of signed-app latency or accuracy on real conversations.

## Laptop build limits

The clean laptop debug run passed 2,114 tests, skipped 38 and failed 303. The same cases on the companion produced 302 passes and one skip for Apple Speech assets. The laptop again failed to initialise the native AAC writer in this session. Two of 118 release checks could not open the disk management service for rollback rehearsals. The clean optimised build finished in 478.34 seconds. Neither that success nor the companion results replace a successful check and signing in the normal Mac login.

| M1 Max artefact | SHA-256 |
| --- | --- |
| Original debug test executable | `1292055a684ba3c9ecab5dd450c39b62e0ce9ff35798ee83d6ff1ab7f68c0001` |
| Optimised executable before signing | `1a9a19d3d9999e1423a806a747341cced75460f62ecefbe694f1195da225f938` |
