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

## Rollback for 2612.21.1 only

To revert the app, first quit Retrace normally. From this checkout run `python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$HOME/Library/Application Support/Retrace Candidates/2026-12-21-review-2612.21.1-recovery"` and reopen the app. The installer verifies both signed bundles and refuses the exchange if another writer is active. Rolling back the application keeps the recording library in place.

## Checking the words at each pass

### Local trial 2612.21.2 · 21 December 2026

A second investigation separated the transient preview, the first full recording saved as sentences, the larger model and its contextual review. Earlier versions did not retain every provisional paragraph. The old reader cannot be reconstructed from a final database row. All checks below were headless.

The laptop replayed one 15-second microphone recording from the reported incident. Against a nine-word phrase supplied by the speaker, the saved first pass had three word edits. A fresh replay using the packaged fast model in five-second windows matched all nine words. Passing the saved first pass as a proposed replacement for that preview kept all nine. A separate larger-model replay recovered the missing negation too. This is one phrase in one recording. The later model can help, and we cannot tell what was originally on screen. The update leaves past transcripts and original audio intact.

The first comparison on 16 earlier microphone recordings with both saved versions flagged seven word losses, four changes to protected terms and two weak scores. Three other proposals needed a closer check. The final rule requires evidence at the changed word. The old database retains sentence scores where available and discards individual word scores, so none of those three could be certified from the archive. This read-only replay assumed otherwise clean candidates. It measures disagreements and missing evidence, never the number of definite recognition errors.

To get fresh word scores, we also decoded those 16 originals locally from their AAC files with the new quality code, one CPU thread and Metal, without context. Two fresh readings agreed with the earlier words. Fourteen were held back, including seven that lost words, four that changed protected terms, two without enough evidence and one blank. No wording change passed in this deliberately difficult sample. We did not write these replays to the library. Some refused changes could be useful. In particular, a conservative check cannot reliably restore a missing negative after an incorrect version is already the only saved reading.

### What the app measures

* During a late preview update, compare each earlier passage against its replacement at the same starting sample. Preserve the last accepted draft as the basis for subsequent updates. An independent passage can extend the transcript. A combined update with an unsafe rewrite can be held in full.
* During full transcription and manual backfill, compare the words that will actually be published with the saved excerpt or native draft. Keep the recording link and the saved words when a revision fails. An unrecognised sound label has different handling from a phrase containing speech. A verified preview can save during full inference. The completion transaction still checks the selected recording and its current text.
* During quality and contextual review, compare the joined sentences with the earlier pass. Measure word retention in order, check for missing boundaries, added repetition, masking and changes to numbers, likely names or protected words. A single supported correction requires strong alignment and at least 0.80 for both the proposed word and the mean model score. A high mean by itself is insufficient. Context must still pass the separate prompt checks. This conservative rule can keep an error already in a draft, particularly where several words need changing. It does not understand every possible change of meaning.
* Completed comparisons which keep existing wording add the versioned word_review_v1 flag on that input, with recording and cancellation checks. Both selectors exclude those rows before limiting the result count. The previous behaviour could keep retrying the oldest refused revisions and starve later work. A model or policy update should change the version of the flag. No schema migration or queue reset was performed.

In the local diagnostic log, AudioRevision reports the stage, word counts, number kept in order, percentage retained, reason and model score where available. A first observation has no baseline. An eligible comparison can still be cancelled or fail a later check. On macOS 14 and later, ConversationRevision reports same-paragraph changes in the reader, excluding ordinary preview growth. Recycled or unrelated paragraphs are not compared. This observes view updates, not physical display timing. These new events contain no transcript, audio, record ID, prompt or file path. The comparison is bounded at 256 tokens and 4 KiB per side.

### Headless checks and limitations

The first tests caught an overprotective rule that kept a non-speech sound cue over real speech, a change to repair completion status and an overstrict check on short, anchored excerpts. The late preview test now covers a bad intermediate revision followed by good speech. The 500-pending-recording fixture uses separate microphone and Mac-audio previews with matching full recordings. An independent review also caught an unchecked two-word insertion and a queue that could revisit rejected recordings indefinitely.

The clean debug build ran 325 selected tests. 324 passed and the optional sustained native wake observer skipped. All 61 release validation tests passed. A clean optimised build used the companion for compilation only. The laptop checked the source archive, dependencies, machine code, signatures and previous build, then rehearsed the app exchange and rollback on private APFS fixtures.

| Authored 32-word recording using local Whisper Turbo and Metal | Selected result | Word errors | Critical phrases retained |
|---|---|---|---|
| Second pass, one missing word | Added the missing word | 0/32 | 4/4 |
| Third pass with repeated context | Kept the earlier version after the model proposed 25 words at 92% mean model confidence | 1/32 | 3/4 |
| Third pass with unrelated context | Corrected one word | 0/32 | 4/4 |

These are three scenarios on one authored recording. They are not representative accuracy statistics. The repeated-context case retained one incorrect word. The pre-existing timing, search, privacy, recording identity and audio byte checks remained in the test run.

[Test measurements](fixtures/release-validation/quality-2612.21.2-tests.json) · [Build](fixtures/release-validation/quality-2612.21.2-build.json) · [Signing](fixtures/release-validation/quality-2612.21.2-signing.json) · [Rehearsal](fixtures/release-validation/quality-2612.21.2-rehearsal.json) · [Running executable](fixtures/release-validation/quality-2612.21.2-installation.json)

### Running laptop and recovery

The laptop exchanged the signed app after a normal quit. The previous executable was preserved. The new process mapped the signed build from source 40ecb0c. The original quit preference was restored. The last old microphone window ended at 17:14:20.253 Brisbane time. The first new one started at 17:14:28.962. The 8.709-second gap cannot be recovered. Three new AAC recordings decoded to nonzero samples and twelve post-launch references were inside the new HEVC video. No subsequent timestamp gap above 10 ms was observed in the first 33 raw microphone windows. [Capture checks](fixtures/release-validation/quality-2612.21.2-resume.json) · [Search and audio checks](fixtures/release-validation/quality-2612.21.2-progress.json)

Two early automatic reviews were interrupted. A contextual lookup failed once, a symptom also present in the previous build. Both later-stage selectors returned candidates within 4 ms when exercised on an independent read-only connection. That does not settle the cause of intermittent failures on the shared connection. Two later contextual attempts skipped for lack of context. At 17:18:58 and 17:19:50 the first pass kept earlier words over shorter proposals. At 17:21:02 it also kept a 15-word reading over a longer proposal with a protected term change. At 17:19:25 the second pass proposed seven words against twelve saved words at 80% mean confidence. The app kept the earlier wording. The review receipt was present on a row that retained its transcribed status, matched full-text search and linked to a decodable microphone file. No user-facing windows were opened during verification. Physical display timing, sustained throughput, speaker precision and a successful automatic third-pass promotion remain unverified.

The rollback for this update is separate. With Retrace normally quit, run `python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$HOME/Library/Application Support/Retrace Candidates/2026-12-21-transcript-quality-2612.21.2-recovery"` from this checkout and reopen the app. This restores 2612.21.1 and keeps the library in place. The companion received the frozen source archive for compilation. No personal recordings, transcript samples or diagnostic logs were sent there.
