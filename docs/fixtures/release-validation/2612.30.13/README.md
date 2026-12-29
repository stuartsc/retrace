# Conversation checks for 2612.30.13

The companion Mac rendered the native Conversation view in a hidden window using [the frozen recorder source](https://github.com/stuartsc/retrace/commit/b5753142c7a993585652b06c4b4844e0466d7b60). The three PNG files below show authored dialogue and fictional speaker names. They contain no personal recordings.

## One passage through two revisions

The [test](../../../../UI/Tests/LiveTranscriptReadingViewTests.swift#L356) keeps the earlier preview present as saved revisions arrive. It checks that “West Pear” becomes “West Pier” in place, that the confirmed name appears, and that the same words occur only once. The older reading position stays pinned when newer words arrive.

![The revised meeting place and the confirmed speaker in the desktop view](live-transcript-reading.png)

[Open the same conversation at 580 points wide](live-transcript-reading-compact.png)

## Reading past a stretch without words

The [paging test](../../../../UI/Tests/LiveTranscriptReadingViewTests.swift#L14) creates a private database with recent drafts, 60 intervening recordings without text and an older Mac audio entry. A scroll reaches the older entry and its playback action without a manual load button. Returning to live resumes following. None of these checks changes or deletes a recording.

![The previous day is reachable with Return to live still available](conversation-across-quiet-day.png)

## Scope

These tests use the production view and synthetic inputs. They verify the front end of the revision and paging paths. They cannot establish accuracy on live speech, automatic speaker recognition, visible-window latency or installed capture permissions. The window refuses to show or take keyboard focus.

## Release checks

**30 December 2026.** The recording laptop was running `2612.29.1` during these checks. Both Macs built the optimised `2612.30.13` recorder. The companion Mac passed 2,395 tests with 40 skips. In the laptop verification session 2,100 passed, 38 skipped and 297 failed. Of the 297, the companion passed 296 and skipped one Apple Speech test. Two new laptop failures occurred when Core Audio tried to create AAC test recordings. A successful run with the laptop's normal Mac services, signing, rollback rehearsal and installed verification remain open.

### First visible words still need an installed check

On the M1 Max the CPU preview ran 20 times from a cold start and 20 times after warm-up. Each run played the same two synthetic Australian English sentences into separate inputs. The [replay](../../../../App/Tests/SustainedLivePreviewTests.swift) used 500 private queue entries and a deliberately missing quality model. The times below run from the start of the audio stream, including its leading silence, until the first non-empty text reached the controller. No physical microphone, live worker or visible window was involved.

| Input | Cold p95 | Warm p95 | Opening and ending retained | Median words in order |
| --- | ---: | ---: | ---: | ---: |
| Microphone | 994 ms | 940 ms | 40 of 40 | 12 of 14 |
| Mac audio | 992 ms | 940 ms | 40 of 40 | 14 of 14 |

These supplemental measurements replace the first timing table. A single WAV read sometimes ended early. The [corrected reader](https://github.com/stuartsc/retrace/commit/849da2f) consumed every frame in the test source and checked the warm-up length. The test linked the frozen production objects with this corrected test code. It did not change either recorder build. Comparing these numbers with the incomplete reads would give a misleading speed result.

No preview was missing. The microphone sentence still lost two words in the median run. The [scoring check](../../../../scripts/product_quality/replay_report.py) counts missing output separately from speed and uses the nearest rank for p95. Screen drawing, real calls, battery impact and automatic speaker identification remain unverified.

### When does the second reading help?

The [public Australian English replay](../public-au-passes-20261230.json) compared the same 283 words in 23 studio clips from two speakers. It used the CPU on one thread. These small samples help identify failures. They cannot establish accuracy on a meeting or a different route.

| Reading | Word edits | Word error rate | Correct opening word |
| --- | ---: | ---: | ---: |
| Tiny draft | 30 | 10.60% | 20 of 23 |
| Unfiltered Turbo proposal | 3 | 1.06% | 23 of 23 |
| Wording selected after comparison | 26 | 9.19% | 20 of 23 |

The comparison prevented one error but missed 24 potential corrections. Four clips improved, 19 tied and none worsened. Both draft and selected text retained all nine tested entities, eleven numbers and four negations. The public replay compares the two readings as ordinary saved text. It omits the intermediate Small request, recording validity checks and the stricter rules for partial excerpts. The quieter copies are attenuated studio speech. The [speaker comparison](../../../../scripts/speech_accuracy/public_speaker_check.md) separately tests names against unknown voices.

### What happens after a draft

| Question | What the test showed |
| --- | --- |
| Can a saved draft be found while quality work is blocked? | All ten eligible drafts across both sources became searchable within 13 ms of commit in a private store with 500 waiting rows. |
| Can early drafts get another check? | Tests with 208,338 waiting rows exercised a second read and a targeted third read. They used real AAC files and SQLite with controlled recognition results. This does not predict how quickly the installed queue will drain. |
| What if a neighbouring recording repeats the same words? | The third read looks for a separate sentence on the same track. It must keep a qualifying phrase such as a negative or an amount together. A changed hint invalidates the pending result. |
| What if the app finds a result in a library that has since moved? | Both the search and the playback link reject that result. |

The [test journal](../../../transcription-handoff-20261229.md) records failed runs, fixes and residual risks. [Read-only diagnostics](../../../../scripts/product_quality/README.md) separate waiting recordings, completed checks and changed words. Quiet flags never establish that a file can be deleted.
