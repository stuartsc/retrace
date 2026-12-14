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
