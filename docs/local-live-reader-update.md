# Local Live conversation update

## Laptop build 2612.14.4

On 15 December at 11:27 am Brisbane time the laptop reopened the signed [history freeze repair](conversation-freeze-20261215.md) from `e4e4917`. The previous instance closed normally. The microphone restart gap was **6.337 seconds**. All five initial microphone recordings decoded with signal and 26 new screen frames had video references. The [installation check](fixtures/release-validation/operational-install-2612.14.4.json) verified the running app and retained predecessor. Physical scrolling in the installed dashboard remains unverified.

## Laptop build 2612.14.3

On 14 December at 6:44 pm Brisbane time the laptop reopened the signed reader from `a539802`. Conversation now skips empty recordings and standalone sound cues, groups related lines and retains exact playback and screen access. The recording list in Details remains available. A read-only replay across 24,649 microphone entries without text reached 100 earlier passages in one request in both runs. Full transcription of the reported drafts remained pending at 6:45 pm.

The restart gap was **6.157 seconds**. Five new microphone files decoded with signal and 29 new screen records had video references. The prior app was retained. [Native example with fictional speech](fixtures/release-validation/conversation-scroll-2612.14.3.png) · [Validation and limitations](live-audio-recovery-20261214.md#conversation-scrolling-repair-2612143) · [Installed build](fixtures/release-validation/operational-install-2612.14.3.json)

## Laptop build 2612.14.2

On 14 December at 3:17 pm Brisbane time the laptop reopened signed build `2612.14.2` from `8eaa251`. The app exchange left a **4.389-second recording gap**. All 33 microphone recordings in the initial check decoded to digital silence on the current virtual input. Two windows had split timing ranges. Local second-pass processing updated an earlier recording. Third-pass publication was verified on authored audio. Live speech, visible latency and the CPU target remain open. [Recovery journal and input selection](live-audio-recovery-20261214.md) · [Install receipt](fixtures/release-validation/operational-install-2612.14.2.json)

## Laptop build 2612.10.2

At 2:19 pm Brisbane time on 10 December, the recording laptop reopened signed build `2612.10.2` in the background. The running process mapped the verified executable from `749a962`. The installer verified the recording database during the app exchange and preserved the signed previous build for rollback. Microphone capture resumed after a **9.728-second gap**. The first four new microphone files covered 45 seconds with no further gaps over 10 ms. All seven new screen frames had video references. The four microphone files contained no saved words at that check. [Installation and fresh recordings](fixtures/release-validation/operational-install-2612.10.2.json)

Fourteen original recordings from the reported passages went through the normal Conversation reader in a headless replay. Five shared passages appeared once and the separately spoken short ending remained. All fourteen original files decoded in full and retained their playback links. One disputed number kept both readings. The full clean Swift suite reported 2,060 tests, 29 skipped and zero failures. All 69 focused reader tests passed. Physical first-word latency remains unmeasured on this build. [Source replay](fixtures/release-validation/conversation-overlap-2612.10.2.json) · [Signed build](fixtures/release-validation/conversation-overlap-2612.10.2-signing.json) · [Rollback rehearsal](fixtures/release-validation/conversation-overlap-2612.10.2-rehearsal.json)

## Laptop build 2612.10.1

The recording laptop reopened signed build `2612.10.1` in the background at 10:55:58 am Brisbane time on 10 December. The running process mapped the verified executable from `8c4b7a0`. The previous signed app is available for rollback. The installer checked the recording database during the exchange and restored the existing quit preference. The last microphone sample before the restart was at 10:55:55.619. The first new recording started at 10:56:00.873, a **5.254-second gap**. The next two microphone files covered 25 seconds with no further gap, and each of the first eight new screen frames had a video reference. [Installed app and recording observations](fixtures/release-validation/operational-install-2612.10.1.json)

By 11:01:33 am the laptop had saved 32 new microphone recordings with no further gaps over 10 ms and 63 screen frames with video references. Those recordings had no saved words at that check. Retrace followed the built-in microphone at 45% input volume. Three overlapping recordings covered 35 seconds. Their highest quarter-second level was −49.5 dBFS, below the detector’s active-window threshold. Whether someone spoke during that interval is unknown. The dashboard was closed after the background restart, so an updated on-screen timing was still outstanding. Mac-audio capture was off. [Operational observations](fixtures/release-validation/operational-install-2612.10.1.json)

The previous build took 4.249 seconds from captured microphone audio to an actual dashboard draw during the reported incident. In the paired headless replay, the new build delivered the first correct words to Live's controller in 1.314 seconds for microphone and 1.243 seconds for Mac audio with an older transcription already running. [Live delay investigation](live-speech-coverage.md) · [Signed replay](fixtures/release-validation/live-repair-2612.10.1-signed-contention.json) · [Signed rollback rehearsal](fixtures/release-validation/live-repair-2612.10.1-rehearsal.json)

## Laptop build 2612.9.1

At 5:56 pm Brisbane time on 9 December, the recording laptop reopened signed build `2612.9.1` in the background. The running app mapped the verified executable from `22b79d0`. The previous signed app is available for rollback. The updater checked the recording database during the exchange and restored the original quit preference. The last microphone sample before restart was at 17:56:09.005. Fresh recording began at 17:56:15.575, a **6.570-second gap**. [Installed app and recording checks](fixtures/release-validation/operational-install-2612.9.1.json)

The first 13 new microphone recordings had continuous coverage. By 5:59:59 pm the laptop had saved 21 recordings with no further gaps over 10 ms. Four already contained transcript text. All 60 new screen frames had video references. Mac-audio recording was off. Live paused under resource pressure and resumed. The monitor had observed no physical window draws during these checks. On the companion Mac both services were running at 5:57 pm, the worker reported ready and all 26 package files matched the installed manifest. [Operational observations](fixtures/release-validation/operational-install-2612.9.1.json)

Replaying the six original microphone recordings through the repaired reader produced 46 of 49 supplied words in order. The complete final phrase appeared once and both ends opened their original audio from search. The six original history entries were still awaiting full transcription after the update. A separate local recovery preserved 48 of the 49 words. The headless speed check delivered the correct first word for all 12 test utterances with a failed quality worker and 500 pending recordings. The full native test suite recorded 2,007 passes, 29 skips and zero failures. [Incident and recovery](live-speech-coverage.md) · [Both audio sources and search](fixtures/release-validation/speech-coverage-2612.9.1-signed-replay.json) · [Builds and tests](fixtures/release-validation/speech-coverage-2612.9.1-builds.json) · [Signing and rollback rehearsal](fixtures/release-validation/speech-coverage-2612.9.1-rehearsal.json)

## Laptop build 2612.8.2

At 6:43 pm Brisbane time on 8 December the signed app reopened in the background. The running process mapped the verified executable from `5ed880a`. The previous signed app is available for rollback. The updater checked that the recording database was preserved during the exchange. The last microphone recording before quit ended at 18:43:38.417. The first new one began at 18:43:44.260, a **5.843-second gap**. Mac-audio recording was off in the existing settings. The Mac was locked during the initial check for new screen frames. [Operational verification](fixtures/release-validation/operational-install-2612.8.2.json)

The laptop reader now shows five overlapping speech entries from the reported incident as two passages. Both neighbouring sound descriptions and all seven original recordings were available in a headless read of the same saved entries. In a separate hidden-window test, clicking the alternate ending opened its own AAC recording. The companion worker has the same manifest as the preceding package. At 6:41 pm both companion services were running and the worker reported ready. [Overlap and speed tests](fixtures/release-validation/live-reader-overlap-2612.8.2.json) · [Signing and rollback rehearsal](fixtures/release-validation/live-latency-2612.8.2-rehearsal.json)

The first 59 microphone files after the restart had continuous coverage. The locked console produced no new saved screen frames or visible draft measurements in that interval. The original clean test run exposed a dictation test that expected cancellation even when macOS Secure Input had already refused the paste. The corrected test verified both the revoked permission and the untouched private clipboard. With the same application code, 1,991 tests passed and 30 were skipped. [Clean build and test results](fixtures/release-validation/live-latency-2612.8.2-builds.json)

## Build 2612.8.1 on both managed Macs

At 11:39 am Brisbane time on 8 December, the recording laptop reopened signed build `2612.8.1` in the background. The last microphone recording before this restart ended at 11:39:34.455. The first new one began at 11:39:40.416, leaving **5.961 seconds** of missing microphone coverage. Both files had valid AAC headers. The app also registered 37 new screen frames with video references by 11:42. The signed updater preserved the recording database and kept the previous signed app for rollback. [Running app and database checks](fixtures/release-validation/operational-install-2612.8.1.json) · [Microphone measurements](fixtures/release-validation/laptop-capture-2612.8.1.json)

At 11:44 am the first 28 new microphone recordings covered 4 minutes 45 seconds with no further gaps. All 28 were still awaiting saved words at that check. No controlled utterance was verified, so this observation establishes recording continuity only. The first installation earlier that morning had produced both completed and provisional text. [Microphone and saved-word counts](fixtures/release-validation/laptop-capture-2612.8.1.json)

The companion started the matching quality worker at 11:37 am and reported ready at 11:38. It processed the same 10.73-second recording that had failed twice, then processed a separate full 15-second window. Each returned all 32 expected words with individual timings and one speaker turn. The quality results took 55 and 126 seconds over private HTTPS. All eight records present before this installation retained their original request and result hashes. [Companion verification](fixtures/release-validation/companion-install-2612.8.1.json)

At installation, microphone capture was enabled and Mac-audio capture was off. The acceptance recordings sent to the companion were authored test material. Sending personal recordings and marker context is a separate choice in **Settings → Audio → Private companion**. The laptop used its local short-window preview. The app averaged 46.37% of one CPU core over a 60-second sample. Physical caption latency, accuracy of speaker names on real calls and sustained CPU use still need measurement. [Signed update, tests and rollback](local-worker-padding-update.md)

## Initial installation of build 2612.7.3

The companion receiver and worker were ready before the recording laptop restarted. Its previous eight completed jobs retained their original results. A test recording sent from the laptop over private HTTPS received a renewable lease and returned timed words and a speaker turn. The source for both installations is `dcf51c8`.

The laptop quit normally at 11:20:51 Brisbane time and launched `2612.7.3` in the background at 11:20:53. The running process mapped the verified executable. The updater checked the recording database before and after exchanging the app bundles. The previous signed app remains in the private recovery directory. For this restart Retrace used its ordinary Quit option and then restored the existing confirmation preference. [Installed app, signature and timing](fixtures/release-validation/operational-install-2612.7.3.json)

The final microphone recording from the earlier build ended at 11:20:49.735. The new build began its first microphone recording at 11:20:54.828. Its first AAC contained 240,117 frames at 16 kHz and was saved at 11:21:09.857. The coverage gap was **5.093 seconds**. Mac audio was switched off at installation. The microphone entered local short-window preview. [Laptop capture measurements](fixtures/release-validation/laptop-capture-2612.7.3.json) · [Companion installation and speech check](fixtures/release-validation/companion-install-2612.7.3.json)

By 11:31 the new build had saved 60 microphone recordings. Three had completed text and a fourth had saved draft words. Retrace paused preview for 7.27 seconds under resource pressure and resumed it. The saved microphone audio covered that entire pause. The running app averaged 94.24% of one CPU core from 11:23:45 to 11:24:45. Its peak sampled resident memory in that minute was 3,119.9 MiB. These checks measure persistence and resource use. On-screen word latency and matched performance measurements remain open.

A second test on the companion exposed a defect on a 10.73-second recording. The worker recognised 32 words, then rejected them because its speaker model returned an extra 34-millisecond turn beyond the end of the audio. The same words in a full 15-second window passed. The companion receipt records both outcomes.

## Preparation and earlier rehearsals

Build `2612.7.3` from `dcf51c8` was prepared for this laptop on 7 December. Its signed package passed installation and rollback on private APFS history. Held and erased intervals kept the privacy-aware app in place. Cancelling the hold permitted the original November app to return. All 13 updater tests passed, including rejecting a signing receipt relabelled for a different build. The prepared recovery directory used 146.6 MiB. The final preparation check found build `2611.13.2` still installed. [Signing receipt](fixtures/release-validation/integrated-live-2612.7.3-signing.json) · [Rehearsal and preparation](fixtures/release-validation/integrated-live-2612.7.3-rehearsal.json)

The integrated candidate `2612.7.2` from `1b4343f` passed a signed APFS install and rollback rehearsal on 7 December. The installer refused to return to November while a fixture privacy hold or confirmed erasure was present. Cancelling the hold permitted rollback to the original signed bundle. The prepared recovery directory used 72.3 MiB. Its status check found the November build still installed. [Integrated rehearsal and preparation](fixtures/release-validation/integrated-live-2612.7.2-rehearsal.json)

On 7 December 2026, the signed Live reader from source `5b2083c` was prepared as local build `2612.7.1` alongside the running November build `2611.13.2`. Preparation took about 69 MiB of disk and completed while recording remained open. The installer keeps both complete signed applications on the same volume. Developer ID, hardened runtime, entitlements and the designated signing requirement matched the installed app. This clean optimised build took 560 seconds. Its executable hash is recorded separately from the previous build of the same source. [Signing receipt](fixtures/release-validation/local-reader-2612.7.1-signing.json)

A private APFS rehearsal installed the actual signed pair, retried installation, restored the previous app and retried rollback. An authored SQLite recording retained its inode, timestamps, bytes and readable text. The old companion catalogue identity query and its V1 schema continued working with the added search tables. All six installer checks passed. A separate HFS+ rehearsal found that filesystem refused directory exchange. Preparation now detects that before a recorder is asked to quit. Installed speech latency, screen permissions and capture continuity still require observations after the live update. [Rehearsal receipt](fixtures/release-validation/local-reader-2612.7.1-rehearsal.json)

## Operating the earlier November-to-December update

For the installed `2612.8.1` build, use the signed December pair and its recovery directory. [Current installation and recovery commands](local-worker-padding-update.md#app-only-install-and-recovery)

Use the repair checkout and a Python 3.11 or later interpreter. The paths below apply to this laptop.

```sh
cd /Users/stuartbond/backintime-audio-delivery-20261113
recovery="$HOME/Library/Application Support/Retrace Candidates/2026-12-07-integrated-live-2612.7.3-recovery"
python3 -B scripts/release_validation/install_live_reader.py status --recovery "$recovery"
```

During an agreed recording restart, quit Retrace normally. Run the install command, then reopen the application in the background. The helper checks the retired process, writers, signatures, exact previous build and recording database metadata. Record the last committed timestamp for each source before quitting and the first persisted timestamp after relaunch. Check both Live and the timeline, including an actual known spoken phrase and its saved audio.

```sh
python3 -B scripts/release_validation/install_live_reader.py install --recovery "$recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```

If the candidate fails after launch, quit it normally and run the rollback check before reopening the previous application. The November app cannot honour a saved privacy hold, a confirmed erasure, or an in-flight audio publication or companion job that uses the newer format. If any is present, the installer keeps the December app in place. Cancelling an unconfirmed hold through Retrace restores rollback eligibility once the other checks pass. An encrypted or unreadable store requires a privacy-aware reader to establish eligibility.

```sh
python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```

The inspector reads only the SQLite metadata needed for this check. A hold can exist solely in a committed write-ahead log. The installer reads that log using its existing shared-memory index and defers rollback when the index is missing. Rollback exchanges the two signed app bundles with the recording database in place.

The updater also supports a signed rehearsal. Supply a retained candidate and its signing receipt to the `rehearse` command. It uses authored SQLite history and temporary copies of the signed apps on APFS. Recording can continue throughout rehearsal and preparation.
