# Live conversation recovery on 14 December 2026

## What stopped

The laptop ran build `2612.10.2`. Microphone capture was enabled, Mac audio was disabled, live microphone preview was explicitly off and the quality worker had no enrolled companion. The standalone automatic review loop defaulted to off. The laptop already had its small and Turbo models. None of those facts establishes that the microphone supplied speech.

* The macOS input at inspection was Jump Desktop Microphone. The last 17,838 consecutive microphone files from 12:48:27 pm on 12 December to 2:23:21 pm on 14 December Brisbane time contained only digital silence. In a read-only check, 17,827 had identical encoded audio packets and sample tables to a completely decoded zero-sample-value reference. The remaining 11 files were decoded individually. The two preceding controls had nonzero samples. There were two timing gaps within the surveyed interval. The current route does not prove which device was active throughout the interval.
* No recogniser can extract speech from those files. Earlier pending audio requires separate evaluation. No recordings were deleted, relabelled as blank or transmitted. An unmuted physical microphone can hear the room even with Mac audio switched off.
* A long sequence of pending recordings pushed readable history beyond the initial page. The candidate query found 24 eligible entries on this laptop, most recently at 9:22:49 pm on 11 December. A cold read under load took 585 ms, above the 250 ms cooperative budget. Repeat reads took 14 and 9 ms. These were read-only eligibility probes, not a visible Live measurement.
* The automatic quality query found a first-pass recording at 9:22:29 pm on 11 December with its media present in 13 ms and under 1 ms on repeat. No recent second-pass result was yet eligible for a third pass. That empty check took 755 ms cold and 57 ms warm without the app's interrupt handler.
* Before the repair, a 60-interval process sample averaged 76% of one CPU core, with p95 at 157% and peak resident memory around 2 GiB. The process sample included Vision OCR and media/database work. System load remained high even after Retrace exited around 2:23 pm. This was an uncontrolled observation. It does not establish the energy cost of a particular model.

## What changed in source

The app changes are isolated at `7cf3a48`, based on `44482c1`. Unrelated local WindowServer changes are excluded. No schema or codec change is required.

* The initial Live page can retrieve recent readable words beyond a silent or pending run. It retains the lazy history cursor and honours revisions and privacy holds. A microphone warning distinguishes three seconds of continuous zero samples from a quiet signal. Stale data, discontinuity, format changes and fresh sound reset the detector. The warning has no authority to erase audio.
* Audio settings can pin a microphone for Retrace alone. Loss of a pinned device does not silently switch to another physical input. Live offers the relevant control for a disabled preview, missing permission or input fault. The laptop's previously disabled live microphone preview preference was enabled for the requested repair.
* Without a configured companion, automatic local review now defaults on. An explicit opt-out is respected. One recording from the last seven days can enter at a time. The next turn can revisit uncertain results with context on mains power. The existing foreground and fresh-speech paths take priority. The local owner prevents competing companion work, checks for revocation and revalidates the source before publication. Skips and unchanged results leave the existing text visible. The change does not name speakers automatically or switch on remote processing.
* Measured load paces ordinary OCR. Local review gets one thread after five seconds without input in normal active-use conditions. It backs off when over budget. Idle work still honours the scheduler, thermal, memory and system load checks. The original recording and pressure safeguards remain in force.

## Validation notes

All software tests run without taking keyboard focus. The first debug scratch attempt kept a temporary directory inside the tree cleared by SwiftPM. A subsequent focused compile encountered a changing test file. Validation restarted from frozen source with temporary storage outside the cleaned tree. During severe system load both build processes were suspended and the recording app exited independently. I resumed only the low-priority release compiler after load fell. When I checked again after release linking, debug compilation had independently resumed. The signed predecessor is the only permitted rollback target.

### Before installation

Build `2612.10.2` reopened at 2:38:58 pm, leaving 937.748 seconds between the last saved microphone sample and the restart. This occurred before any app exchange. The preview controller reported windowed preview and intermittent resource pressure. The first three new files fully decoded to zero, and the system input was still Jump Desktop Microphone. A separate one-minute measurement averaged 55.1% of one core with p95 at 108.1%. A stack sample caught the saved-audio worker running CPU Whisper. It did not establish which recording was in inference.

## Staged build 2612.14.1

The signed app was staged against `2612.10.2` and tested on a private APFS recording library. The [first build](fixtures/release-validation/live-audio-2612.14.1-build.json), [signature](fixtures/release-validation/live-audio-2612.14.1-signing.json) and [swap and rollback](fixtures/release-validation/live-audio-2612.14.1-rehearsal.json) are retained. All 39 installer checks passed. The clean debug suite reported 2,074 tests, 29 skipped, zero failures. This build did **not** replace the recording app.

An offline probe used the reviewed 10.73-second WAV containing 32 words. It required two AVAudioFile reads to obtain the complete waveform. After verifying its PCM digest, the probe wrote two AAC recordings on a private database and supplied the Turbo model with the same deliberately poor drafts. Each run validated the search link and compared the original AAC bytes after revision. The initial probe stopped before transcription when a single WAV read came up short. It was corrected to drain the fixture. No speech from the recording library was submitted.

| Backend and preceding context | Second pass | Third pass | Second-pass words | Third-pass words |
| --- | ---: | ---: | ---: | ---: |
| One CPU thread, repeated recording | 53.48 s | 47.28 s | 32/32 | 25/32 |
| Metal, repeated recording | 13.04 s | 4.29 s | 32/32 | 25/32 |
| Metal, different preceding wording | 2.71 s | 1.90 s | 32/32 | 32/32 |

The previous passage influenced both processors. When the same speech occurred twice, the third pass omitted the opening sentence. The negation survived in every case. Model start, caching and host load differed between runs. These are individual measurements of authored speech and do not establish field accuracy, speed percentiles or whole-system energy.

## Follow-up source 8eaa251

The second candidate adds an independently switchable Metal trial for local quality review. The default remains CPU for other installations. Accelerated inference falls back on a model load or inference error, without retrying a revoked job. The governor still limits concurrency. Automatic contextual publication now checks for omissions, changed amounts and negation, and prompt fragments within additions. A conservative rejection preserves the current words and the source recording. The short-fragment recovery rule can still replace an incomplete, unprotected fragment with substantially more speech.

The opt-in test in `App/Tests/LocalQualityReplayTests.swift` verifies an actual AAC round trip, Turbo, a 32-word second pass, two contextual cases, search and original bytes. The focused run of 28 tests passed. Metal returned the 32-word second pass in 2.57 seconds. The repeated case kept the existing 32-word second pass after 1.14 seconds. The different-context case corrected the deliberately incorrect word in 1.59 seconds and exposed 32 words from pass 3. The foreground two-track fallback test also passed its warmed controller deadline of two seconds and its ending-word checks. It used authored input, a controlled governor and the pinned bundled Tiny model. Physical speech onset to visible words is a separate test.

The scope excludes speaker calibration, historical media removal, a companion deployment and changes to the system input or other apps.

## Installed on the recording laptop

At 3:17 pm Brisbane time, the signed build `2612.14.2` from `8eaa251` replaced `2612.10.2` and opened in the background. I verified the running executable, packaged worker, signed rollback app, original quit preference and recording database metadata during the exchange. The recording gap was **4.389 seconds**. The app kept the system default input. No other Mac, system microphone preference or recording history was changed by the installer.

* All 33 new microphone files up to 3:23:08 pm decoded to **7,939,008 zero-valued samples** in total, including the overlapping portions. All 109 new screen records had video references. Two microphone windows had split timing ranges with wall time exceeding recorded duration by 554 ms and 216 ms. The preview reported a discontinuity and returned to windowed mode. Overlapping file coverage alone cannot establish uninterrupted capture.
* The input remained Jump Desktop Microphone. The physical room and remote client may be different locations. To change only Retrace, use Live → Open Audio Settings → Microphone input. At the computer, choose the intended physical microphone. At a remote client, check microphone forwarding. A spoken test is still required to measure onset, first visible words and saved text. Digital silence cannot be repaired with a later pass.
* Local second and third passes both initialised. This installation has the Metal quality trial enabled. The app requested the GPU for Turbo and reported no CPU fallback during the sample. At 3:20:47 pm a second pass completed. A read-only comparison confirmed one newly transcribed segment from 11 December. The next eligible recording advanced. No eligible third-pass recording was found at this check. The third-pass result above used a controlled replay. Speaker attribution and real-world preview timing remain unverified.

### Process cost and remaining limits

| One-minute window | Average CPU, one core | p95 CPU, one core | Peak resident memory |
| --- | ---: | ---: | ---: |
| Previous build just before exchange | 56.7% | 148.2% | 2.54 GiB |
| New build during launch and model load | 61.7% | 153.6% | 4.23 GiB |
| New build following minute | 56.3% | 147.6% | 4.16 GiB |
| New build later sample | 47.4% | 117.1% | 3.22 GiB |

The post-install sample included first-pass Whisper processing of saved audio on the CPU and screen text recognition. These windows have different workloads. They do not establish a sustained improvement, the 20% one-core target, a 50% reduction, energy savings or matched foreground latency. Peak process memory increased during the trial. The settings for local quality and its acceleration can be disabled separately.

The follow-up rebuilt affected debug components in the clean tree and reran the entire linked suite. Of 2,082 tests, 2,054 passed and 28 skipped. All 28 focused tests and 41 installer tests passed. Optimised application sources were rebuilt with verified dependency products. Some cached dependencies had debug-symbol warnings. Signing and rollback rehearsal passed. No production audio was supplied to the test fixture.

[Installed observations](fixtures/release-validation/operational-install-2612.14.2.json) · [Test record](fixtures/release-validation/live-audio-2612.14.2-tests.json) · [Optimised build](fixtures/release-validation/live-audio-2612.14.2-build.json) · [Signature](fixtures/release-validation/live-audio-2612.14.2-signing.json) · [Private rollback rehearsal](fixtures/release-validation/live-audio-2612.14.2-rehearsal.json)

## Conversation scrolling repair 2612.14.3

### Why scrolling appeared to stop

In the reported 6:10 pm to 6:13 pm interval, 12 of 18 microphone windows had a saved draft excerpt. Six had no text. All 18 still awaited full transcription at 6:33 pm. A draft can contain mistakes or cover only part of the recording.

There were 24,649 microphone entries without text between the recent speech and the previous words on Friday evening. The reader requested pages of recordings, then discarded empty passages for display. A whole page could yield no visible change and leave the reader at the same edge. No text by itself says nothing about whether an audio file contains speech.

### Changes in a539802

* Conversation now looks for earlier words in time order, including eligible drafts. Details keeps its own position in the complete list of recordings. Each read has a 250 ms cooperative budget, a 32,768 candidate bound including lookahead and a continuation. A request can advance at most six times through empty results. Loading, retry and reaching the beginning have separate states.
* Empty messages and a small set of standalone sound cues such as “(water running)” are hidden from conversation. Words alongside a cue, uncertain speech and deliberate repetition remain. This changes presentation only. Original media, transcript rows and the recording list are retained.
* The reader groups consecutive lines from the same source, speaker and draft state within each minute. It keeps a timestamp to the second, playback and screen access on each passage. It follows the newest words until the reader moves away. Return to live resumes following. A cancelled refresh no longer leaves the continuation bound to an unpublished interval.

### Checks

A read-only replay ending at 6:12:52 pm used the real laptop database and the linked debug reader. The next 100 recordings previously added zero visible passages. Each of two runs with the new reader added 100 earlier passages to the 10 already visible, in 124 ms and 48 ms. Each kept 110 distinct passages, the reading position and the independent recording cursor. Four of four sampled older references resolved to the same records in both runs. These are two load timings, separate from speech recognition latency, playback and physical screen presentation.

A hidden native Mac window using fictional speech scrolled through a quiet day to a prior conversation and returned to the newest words. The test also checked that the complete recording cursor stayed put. Other tests covered exact playback, saving a revised passage and retaining live words through a failed read and retry. [Example with fictional words](fixtures/release-validation/conversation-scroll-2612.14.3.png) · [Compact window](fixtures/release-validation/conversation-scroll-2612.14.3-compact.png)

A partial debug build lacked the Search module. The complete test build supplied it. A run that overlapped source edits was discarded. Vision twice read a sentence-initial capital I as the digit 1 next to the new time column. The fixture now begins with “We” and checks the exact projected sentence as well as the rendered text. The first optimised compile was stopped before packaging to improve draft contrast. The final optimised build started in a separate clean directory.

### Release validation

All 88 focused tests passed. The full headless run executed 2,089 cases with 30 skipped. One playback test still required the old “Partial transcript” wording on both a saved excerpt and a growing live line. It produced three failure reports including a timeout. Test-only Swift change `698235f` now checks the actual row for the transition from “Draft excerpt” to “Live”, with the same identity and the same four-second original playback. All eight playback cases passed. A wider rerun of the entire interface target and associated paging and excerpt tests executed 548 cases with seven skipped and zero failures. There was no second run of the entire project.

The five production Swift files in the clean optimised build still match the frozen commit. The signed bundle, the retained previous app, 43 release checks and an app exchange and rollback on a private APFS library passed. The rehearsal preserved the fixture history, privacy hold and erased intervals.

[Test record and read timings](fixtures/release-validation/conversation-scroll-2612.14.3-tests.json) · [Build](fixtures/release-validation/conversation-scroll-2612.14.3-build.json) · [Signature](fixtures/release-validation/conversation-scroll-2612.14.3-signing.json) · [Rollback rehearsal](fixtures/release-validation/conversation-scroll-2612.14.3-rehearsal.json)

### Recording laptop after the update

At 6:44 pm Brisbane time on 14 December, signed build `2612.14.3` replaced `2612.14.2`. The running process mapped the verified executable. The installer verified the previous signed app for rollback and checked that database metadata stayed unchanged during the exchange. The previous quit preference was restored. Microphone capture remained enabled and Mac audio remained off. No companion update or media cleanup ran.

The restart left a **6.157-second recording gap**. The next five microphone files decoded with a nonzero signal and covered 55 seconds without another gap over 10 ms between files. The first file spanned more than one timing range. All 29 screen records at that check had video references. The preview reported an interruption and resource pressure and also returned to windowed preview. The five files had no saved words at that check. Their signal alone cannot establish speech.

The 18 microphone windows from the reported interval were still pending at 6:45 pm. Scrolling now reaches earlier words independently of that backlog. This update does not accelerate recognition or confirm transcription accuracy. The hidden-window checks did not operate the installed dashboard. Physical interaction, latency, and sustained CPU under normal use remain unverified. [Installation and recording observations](fixtures/release-validation/operational-install-2612.14.3.json)
