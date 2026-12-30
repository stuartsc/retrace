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
