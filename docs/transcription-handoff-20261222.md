# Retrace transcription checkpoint · 22 December 2026

## Goal

Speak normally and see a single conversation within two seconds. Preserve both sides, the words, speaker corrections and links to the real audio and screen. Improve the same text in the background without making the laptop sluggish. Use the managed companion when ready and authorised. No monitoring or repeated feedback should be needed from Stuart.

## Verified starting point

The recording laptop initially ran signed 2612.21.2 from 40ecb0c. The public delivery branch was at 0da9e35. The delivery checkout also has private history. Publish only descendants of the public tip. See [prior tests and rollback](transcript-review-20261221.md). The preview is useful. Keep it responsive and retain the revision safeguards. Use local headless checks. Leave original recordings, previous history, privacy settings and rollback material intact.

The local logs from 04:55 to 15:56 Brisbane time showed 257 completed second-pass comparisons. Two saved changes, 50 equivalent readings and 205 declined proposals do not establish accuracy. There were 711 failed work lookups across both later passes and 221 contextual skips. These are attempts, not unique recordings. Both local reviews use Whisper large-v3-turbo. The contextual review requires preceding text on the same track. Only microphone recordings were observed in this sample.

## Source checkpoint · 8410abb

The public branch now contains the transcript review changes. The original measurement grouped read timeouts, a busy connection and other errors together. A private SQLite reproduction with about one million rows exceeded the 250 ms deadline. Both previous selectors succeeded in a later warm read of the laptop database, so the cause of each of the 711 logged failures remains unknown. Read failures now distinguish busy, time budget and privacy deferrals.

* Review uses bounded pages and a saved position in memory. Every fourth turn checks the newest speech again. Pass 3 looks for preceding words on the original track before selecting work. Its fast path can handle up to 8,192 earlier-pass rows, then falls back to chronological pages. The first implementation took 52 page reads for three contextual candidates on the seven-day sample. The revised selection took four. The same read-only run found 24 second-pass candidates in 27 reads. This measures selection, not inference speed.
* Pending live excerpts use a different queue. A full day of waiting speech could indefinitely delay repair. With no fresh work, one idle repair may now start after three recent attempts under the existing resource checks. The oldest first-pass job retains its turn. No extra parallel model or new permission is needed.
* A four-word match between a hint and the saved recording removes the matching sentence and later words from the recogniser's hint. The original surrounding text stays intact and is checked again before saving a correction or recording that a comparison kept the original wording.
* Revision checks guard deliberate repeats and critical words. A short saved beginning can gain a bounded continuation with a unique match and individual word evidence. Changed sentence-opening capitals use a local linguistic check. A new review flag allows another comparison under the revised rules in the normal review window. No backlog reset, schema change or bulk rewrite was run. A restored older app can revisit new review flags.

## Headless checks on the recording laptop

The focused run passed 72 tests. The native replay used the same 32-word authored Australian English recording in three scenarios, real AAC, local Whisper large-v3-turbo on Metal, SQLite and search. No recording bytes changed. The tests now require all words and all four key phrases in each scenario.

| Scenario | Previous word errors | Updated word errors | Updated key phrases |
|---|---:|---:|---:|
| Second pass, missing word | 0/32 | 0/32 | 4/4 |
| Third pass, repeated hint | 1/32 | 0/32 | 4/4 |
| Third pass, unrelated hint | 0/32 | 0/32 | 4/4 |

On a separate read-only laptop sample of 12 recent microphone excerpts awaiting repair, one proposed longer reading qualified, seven proposals changed protected terms, three had quality warnings and one lacked support. No candidates were saved by the probe. These are decisions without a reference transcript. Neither model confidence nor the number of changes measures accuracy.

The live recogniser, speaker naming, system-audio setting and recording formats are unchanged. Everyday accuracy, the two-second live target, sustained background throughput and matched energy and CPU remain unverified.

## Reading older conversations · 6893e33

The first candidate passed the hidden reader test on macOS 26.1 but stopped at 200 of 500 passages twice on macOS 15.7.4. A clean build of the previous source (40ecb0c) failed at 200 there too. With paragraphs of different heights, the system moved the end of the document after a jump. The reader could miss the request to load the next page. Expanding the prefetch distance for long jumps alone got to page five but missed the last few lines.

The final change completes an explicit End or Command–Down jump against the revised height, with at most two immediate corrections. A long jump can request one page near the end. Ordinary wheel movement retains its previous threshold. No delayed scroll callback runs after a new input. All eight hidden reader tests passed on macOS 15.7.4. The recording laptop ran 358 selected tests including the Metal replay, with one opt-in wake test skipped and no failures. No dashboard was brought forward.

## Installed trial · 2612.22.1

The recording laptop launched the [signed build](fixtures/release-validation/review-2612.22.1-signing.json) from 6893e33 in the background at 16:42 Brisbane time. The [installer](fixtures/release-validation/review-2612.22.1-installation.json) checked the running executable and preserved the previous signed app. The companion built and tested the source only. No personal audio was sent to it. The [test results](fixtures/release-validation/review-2612.22.1-tests.json) cover the recording laptop, 356 passes and two skips on the companion, 65 installer tests and three repeated long jumps on the laptop.

* The [capture check](fixtures/release-validation/review-2612.22.1-resume.json) found a 6.760-second microphone gap from 16:41:58.440 to 16:42:05.200. All 19 new recording files existed. Three decoded to nonzero PCM. There were 353.745 seconds between stored screen frames across the restart, beginning nearly five minutes before the swap. The app reported unavailable windows before sampling resumed. A new 24-frame HEVC file decoded and the first 12 checked references were in range. Screen continuity through this interval is unverified.
* In a separate [full-text search check](fixtures/release-validation/review-2612.22.1-search.json), one word from each of 12 new non-empty microphone rows matched its own recording row in the search index. This does not measure time to first visible words or time to indexing. The app reported short-window microphone preview after an interruption. Mac audio remained disabled.
* [Three short process samples](fixtures/release-validation/review-2612.22.1-cpu.json) averaged 66.2% of a core before the swap, 89.5% during startup and 55.2% in the following minute. The last sample peaked at 189.7% over two seconds. The work was unmatched. Sustained CPU, host energy and performance during everyday work remain open.

### What to check next

In the [first six minutes of application logs](fixtures/release-validation/review-2612.22.1-activity.json), the first pass kept earlier text on three word-loss checks. Microphone preview returned to short windows after a resource warning. Both later passes deferred once while the connection was busy. A second-pass recording lookup failed and each later pass logged an interrupted inference. No completed later comparison was observed in this interval. The governor may yield to live speech, foreground activity or resource pressure. These logs do not establish which triggered a specific cancellation.

Before tuning the model or increasing CPU use, check for completed comparisons under ordinary use and during a quiet period. Distinguish read contention at the recording lookup from an inference cancellation. Keep comparison receipts separate from changes to text and measure accuracy against known speech. Do not count a rejected rewrite as a transcription failure.

## Following an interruption · 26e3008

The previous build recorded five interrupted inferences, one failed recording lookup and two busy selections through 17:05 Brisbane time. No completed later comparisons appeared in those logs. In one case the interruption was logged five milliseconds after the model finished loading. The previous guard could end a review after eight seconds when a saved file was waiting. A prior cold replay took 10.23 seconds. The eight-second guard alone cannot explain all of the interruptions.

The governor now records when a review starts, the first reason for a stop request and when the worker actually releases its slot. A release alone does not imply a completed comparison. Check the review outcome and the subsequent saved revision separately. A short-pause review or one holding up fresh saved work has a 15-second budget from admission, checked on the existing monitor. Repeated saved arrivals cannot extend that budget. Reaching five minutes idle does not revoke a short turn in progress. A new long-idle turn still needs the macOS grant. Fresh live speech and renewed input can still stop automatic work.

Automatic reads check for an occupied writer and a pre-existing transaction. A busy recording or context lookup gets one retry after 20 ms. The 250 ms cooperative deadline and the governor's cancellation flag apply to each automatic read. Commit-time validation still uses the original writer transaction and privacy checks.

### Validation notes

Two early builds overlapped active test edits. The first found references to unwritten methods and subsequent builds detected changing test inputs. Their outputs were discarded. The stable laptop run passed 221 of 225 selected checks with four optional skips. The on-device Metal replay used a real AAC file and private SQLite, a controlled idle state, automatic selection and a queued first-pass request. It preserved all 32 scripted words and four key phrases in each case. These are three runs of one script, not a measurement of conversational accuracy or first visible words.

| Review | Seconds until release | Seconds the saved job waited |
|---|---:|---:|
| Second pass | 2.472 | 2.472 |
| Third pass with repeated context | 1.584 | 1.584 |
| Third pass with unrelated context | 5.433 | 5.433 |

All four opt-in checks skipped on the initial laptop run passed in a separate ten-test run, including native cancellation, model reuse and a 90-second governor soak. The old build subsequently finished one contextual comparison and kept the existing text. By 17:12 it had also logged seven interrupted inferences. The older logs do not say what caused those interruptions.

The clean companion build exposed the intermittent final End jump again. The reader loaded all five pages but occasionally finished four passages short after a resize. It passed three isolated repeats and a full rerun of the same 261 selected tests with five skips and zero failures. Treat the original failure as open. This patch leaves the reader unchanged. See [validation results](fixtures/release-validation/review-2612.22.2-tests.json).

The companion verified 858 frozen source and fixture files and produced a clean [optimised build](fixtures/release-validation/review-2612.22.2-build.json). The laptop verified the binary, worker, preview model, permissions and previous app, then [signed 2612.22.2](fixtures/release-validation/review-2612.22.2-signing.json). All 69 installer tests and the [private rollback rehearsal](fixtures/release-validation/review-2612.22.2-rehearsal.json) passed. The two temporary build trees on the companion were removed after verification. No personal recordings were copied to the companion.

The first installation attempt stopped before quit because another recorder began using the same USB microphone. The previous build remained running. The new signed app was staged for a quiet restart.

## Installed trial · 2612.22.2

When the other recorder released the microphone, the laptop [restarted in the background](fixtures/release-validation/review-2612.22.2-installation.json) at 17:13 Brisbane time. The running process mapped the verified signed executable from 26e3008. The previous signed bundle matched the saved hash. The quit preference was restored. No model, capture permission or Mac-audio setting changed.

The [capture sample](fixtures/release-validation/review-2612.22.2-resume.json) measured a 5.246-second microphone gap from 17:13:39.706 to 17:13:44.952. The first three new files decoded to nonzero audio. Stored screen frames spanned 10.183 seconds across the restart. This spacing includes time when the screen may have stayed still.

The [one-minute observations](fixtures/release-validation/review-2612.22.2-cpu.json) averaged 50.7% of one core on the previous build, then 40.9% and 45.0% on this build. A two-second sample reached 208.6%. These were different workloads and both new samples exceeded the 20% target. No sustained improvement or energy saving is established.

Of the first 22 new microphone rows checked, all 22 had a file. The [search check](fixtures/release-validation/review-2612.22.2-search.json) found 11 non-empty rows starting after launch. All ten with a testable word matched their own full-text index entry. The check measures search availability at inspection time. It cannot establish the two-second target.

In the first four minutes the [installed app](fixtures/release-validation/review-2612.22.2-activity.json) admitted four review turns. The first deferred both reads at the time limit. The second yielded to live speech after 2.779 seconds and released the slot eight milliseconds later. Then both later passes completed a comparison. The third pass kept existing wording on a repetition check and the second pass kept existing wording on a protected term check. A [bounded database check](fixtures/release-validation/review-2612.22.2-markers.json) saw the number of first-pass recordings marked reviewed rise from zero to one while one second-pass recording remained marked reviewed. The logs also recorded eight first-pass decisions to keep wording at risk of loss.

These two later reviews show the checks running on real recordings. Neither comparison replaced text. They need not concern the same recording. There is no reference transcript for these samples. Microphone preview was using short windows after an interruption and Mac audio remained disabled. Keep monitoring completion and word retention separately, including missed genuine corrections, and measure live latency on both tracks before claiming acceptance.

### Restore the previous app

Quit Retrace normally, run the command from the updated delivery checkout, then reopen Retrace. This interrupts capture. The installer from 4de4090 or the corresponding synced checkout restores the signed 2612.22.1 application and leaves new recordings and transcript history in place.

```sh
python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$HOME/Library/Application Support/Retrace Candidates/2026-12-22-transcript-review-2612.22.2-recovery"
```
