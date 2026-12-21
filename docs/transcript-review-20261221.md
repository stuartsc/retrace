# Background transcript review · 21 December 2026

[Follow one sentence in the interactive guide](retrace-transcription.html) · [Print the one-page diagram](retrace-transcription.pdf)

## What changed

Retrace can show a live preview while the more expensive checks of saved speech make little progress. A bounded check on the recording laptop on 21 December found recent microphone drafts. The most recent second and third pass saves in that sample were both on 16 December. A save date measures accepted changes. A review can also keep the existing words.

We reproduced one interruption in the previous scheduler. With the same simulated load and 11 seconds of inactivity, a newly saved file immediately cancelled the review already running. The patched scheduler let that review continue. New live speech still cancelled it. The experiment isolates one cause of interrupted reviews. It cannot attribute every missing revision to that cause.

The changes apply to automatic review on the recording Mac when it handles its own quality checks.

- A single request waits for an eligible pause. Previously, the app checked every 15 seconds and could miss the pause altogether. It checks settings and worker ownership again when admitted.
- After up to three ordinary fresh jobs an eligible review can take a turn. A waiting first transcription of a saved file gives a running review eight seconds before the scheduler requests cancellation. A one-second monitor checks the deadline. Synchronous model loading can run longer. Live speech and explicit requests keep priority.
- Above the app's soft CPU budget, review can use one thread during a pause and waits at least 60 seconds after releasing its turn. Host load, thermal limits, memory pressure and pressure on original screen storage still apply. The quality model can stay in memory for 90 seconds instead of 45 to avoid repeatedly loading it.
- Interrupted work keeps its saved text. The scheduler lets other recordings proceed and avoids an immediate retry of the same file for two minutes. Diagnostics distinguish a delay, a failure, a rejected reading and a committed change without logging the spoken words.
- The laptop considers eligible recordings from the past seven days. Context checks need mains power and Low Power Mode off. A context check can keep the existing wording. This change adds no historical sweep, automatic speaker naming, recording transfer or deletion.

## Verification

The [source change](https://github.com/stuartsc/retrace/commit/4f1a5f68fcd85fed404cdc4dda152f44ea23e039) has eight new regression tests. A fresh debug build on the M1 Max ran 88 focused tests with two opt-in skips and zero failures. After rebuilding the final diagnostic changes, 133 of 134 focused tests passed with one opt-in skip. That test passed separately with 90 seconds of native sampling, shutdown and restart. All 57 installer tests passed. [Test results and filters](fixtures/release-validation/review-2612.21.1-tests.json)

Whisper Turbo selected the M1 Max Metal device in the headless test. The test encoded a 10.73-second authored recording as AAC, read it through the checked media reader and inspected the stored passage and search result in private SQLite. All three scenarios preserved the original AAC bytes. Both context cases began with a deliberately wrong word.

| Check | Result | Elapsed |
| --- | --- | ---: |
| Quality review | All 32 reference words matched after normalising case and punctuation | 10.23 s |
| Context with repetition | Kept the existing second pass text, including the seeded error | 5.78 s |
| Context with unrelated earlier sentences | Corrected the seeded error and saved the third pass | 6.74 s |

These are single measurements of a saved recording. They do not measure preview delay, accuracy across speakers, sustained CPU use or the rate of automatic review. The first review took longer than the eight-second grace period. If a file arrives early during a cold start, a review may still have to retry.

The companion Mac produced a [clean optimised build](fixtures/release-validation/review-2612.21.1-build.json) from the frozen source archive. No personal recordings were sent for this build. The recording laptop verified the returned files, signed the bundle and compared it with the previous app. [Signing checks](fixtures/release-validation/review-2612.21.1-signing.json) · [Private APFS swap and rollback rehearsal](fixtures/release-validation/review-2612.21.1-rehearsal.json)

The standalone guide uses a fictional example. All four stages worked at 320, 390, 768 and 1440 pixels, including keyboard selection. The PDF fits one A4 page.

## Recording laptop

The signed update was prepared alongside build `2612.16.1`. macOS reported a Teams call in progress. The recorder kept running while the tests completed.

After the call ended, the app quit normally and relaunched in the background at 12.06 pm Brisbane time. The running process mapped the signed `2612.21.1` executable. The installer restored the quit preference and verified that the database metadata stayed unchanged during the swap. The old signed app remains in the private recovery directory. [Installation checks](fixtures/release-validation/review-2612.21.1-installation.json)

The last microphone window ended at 12:06:01.346 and the first new window started at 12:06:09.417. The 8.071 seconds between them were not recorded. The first three new AAC files decoded to nonzero samples. The early screen references were inside a decoded HEVC recording. Consecutive screen observations were 7.070 seconds apart across the restart. Unchanged screens also affect this interval. [Capture checks](fixtures/release-validation/review-2612.21.1-resume.json)

The first 16 microphone windows after launch had no additional timestamp gaps over 10 ms. The first automatic quality check was interrupted. The next context check retained the existing text. At 12:08:37 the laptop saved three second-pass sentences from one recording. All three matched a word in the full-text index and linked to the same decodable recording as the earlier version. [Automatic review observations](fixtures/release-validation/review-2612.21.1-progress.json)

The reviewed wording differed from the first pass even after removing case and punctuation differences. At 12:09:40 a second context check completed and also retained the existing words. A third-pass correction was verified on the authored recording only. We did not grade personal speech, measure sustained CPU or memory use, time the physical Live display, or test automatic speaker naming.

## Rollback

To revert the app, first quit Retrace normally. From this checkout run `python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$HOME/Library/Application Support/Retrace Candidates/2026-12-21-review-2612.21.1-recovery"` and reopen the app. The installer verifies both signed bundles and refuses the exchange if another writer is active. Rolling back the application keeps the recording library in place.
