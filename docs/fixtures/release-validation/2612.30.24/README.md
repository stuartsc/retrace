# What the transcription checks showed in 2612.30.24

**30 December 2026.** The [recorder source](https://github.com/stuartsc/retrace/commit/12445cc6afccb84f0b839009a1a90c4fcfd9f24b) passed the clean companion builds. The laptop still has 2612.29.1. Nothing in this report establishes installed performance or an improvement to Stuart's recordings.

## When the first words arrived on the M1 Max

| Track | Trials | Cold p95 | Warm p95 | Median words retained | Correct openings and endings |
| --- | ---: | ---: | ---: | ---: | ---: |
| Microphone | 20 cold and 20 warm | 0.905 s | 0.875 s | 12 of 14 | 40 of 40 |
| Mac audio | 20 cold and 20 warm | 0.905 s | 0.875 s | 14 of 14 | 40 of 40 |

Both tracks played through the headless controller together in each trial. Time starts at the beginning of the fixture, including leading silence. Each trial used a new process, an in-memory queue of 500 pending metadata records and a deliberately absent quality model. The queue stayed unchanged. No external worker was run. Tiny used its CPU fallback. These tests reach the controller, before a window draws the words. No live device, screen or recording was opened. [Cold results](cold.json) and [warm results](warm.json) include the model request, binary digest and missing trial counts.

The first 40 runs failed the previous test. A quiet cut at 79,920 frames left the full 78,047-frame Mac recording inside the last spoken passage. The test waited for a caption through frame 96,000, in added zeros. We retained these failures and repeated all 40 trials after changing [one test file](../../../../App/Tests/SustainedLivePreviewTests.swift) and the [report](../../../../scripts/product_quality/replay_report.py). The recorder production code is identical. The new test requires a single passage containing the last original sample, the original generation and continuity, the correct final word exactly once and delivery within the 500 ms drain. Every source reached its ending by feed end. [Instructions for repeating the test](../../../../scripts/product_quality/README.md).

## How much of a better reading reached saved words

In a separate replay of 24 short public Australian English utterances, the live readings had 21 errors in 218 reference words. Raw Small had eight, raw Turbo had six. The saved conversation had 21 errors after the first full reading and 20 after the second. All five selective third readings were better than the previous wording on those five clips. Their timing or wording failed the replacement checks. The displayed conversation kept 20 errors. No previous correct words were lost. The [same-file comparison](paired.json) showed no change relative to the preceding candidate after the late-evidence protection. [Corpus, attribution and limits](../../../../scripts/speech_accuracy/README.md).

These clips expose missed opportunities. They cannot establish headset, open-speaker, speaker-naming or general accuracy. A stronger recogniser can still be wrong, and a better phrase can have a bad time range. Keep those questions separate from the ability to read and play the right recording.

## Verification boundary

- The companion Mac passed 118 release-support tests, then 2,500 of 2,541 clean debug tests with 41 skips and zero failures. The separate clean optimised build took 345.26 seconds.
- The release checker rejected the previous source pin for these changes. The new pin covers 64 production and 53 test files. The accepted full test log digest is `66327ad2bc3c4eab7e2cf1c45aca159cf5150ba02a84f0fddee69eb8207f15c3` and the optimised executable digest is `b2e04620a6a3a565d020d3518b174705c573597d99a9481a870fce9dc478ebaf`.
- The two-track test ran separately using the test changes from [534ecb8](https://github.com/stuartsc/retrace/commit/534ecb809844d9ee006a82ca8d360ba8814914bd). The scoped controller and admission run passed all 51 tests. The laptop build passed all four authored-input checks. The 118 product checks and 80 speech checks are a separate count from the release-support tests.
- The current session cannot validate the existing app's signature or access a matching Developer ID. Signing, rollback rehearsal, installation, time to visible words, longer active use and the real backlog remain open. Recording was left closed.
