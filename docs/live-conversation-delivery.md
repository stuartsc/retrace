# Live conversation delivery

8 December 2026

For the 30 December candidate, see [the native Conversation checks and installation status](fixtures/release-validation/2612.30.13/README.md#release-checks). The installation details below describe earlier builds.

The first release must show words from the microphone and permitted Mac audio
while recording continues. A broken quality worker or a long transcription
queue must not delay either preview. Speaker-labelled history is independently switchable. Recent erasure and verified-blank storage have separate opt-ins. Floating captions and vocabulary hints are optional.

**Installed on 8 December.** The recording laptop runs `2612.8.2`. The reader brings overlapping speech into one passage and retains each original recording. The companion Mac reported ready with the matching worker. Across the three laptop updates that day, measured microphone restart gaps were 5.09, 5.96 and 5.84 seconds. [Installation record](local-live-reader-update.md) · [Repeated speech investigation](live-transcript-overlap.md)

**7 December signed candidate `2612.7.3`.** The app and its staged companion worker contain the same source revision, `dcf51c8`. The app signature, entitlements and bundled 77.7 MB optional preview model were verified before installation. [Signature and exact source](fixtures/release-validation/integrated-live-2612.7.3-signing.json)

The clean debug suite reported 2,012 Swift tests, 28 skipped and zero failures. All 247 Python checks passed. An independent optimised build passed signing. During compilation an older Swift process continued after its build had stopped. Its 109 intermediate files were removed before the final app target began. The signer verified that the new build regenerated all 107 app object files and four module files. The local quality worker also passed a real inference check with its locked runtime. The private APFS update rehearsal installed the signed app, protected held and erased history from an unsafe rollback, then restored the November app on a disposable library. The prepared recovery copy occupies 146.6 MiB. [Full validation and source manifest](fixtures/release-validation/integrated-validation-2612.7.3.json) · [Installation and rollback rehearsal](fixtures/release-validation/integrated-live-2612.7.3-rehearsal.json)

In the headless replay, the packaged model produced both microphone and both Mac-audio openings while 500 older recordings waited and the quality worker was offline. For complete recordings the measured p95 to the Live controller was 1.273 seconds on microphone and 0.993 seconds on Mac audio. A draft linked to the correct saved track was searchable within 300 milliseconds of commit across the complete and short recordings. Revoking preview before words returned kept both drafts out of search. The signed benchmark identity lacked the timed Australian English files for Apple streaming. The remaining checks include visible words on the installed app, recogniser rollover, simultaneous-stream refusal on the device and physical audio routes. [Two-track replay and recognition coverage](fixtures/release-validation/integrated-live-backlog-2612.7.3.json)

| Release | What Stuart can expect from the candidate | What still needs delivery or measurement |
|---|---|---|
| Live conversation | Both permitted tracks can produce words while the quality worker is offline. Live and the optional captions panel share revisions. | Physical first-paint latency, open-speaker double-talk and panel exclusion across displays and Spaces need a supervised run. |
| Speaker-labelled history | A quality pass returns timed speaker turns. A targeted retry can improve uncertain wording. The same paragraph keeps manual edits and playback. | Automatic names need verified results with enrolled and unknown voices across microphone, calls and Bluetooth. |
| Privacy and storage | A reversible five-minute hold precedes confirmation. Retained audio at each boundary is verified sample by sample. New digitally silent recordings can share disk blocks. | Two-Mac erasure under the installed identities and physical playback still need acceptance. Current history has no original per-channel readings to prove silence. |

The speaker test used two enrolled Australian readers and two unfamiliar readers. At the preselected naming threshold, the corrected worker recognised the right voice on 13 of 13 eligible studio clips, 12 of 13 simulated VoIP clips and three of 13 narrowband telephone clips. It assigned no name to the 12 unfamiliar clips in each condition. The narrowband result misses the 75% recall requirement. Suggested names and manual corrections remain available. [Held-out speaker measurements](fixtures/release-validation/public-speaker-matching-20261207.json)

The current target supersedes the November five-second target below. Measure
speech onset to the first visible words for each source at p95 under two
seconds with 500 pending recordings and a failed quality worker. Report missing
previews and cold, warm, rollover and fallback cases separately. Check eligible
saved drafts become searchable within two seconds of recording commit.

## 7 December evening · Progress on the three releases

The private two-track replay ran with 500 pending recordings and a failed quality model. All four expected utterances reached the Live controller. With complete recordings, p95 was 1.29 seconds on microphone and 1.01 seconds on Mac audio, with two utterances per track. Both native Timeline searches opened the matching recording. In the early-stop case the slower search was visible within a measured upper bound of 403 milliseconds after commit. The signed test had no window. Physical first paint and Apple streaming under the installed identity still need measurement. [Replay measurements](fixtures/release-validation/live-backlog-20261207.json)

On the same 23 human-recorded Australian studio sentences, the production MLX quality model made five word substitutions in 283 words (1.77%). CPU and Metal Whisper small each made seven errors (2.47%). All three retained the 11 annotated numbers, nine names or days and four negations. The sample contains two sentence readers. No one in this corpus was enrolled for automatic naming. [Corpus and attribution](../scripts/speech_accuracy/public_audio.md) · [CPU and Metal results](fixtures/release-validation/public-au-asr-20261207.json) · [MLX quality results](fixtures/release-validation/public-au-mlx-20261207.json)

A 30-minute supervised slot is provisionally reserved for 8 December at 11:15 am Brisbane time. It covers room-speaker echo during simultaneous speech, microphone and headset routes, visible captions and moving the panel between displays and Spaces. The appointment starts no tests or capture automatically. Physical checks and the three matched hour-long baseline/candidate comparisons have separate acceptance records.

The quick two-track measurements used a 77,694,699-byte tiny Whisper model previously available only in the validation directory. The local release packager can now include those exact bytes and the upstream licence inside the signed app. **Use included fast preview model** in Audio settings selects it without a download or a file picker. The selection survives an app move or update. Existing CPU and custom-model settings still apply until the user selects it. A package without the model omits the button. This model is limited to provisional words. [Model licence](https://github.com/openai/whisper/blob/main/LICENSE) · [Signed package verifier](../scripts/release_validation/verify_signed_bundle.py)

The included tiny model made 30 errors in 283 words (10.60%) on the same 23 Australian sentences. It retained nine of 11 numbers, all nine names or days, and all four negations. The MLX quality pass retained all 11 numbers and made five word errors overall. Each model decoded complete statements for this accuracy comparison. [Tiny model results](fixtures/release-validation/public-au-tiny-preview-20261207.json)

The public speaker test exposed a separate quality-worker fault. A missing aggregate speaker measurement could reject the complete transcript even though the worker identifies voices from a separate clean part of each turn. On the exact 2.9185-second public recording that reproduced the fault, the corrected, separately started worker returned eight timed words and one unnamed turn with no voice library. An unusable clean sample leaves its speaker unknown. An incompatible embedding dimension still fails the model contract. This result establishes a cause of failed quality jobs in the candidate. The installed November backlog has a separate history. [Real recording replay](fixtures/release-validation/quality-missing-speaker-20261207.json)

On the integrated build's signed two-track replay, the tiny model returned all four opening words. Time from speech to the Live controller was 1.31 seconds at p95 for microphone and 1.09 seconds for Mac audio (two utterances each). Eligible drafts were searchable within 443 ms of commit across the early and full recording tests. Revoking the preview while both tracks were decoding left zero provisional search results. The microphone draft rendered “approve the payment” as “approve the pain”. [Integrated replay](fixtures/release-validation/integrated-live-backlog-2612.7.2.json)

The earlier worker could run a targeted repair, but the app never queued one. Importing a quality result now schedules exactly one retry when the worker identifies an uncertainty. Both tracks keep their sample identities, current wording remains searchable, and new speech takes precedence. A promoted revision updates the same conversation, including when the reader is part-way through history. Failed inference can be retried. A recognised number or negation requires particular care when two decodes disagree. [Repair and queue implementation](../scripts/retrace_companion/repair.py)

The signed first-release reader and its rehearsed November rollback are staged locally. Build 2611.13.2 remained running during headless validation. The companion service on the networked Mac still uses its October worker. The five-minute privacy feature and prospective blank-storage optimisation have independent controls. [Erasure and recovery](audio-privacy-delivery.md) · [Wording and storage](audio-wording-and-blank-storage.md) · [Companion release](companion-worker-upgrade.md)

The integrated `2612.7.2` candidate passed a separate clean optimised build and a clean debug run of 1,999 Swift tests, with 28 skipped and zero failures. The private update rehearsal exchanged the signed apps, proved that a held or confirmed erasure prevented an unsafe rollback, and reopened the original November fixture after cancelling a hold. Both managed Macs were still on their earlier operational software. [Build and source receipt](fixtures/release-validation/integrated-validation-2612.7.2.json) · [Private app exchange](fixtures/release-validation/integrated-live-2612.7.2-rehearsal.json)

One MCP test on the final build observed a macOS connection reset when it expected an empty read from a closed connection. The same frozen suite passed on repetition. The test now accepts either form of closure within the original deadline and still verifies which request reached the app. Three consecutive complete 31-test gateway runs passed with that assertion. The production gateway and the app binary are identical across this test adjustment.

## 7 December evening · Installation and quality worker

The signed Live reader is build `2612.7.1` from `5b2083c`. On private APFS, a rehearsal installed it, reopened the fixture history, rolled back to the exact previous bundle and verified the same history. The candidate has been retained on the laptop. At preparation time the installed and running app was still `2611.13.2`. [Signing record](fixtures/release-validation/local-reader-2612.7.1-signing.json) · [Rollback rehearsal](fixtures/release-validation/local-reader-2612.7.1-rehearsal.json)

The companion answered over its private connection. Its October receiver and worker lack the new execution-lease and readiness tables. Each Mac already had all five pinned model files. A real test of the original locked environment reproduced a failure opening the authored WAV because the audio decoder was absent. The corrected lock includes SoundFile, CFFI and pycparser. On the laptop the offline fixture then recognised its three required words, returned a speaker turn and produced a clean 256-dimensional acoustic embedding. A separate private loopback receiver refused work while its worker was unavailable and replayed a deletion receipt safely. Production server readiness, actual microphone-to-visible-text latency and enrolled human naming accuracy each need their own measurement.

The wording regression exercised a correction through a new segmentation, restart, search and exact playback in a private SQLCipher store. All-channel pre-conversion tests distinguished digital zero from opposed stereo channels and very faint speech. Existing recordings lack that evidence. The new storage and erasure work is exercised against disposable media.

### Privacy of saved markers

The candidate checks both the saved marker and the time covered by a proposed edit. The same check applies to spoken-marker retries, restored markers, and copied evidence in companion proposals. SQLite checks the privacy permission again when committing. An open marker window drops its words and pending selections on a privacy change. The MCP bridge also checks permission before handing response bytes to the network.

Private SQLite, offscreen window and loopback HTTP regressions cover a pause during a write or response, moving a hidden note onto a visible date, and preserving markers outside the five-minute interval. Their results belong to the frozen integration run. Historical erasure and installation are verified separately.

### Spoken markers recovered during transcription

The quality worker can recover a missed “purple banana” on the microphone. To qualify, every sample from the first word through the last must have been captured while that exact rule revision was enabled and admitted by the playback and echo checks. New recordings save a small receipt alongside their file registration. Historical recordings without a receipt are ineligible. Each timed word must have an ASR probability of at least 0.95. That threshold is a conservative heuristic awaiting evaluation on human speech.

Recovery attaches to an existing occurrence when timings overlap, respects Undo, and stays silent. Disjoint repetitions retain their own markers, including two phrases within one coarse Live interval. A phrase can span adjacent source-verified AAC files. A repair may add a missed occurrence when its accepted result matches the original quality evidence. The native regression uses a private SQLite store, authored AAC, real file registration, overlapping deliveries and a restart.

## 7 December · One conversation in Live

Stuart found that even the revised dashboard made him compare a live caption,
a list of saved recordings and a preparation indicator to follow a few sentences.
The reading view now gives the words and available speaker names one column.
It opens on the latest conversation. Find searches recorded history, Mark adds a
timeline marker, and Details opens the original recordings, related screens and
preparation status. A recording with no words has a playback entry in Details.

New capture supplies a bounded in-memory link between the original audio, the
samples used for recognition and the committed transcript. When that link is
conclusive, saved words or a speaker correction can take over a paragraph while
the reader stays in place. Actual repetition and separate audio tracks keep
their identities. A legacy recording without a provable link keeps its own
entry. Search and playback still resolve the original recording or exact turn.

The main reader uses the full current set of authorised live utterances. Floating
captions keep their three-line limit. Quiet capture, an ordinary preparation
queue and a healthy worker occupy no space in the transcript. A capture, save
or worker fault has a short notice. A failed history read offers Retry while
available live words continue.

In an offscreen exercise, the draft “west pear” became “west pier” in the
same paragraph. A later revision added a speaker name. Incoming speech left
the older paragraph being read within one point of its original position.
Returning to live showed both new voices. Playing the new Mac-audio passage
resolved its six-second AAC excerpt. Both screenshots use fictional dialogue.
[Desktop view](fixtures/live-transcript-reading/conversation-reader.png) ·
[Narrow view](fixtures/live-transcript-reading/conversation-reader-compact.png)

The clean debug run at `5b2083c` reported 1,955 Swift tests, 24 skipped and
zero failures. Two additional offscreen checks exercised source changes and
scrolling across a 620-row history. The clean optimised app passed Developer ID
signing and entitlement checks in a disposable bundle. Build 2611.13.2 remains
installed. The laptop's quality-worker check reported a missing runtime before
claiming any work. Measuring live speech latency and naming accuracy still
requires a device run. [Reader validation](fixtures/release-validation/conversation-reader-20261207.json)
· [Signing record](fixtures/release-validation/static-signed-5b2083c.json)

During validation, SwiftPM selected the Command Line Tools 26.1 SDK even with
Xcode selected. The permission-banner preview then failed to compile because
the compiler could not find Apple's `PreviewsMacros` plugin. Passing
`--sdk "$(xcrun --sdk macosx --show-sdk-path)"` resolves the installed Xcode
SDK explicitly. A standalone SwiftUI preview type-checked with that SDK.
The relocated build also retained an absolute path to the earlier Sparkle
dependency cache. Packaging resolved the locked dependency again from the local
archive and verified all 116 framework files and links, the executable and the
copied resources. The existing Python 3.11 installation ran the signing check
after Homebrew Python 3.14 failed to load its XML parser.

## 7 December · Reading transcription progress (earlier design)

The installed dashboard showed a new card for each 15-second recording. A recent
recording could have saved words even while earlier recordings were still waiting.
The repair groups consecutive waiting recordings and keeps each one's playback
and screen actions in the disclosure. The newest saved words and newest refined
words are computed from readable passages in the presented history. The arrow
goes to the exact passage and holds the reading position. Likely silence has
its own expandable line. Opening a group preserves its individual recordings
through unrelated screen updates. **Return to live**
resumes following. When the loaded page has no words, **Find earlier words**
checks up to three older pages per click using the existing cursors.

The all-history view also used the year 1 as its lower bound. The speaker
catalogue rejected that date before reading its saved turns, which could produce
an orange refresh warning even with valid local history. Live and local speaker
search now intersect the requested dates with the catalogue's supported range.
The external command continues to validate the dates it receives.

The offscreen fixture renders the native dashboard with a live microphone draft
and two fictional saved passages from different sources. It uses a private window
that never becomes visible or key. The first test run found that AppKit withheld
SwiftUI's virtual accessibility buttons from that window. Vision read the live,
draft and refined lines from the rendered pixels. The native fixture then invoked
the actions attached to the mounted buttons. It confirmed that the arrow brought
an offscreen passage into view, its position stayed within one point when fresh
audio arrived, and **Return to live** reached the newest recording. A separate
check read two pages of retained speaker turns from private SQLite with the
companion disconnected. Physical mouse, VoiceOver and live first-paint timing
require a visible session. [Native dashboard preview](fixtures/live-transcript-reading/live-transcript-reading.png)

The first full test run used a private 3.5 GiB memory volume because the recording
disk was already below its 20 GiB reserve. Seven quality-routing tests encountered
the real reserve before reaching the lease and worker conditions they were testing.
Their private fixtures now supply a free-space reading. One byte below the
reserve, the transport must keep the original AAC and refuse the new quality
job. At the reserve, it can publish the same AAC byte for byte. The app continues
to read free space from the destination filesystem.

At source `0dfb2dd`, the full headless run passed 1,918 tests and skipped 24,
with zero failures. The separate clean optimised arm64 build took 728.09 seconds.
The installed app still reported build 2611.13.2. [Validation results](fixtures/release-validation/live-transcript-reading-20261207.json)

## How a recording becomes searchable

```mermaid
flowchart TD
    M["Microphone"] --> A["Capture samples separately for each track"]
    S["Permitted Mac audio"] --> A
    A --> R["Save original AAC and recording entry"]
    A --> P["On-device live recognition"]
    P --> L["Dashboard Live and optional captions"]
    P --> D["Eligible draft matched to the saved recording"]
    R --> D
    D --> T["Timeline search and authorised MCP queries"]
    R --> Q["Queue original audio for full transcription"]
    Q --> H["Full text and available speaker turns"]
    H --> T
    H --> U["Targeted review of uncertain passages"]
    U --> T
```

Each full recording covers 15 seconds. The next starts ten seconds later, so words across the join have sound on both sides for transcription. Live receives samples as they arrive. Search can show a saved provisional excerpt while the full pass waits. The recording stays available for playback and later review.

## 6 December live preview work

### Searchable local preview excerpts

Audio settings has a separate **Make local preview words searchable (trial)** switch, off by default. With it enabled, Retrace checks the track, recording generation, sample clock and original audio when a recording is saved. It can publish a continuous excerpt already returned by the local decoder. If recognition is still running, the first recording with matching samples can receive its words for up to 60 seconds. Retrace retains the fingerprints for that check. Missing audio between two excerpts cannot become a searchable phrase.

Search labels the excerpt as a provisional preview. Its link is to the recording as a whole. The original keeps its place in the normal quality queue. The full pass can replace the excerpt, including after restart. Turning the trial off revokes pending excerpt writes while the live recognisers continue.

At `b1ce8f7`, seven private tests passed. With 500 older rows waiting and a deliberately unavailable quality model, both microphone and Mac-audio excerpts appeared in Timeline search and through an existing read grant in MCP. After recovery, processing the original audio replaced both excerpts. Separate cases exercised missing words, overlapping ranges, changed audio, withdrawn permissions, privacy holds and a decoder returning after the save. The fixture uses authored words and real AAC and SQLite. A signed end-to-end recogniser replay and the playback check against the durable media registration are separate checkpoints.

The signed end-to-end replay exposed a timing limit in this first version. A cold recognition took 29.2 seconds while a release build was running. Both full recordings were already saved and their later words missed the index. The next run with the same source executable made “purple” searchable on microphone and “7” on Mac audio within 404 and 406 ms of their respective commits. Each decoded recording matched its own original waveform. In a third run, capture input ended after 1.2 seconds while preview permission remained active. Real words returned 682 and 523 ms after the save checks and also missed search. The fixture checks one recording per source, independently signs each replay and preserves the missed outcomes. [Three signed recording and search measurements](fixtures/live-preview-onset/signed-recording-excerpts-20261206.json)

At `2410035` a searchable excerpt also requires the recorder's durable registration for the exact file, track, original sample range and generation. If registration fails, the original recording stays in the transcription queue. Eight private tests passed. In two signed runs with registered media, both tracks returned a provisional search result. The four upper bounds on time from recording commit to exact selection ranged from 159 to 323 ms. The test also records which words from Live were absent from each saved excerpt. A short recording still missed the one-time lookup on both tracks. [Registered microphone and Mac-audio results](fixtures/live-preview-onset/signed-recording-excerpts-manifests-20261206.json)

At `90bafc3` both the Live and Timeline players open verified in-memory bytes for a saved excerpt. Private AAC and SQLite tests reopened both tracks after restart and rejected same-duration substitutions at the original pathname. Seventeen focused tests passed, including a real privacy hold during muted playback. An earlier development run mixed a newer Swift module interface with an older compiled implementation and crashed before playback. Rebuilding those components together fixed the test executable. Routine validation used no visible window or audible output.

At `12c7ac8`, twelve focused tests passed. The continuous-recording case held a recogniser on both tracks while recordings starting at 0, 10 and 20 seconds were saved. The delayed words appeared once in the first matching recording. Later words appeared in the fourth recording. Other tests revoked permission, let the result expire, edited or deleted the row, replaced its file and completed full transcription first. These use controlled recognition and native recording and search.

The signed local Whisper replay now covers both outcomes on the same authored input. With permission active, Timeline found the late microphone and Mac-audio excerpts 255.54 and 259.86 ms after the raw recording insert completed. Search followed the matching recogniser callbacks by 8.81 and 8.10 ms. When Live was explicitly stopped with both results pending, the saved rows and index remained empty of those words. All six recordings across three replays matched their own source audio. The microphone produced “Approve the pain.” for the opening of “Approve the payment”, so the draft label remains important. In a normal 15-second recording, search found the selected later excerpts after 16.54 and 5.32 ms. The earlier Live phrases were outside those saved excerpts. [Signed late arrival, explicit stop and normal recording](fixtures/live-preview-onset/signed-recording-excerpts-late-20261206.json)

An independent check replayed the three saved measurement reports. The checker now rejects a claim that late words were saved before a stop unless the recording showed them at that point. It also checks that the reported matching decoder callback occurred among the measured late returns. All six track results passed. Ten Python checks and four native benchmark checks passed, including closing the SQLite timing observer twice while another observer owns the connection.

### Live recognition and capture

The quality pass now reads the same verified audio as playback. Automatic catch-up and a manual run both preserved the existing draft when a different AAC file of the same size and duration appeared at the original path. An intact recording behind it still made progress. The database repeats the check before promoting the words. The Finder action also verifies the saved recording and hands Finder a reference to the original file. Eighteen headless UI checks passed on the Finder change. They used a substitute for the Finder window and covered an unrelated capture write, a privacy hold, a changed row and a replaced file. [Quality pass](https://github.com/stuartsc/retrace/commit/33c5af6ed517b1532d9e0ed4ed5c817ed09b42bd) · [Finder action](https://github.com/stuartsc/retrace/commit/97ddc3b)

The signed background baseline on this M1 Max measured 18.96 and 29.42 seconds to the two Mac-audio opening words. Apple's exact Australian English module reported that it needed preparation for the validation identity. In the first simultaneous replay, the microphone occupied the local recogniser for more than 30 seconds and Mac audio lost four opportunities to run. Neither track published either expected opening before its display window expired. All 125,113 authored samples per track survived recording and AAC decoding, with 500 older rows waiting and an independently failed quality model. This reproduced a missing preview while recording stayed healthy.

The fallback now shares one model between both sources and gives a waiting source the next turn. A failed Apple capacity probe preserves the running fallback until capacity changes. CPU recognition skips shader compilation during device discovery. A separate Metal comparison reproduced the original backend's output on eight authored windows, with one shader library shared by two concurrent Metal owners. The default decoder and historical recordings retain their existing format.

The optional floating captions panel subscribes to the dashboard's words. Its window is registered before text is drawn. The recorder checks window exclusions before admitting an image. The optional panel still requires a physical multi-display, Spaces, keyboard-focus and recorded-pixel check.

Audio settings now offer **Request Metal for local previews (trial)**. A user can choose an existing local Whisper model for draft words. Settings distinguishes the configured choice from the model the running decoder actually used. If that file disappears or fails to load, the preview tries the configured speech model once under the same work permit. Changing the preview choice drains affected local sessions. A healthy Apple recogniser on the other track can continue. The trial starts switched off.

### Signed two-track replay

Each row used one recogniser shared by microphone and permitted Mac audio, 500 waiting SQLite rows and a quality worker with a missing model. The cells measure from acoustic onset to the first recognised words at the production controller. The replay ran at background priority on the M1 Max alongside compilation.

| Local fallback | Mic “approve” | Mic “purple” | Mac “disapprove” | Mac “seven” | Openings returned |
|---|---:|---:|---:|---:|---:|
| Configured small model, CPU | 19.16 s | Missed | Missed | Missed | 1/4 |
| Configured small model, Metal | 3.16 s | 3.14 s | 3.47 s | 3.56 s | 4/4 |
| Tiny model, Metal, first run | 2.85 s | 1.59 s | 3.00 s | 1.10 s | 4/4 |
| Tiny model, Metal, repeat | 1.85 s | 1.63 s | 1.95 s | 1.22 s | 4/4 |

Both tracks decoded to exactly 125,113 saved AAC frames in each run. Each source received inference time on the configured CPU path. Its two completed inferences took 18.41 and 20.45 seconds. Some words reached the controller after their 30-second display window had expired. Both Metal runs with the smaller model preserved the four expected openings, including the negation. Earlier isolated windows misheard “payment” as “pain”. Apple's timed en-AU module required preparation for the signed validation identity. A visible-word percentile, speaker accuracy and sustained energy still require separate measurements.

The tiny GGML file came from a locally cached MLX snapshot. Two offline conversions produced the same SHA-256. The app keeps its existing default model. The [signed comparison](fixtures/live-preview-onset/signed-preview-comparison-20261206.json) includes each track's recorded sample count, missed openings, timings, backend request and the signed executable fingerprint.

Starting the tiny model during the first recording buffer gave mixed results. In the first pair, the first microphone word improved from 1.45 to 0.97 seconds and Mac audio from 1.38 to 0.91 seconds. In the reverse-order pair, the microphone slowed from 1.41 to 2.31 seconds and Mac audio from 1.35 to 2.37 seconds. Both tracks returned every expected opening and saved every sample in all four runs. The private preloading experiment stays out of the application. [Paired measurements](fixtures/live-preview-onset/preparation-pairs-20261206.json)

Two more signed replays used the same model selection that Audio settings uses at `09776a1`. With the small trial file selected, all eight opening words across both runs were correct, from 0.94 to 1.33 seconds after speech began. A third replay deliberately offered an invalid file. The controller reported the configured replacement and returned all four openings in 1.20 to 1.39 seconds. The receipts attribute the requested file's hash only when that file actually decoded audio. Both tracks saved 125,113 samples in every replay with a failed quality worker and 500 older rows waiting. These are controller timings for synthetic speech. [Results through Audio settings](fixtures/live-preview-onset/signed-audio-settings-20261206.json)

The laptop's separate quality-worker check returned `runtime_missing` on a disposable recording queue. The worker declined the job before model loading or speaker identification. The exact arm64 Python 3.11.16 interpreter exists, but 40 of the 99 required packages had no compatible payload in the inspected offline caches. Those include Torch, MLX and pyannote.audio. All four pinned model snapshots were present. The two speaker binaries and the two configuration files matched their checksums. The large Whisper weights were present under the expected digest and were not rehashed. Readiness on the companion Mac requires its own check. [Laptop readiness and cache inventory](fixtures/release-validation/laptop-quality-readiness-20261206.json)

### CPU on the installed build

During one minute on AC power, installed build 2611.13.2 used 20.90 CPU-seconds, averaging 34.83% of one core. The median five-second reading was 13.08%. The last two intervals reached 109.38% and 103.82%. A separate macOS process counter agreed to 0.01 seconds. Low Power Mode was off and a Swift compilation was running. A two-second sample taken afterwards found Whisper doing numerical work and showed Vision and capture in the call stacks. The observation did not measure how much CPU each component used. The required three matched hour-long comparisons are still outstanding. [Installed CPU observation](fixtures/release-validation/installed-cpu-20261206.json)

The performance acceptance script previously treated native Mach ticks as nanoseconds. On this M1 Max one tick spans 125/3 nanoseconds. A private helper used 0.750092 CPU-seconds by the corrected collector and 0.750015 by its own CPU clock. The collector now records the original ticks and timebase and marks older native readings with missing units as inconclusive. The dashboard uses a separate macOS CPU counter. Fifty collector tests passed. [Calibration](fixtures/release-validation/cpu-counter-calibration-20261206.json)

### Full build and repeated tests on 6 December

At `8effe6a` the clean debug build reported 1,917 tests, 24 skips and zero failures. All 178 Python checks and four standalone Swift benchmark tests passed. A separate clean optimised build passed Developer ID and entitlement verification. In the signed two-track replay with 500 waiting recordings, delayed words reached Timeline 236 ms after the microphone recording committed and 249 ms after the Mac-audio recording committed. Explicit stop withheld both pending drafts. The signed application stayed closed. [Build and signing](fixtures/release-validation/validation-8effe6a-20261206.json) · [Signed audio replay](fixtures/live-preview-onset/signed-recording-excerpts-8effe6a-20261206.json)

An extra real-model test found a word-timing defect outside the ordinary suite. With a contextual prompt, the tiny model returned four word ends beyond the 10.73-second authored recording, extending to 18.29 seconds. The configured small model kept its contextual and unprompted words inside that same recording. Native CPU cancellation returned control in 35 and 63 ms in two checks, and the model transcribed again after each cancellation. Timing accuracy and prompt handling need separate checks from cancellation.

At `2099eb4`, a transcript with incomplete word timing opens its original recording. Retrace keeps the full recognised text for search and preserves genuine repeated words. The two later transcription passes also take the track from the original microphone or Mac-audio recording. They recheck the recording and file before saving new text or marking a failed attempt. A privacy hold or replaced recording can therefore stop a late result.

The authored recording contains 32 reference words in 10.73 seconds. With the tiny model, ordinary recognition made one word error and supplied usable times for 31 of the 32 recognised words. With prior text supplied as context, it missed the final 14 reference words and supplied usable times for 12 of the 18 it recognised. The standard small model recognised all 32 reference words in both runs. It supplied usable times for all 32 without the prompt and 31 with it. Every retained interval had positive duration and ended inside the recording. These figures describe one synthesised voice.

An initial version repeatedly scanned pending recordings to check their source. Both refinement queues now use the existing status and audio-path index. With 800 historical batches and 3,000 unrelated raw recordings in a private SQLCipher database, the two queries took 49,154 and 49,547 SQLite instructions. A recording with conflicting source information stayed available and the next eligible recording could proceed.

The clean debug suite at `2099eb4` reported **1,931 Swift tests, 24 skipped and zero failures**. All 178 Python checks and four tests in a separately rebuilt benchmark package passed. The clean optimised build took 317.64 seconds and passed Developer ID, signing requirement and entitlement checks. Its application bundle stayed closed. A further nine tests ran with the cached tiny model, and the standard model ran the timing regression. Two Apple Speech checks skipped because the validation process lacked the required Australian English assets. The laptop's locked speaker worker runtime was absent, and the companion's private health route timed out again at 9:56 pm Brisbane time. [Build, real-model and worker checks](fixtures/release-validation/validation-2099eb4-20261206.json) · [Signing](fixtures/release-validation/static-signed-2099eb4.json)

In three signed headless replays, both saved tracks matched their separate source waveforms while 500 older recordings waited and the quality worker was unavailable. Words returned after the save became searchable in Timeline **268 ms after the microphone recording committed and 211 ms after the Mac-audio recording committed**. Stopping preview before the words arrived kept both pending drafts out of search. In the full 15-second replay, both excerpts were searchable within 17 ms of commit. The four correct opening words reached the controller in 0.94–1.33 seconds. The tiny model still heard “approve the payment” as “Approve the pain.” The replays drew no windows. Physical first-paint latency, everyday accuracy and speaker naming remain open. [Signed two-track measurements](fixtures/live-preview-onset/signed-recording-excerpts-2099eb4-20261206.json)

The clean debug build of the Audio settings and two-track preview at `09776a1` took 649.54 seconds. The complete Swift suite ran 1,890 tests with 24 skips and zero failures in 431.94 seconds. The separate clean optimised build took 778.79 seconds. Its disposable signed bundle passed deep verification against the installed app's signing identity and entitlements. The two explicit native speech replays again skipped because the exact Australian English speech files required preparation for the test identity. The later searchable-excerpt code has its own results above. [Source, tests and optimised signing](fixtures/release-validation/validation-20261206.json)

The clean debug build at `f984aba` completed. With a simultaneous optimised build, four test cases produced eight failed assertions among 1,883 tests (24 skipped). Two checks timed out waiting for the governor's real monitor and shutdown callbacks. A deferred-repair test timed out before decoded audio entered inference. A changed-AAC test assumed that the first released work permit meant the CPU had already saved its replacement text. The unchanged debug executable then passed all 1,883 tests with the same 24 skips. A separate 90-second governor observation also completed. These repeats do not identify the cause of every scheduling delay.

The clean optimised build at the same source commit passed deep Developer ID signature verification and matched the installed app's signing requirement and entitlements. The signed bundle remained closed. The two explicit native Apple speech replays skipped before recognition. Neither the signed build nor the authored controller timing establishes physical first paint or working Apple Speech on Stuart's installed app. [Full run, rerun and signing](fixtures/release-validation/validation-f984aba-20261206.json)

Baseline on branch `repair/audio-delivery-20261113` at `c19fbbd`, with build
`2611.13.2` installed:

- The microphone already feeds Apple's in-memory recogniser with partials
  enabled. The Live view waits for an actor's cached queue status before
  publishing the draft, and its initial visibility waits for history validation.
- Production audio-session wiring uses the default refusal for Mac audio.
  Both sides of a conversation need independently observable capture, durable
  save and text state, including an explicit privacy-blocked outcome.
- The paced, authored microphone test was run headlessly against the existing
  debug test bundle on 3 December. XCTest reported `supported` for the required
  assets and skipped the test. It produced no latency or accuracy measurement.
  The November interpreter trial measured about four seconds to first words
  and misheard “approve”. It did not measure first paint under Retrace's identity.
- Track onset, recogniser append, first partial and visible presentation on a
  common continuous clock. Measure recognition errors, durable backlog and
  worker readiness independently. Source checks, signed installation and Mac
  acceptance each need their own result.

## Source and headless verification

At 8:57 pm Brisbane time on 6 December, the configured private route to the companion Mac timed out before returning a worker health response. Its documented SSH route also timed out. The laptop's separate locked quality runtime was absent. The local preview tests ran independently. Speaker labels from either managed worker could not be verified in that session. [Laptop readiness check](fixtures/release-validation/laptop-quality-readiness-20261206.json)

The repair branch now sends microphone and permitted Mac-audio samples to separate
on-device preview sessions. Native presentation times, capture callback times,
recogniser appends and partials remain distinct. The Live conversation subscribes
to partials without waiting for saved recordings or screen history. An onscreen
text draw acknowledges presentation. Native Mac-audio capture requires its
permission and exclusion checks to succeed. Original PCM enters the recording pipeline
before it reaches the secondary echo-analysis queue. Saving proceeds asynchronously.

The quality worker has a separate readiness endpoint and an isolated, offline
runtime. It checks package versions, model and embedding identity and an authored
inference fixture before taking work. A 500-recording private queue exercised
fault reporting, recent speech priority and a reserved turn for older work.
The fixture for the readiness endpoint used an authenticated loopback connection.
Neither managed machine has been provisioned by this change.

At `a569bc5` the clean debug run executed 1,840 tests, skipped 22 and found two
failures. The UI fixture let screen history return while asserting all history
was blocked. The marker fixture needed a private storage directory. Once fixed,
it exposed a real failure when the user's acknowledgement sound was enabled.
The provisional chime opened the playback gate before the utterance endpoint could
settle the marker. The marker now updates visually on the partial, then chimes on
confirmation. At `d1d0392` the focused run executed 56 tests, skipped one and
recorded zero failures. The clean optimised build at `1e8e4aa` passed.

The signed headless preview identity found Australian English in the locale
catalogue. The exact timed module returned `supported`. It admitted zero
utterances and the harness has no onscreen drawing surface. A physical latency
percentile, speaker-naming calibration, open-speaker/route checks and matched
M1 Max energy measurements remain outstanding. The installed application is
still build `2611.13.2`.

## Accuracy, speed and storage receipts

The signed, authored Mac-audio fallback replay at `3a32868` recognised both
first words, “disapprove” and “seven” (shown as “7”). They arrived after
15.073 and 15.840 seconds from independently labelled speech onset. The native
runtime took 10.186 seconds to initialise on this run. Two quiet windows were
skipped and one waiting preview window was superseded. No screen draw was
measured. A separate faster run took 3.84 and 6.11 seconds. Neither run met
the two-second target. Shortening the Whisper encoder context changed “invoice”
to “voice” and produced “argument” for an empty fragment. The candidate keeps
its existing decoder configuration. The audio, reference sample positions,
signed results and comparison are in `docs/fixtures/live-preview-onset/`.

The quality worker now retains anonymous voices across adjacent compatible
remote jobs using clean single-speaker intervals. Suggestions remain distinct
from manual names. The laptop's one-job fallback resets its anonymous identities
between jobs. Critical-word and repetition tests protect repair and overlap
decisions. The 62 companion and 25 audio-worker Python tests exercise the
production code with private fixtures. Named-speaker precision and recall still
require an enrolled, held-out corpus.

Five native storage tests staged a new 24-bit ALAC file, verified retained
integer samples and mapped a correction two seconds before a cut. Private
SQLCipher tests showed why a successful SQLite function return can coexist
with a busy checkpoint. The new check requires the three result values and a
zero-byte on-disk WAL. The separate read-only historical audit takes an
explicit offline snapshot. Six tests confirmed its per-source accounting and
input immutability. Historical V23 AAC alone cannot establish pre-encode
all-channel digital silence. These checks have erased no user history.

### Scoring transcripts and speaker labels

The [offline evaluator](../scripts/speech_accuracy/README.md) reads the same versioned output as the quality worker. It measures full-transcript word error and word error within timed phrases separately. An authored case with four correct words merged into one eight-second row had zero lexical errors and eight time-anchored errors. This preserves the distinction between correct words and usable playback links. Other fixtures check negations, decimals, adjacent voices at the exact sample boundary, unknown speakers and abstentions. Reports separate each input source and physical route. They contain aggregate counts.

Twenty scorer tests and ten worker publication tests passed in the private evaluation. These are software checks. Stuart's 98% naming precision and 75% recall targets still require measured results on independently labelled human speech with previously enrolled speakers, unknown speakers and thresholds fixed before evaluation.

On 6 December the documented evaluation locations contained four authored onset utterances using the same synthetic voice. The separate names and overlap fixtures also use that voice at two speaking rates. The Outlook adapter files matched their two pinned digests and the five declared model files existed in the four cached snapshots. The documented evaluation locations contained no independently labelled human test set paired with worker requests and results. The speaker-naming precision and recall denominators therefore remain zero for this release. [Scoring inputs](../scripts/speech_accuracy/README.md)

### Encrypted search-index erasure

A private SQLCipher database exercised the production audio index and its insert, update and delete triggers. An ordinary deletion hid the word from search while its bytes remained in an index segment. With core and FTS5 secure deletion enabled, compaction removed three invented terms from the vocabulary, shadow segments and the original decrypted pages. The neighbouring transcript remained searchable and its bytes remained readable. A reader holding an older snapshot kept cleanup pending. After it released its snapshot, the production checkpoint returned complete and the write-ahead log measured zero bytes using fresh filesystem attributes.

The test covers this database and its index. Media replacement, cached results and erasure on the companion Mac still need end-to-end verification before the product can report that a user's recording was erased. FTS5 documents the index format used when secure deletion runs. [SQLite FTS5 secure deletion](https://www.sqlite.org/fts5.html#the_secure_delete_configuration_option)

## Integrated playback, search and privacy

The full clean debug run at `3a32868` ran 1,862 tests, skipped 22 and
exposed two failures. The old recording test rejected every Mac-audio file
even when it passed the capture policy. Its replacement verifies independent
Mac recordings and microphone-only spoken markers. Repeated native AAC
decodes could also vary by one Int16 unit on a few samples. This reproduced
on the earlier decoder. At `328f416`, exact playback uses one native serial
decode queue with the original signed 16-bit buffer. Tests still require
bit-for-bit equality.

A private Timeline fixture with 500 waiting recordings exposed a separate
search failure. A new library without speaker history tried to initialise
the companion before showing a saved draft. At `55ae1f1` a genuinely absent
speaker library permits the native draft to appear. A stored library still
requires revision checks. Exact selections in the agent interface use the
same decision. Saved-draft timing and speech-to-screen timing are measured
independently.

At `0a03473`, ten eligible drafts all appeared in Timeline search and opened
the expected 15-second AAC recording with 500 older rows waiting and a broken
local Whisper worker. Across five recordings per source, p95 from recording
commit to the first correct search result was 11.842 ms for the microphone
and 12.415 ms for Mac audio. The fixture supplied final recognition events.
It exercises the production save, index and search path. The timings are in
`docs/fixtures/live-preview-onset/saved-draft-search-20261203.json`.

At `350577b` a private recording database can durably hide the five minutes
preceding a specified click, restore them on cancellation and reject
intersecting writes after confirmation or restart. A shared-file inventory
protects neighbouring rows pointing to the same media. It can scan legacy
metadata and runs after the hold commits. Fifty-eight focused tests passed,
including real SQLCipher readers, pending audio selection and exact playback.
The control remains unavailable. Capture pause, open playback, cached results,
physical deletion, search-index compaction and companion reconciliation
still need to join before a user can receive an erasure receipt.

The clean optimised product at `3a32868` passed Developer ID verification in
a disposable bundle with the installed app's signing requirement and
entitlements. The bundle stayed closed and was removed after verification.
The signing receipt and the packaging verifier are in
`docs/fixtures/release-validation/` and `scripts/release_validation/`.

## On-device GPU comparison

The M1 Max already had a tiny MLX Whisper model. In a separate offline
experiment, a single recogniser received the two authored channels at
real-time speed and revised its words every 400 ms. It returned the correct
opening word for all four phrases within 0.44–0.89 seconds on both replays.
Three of the four opening drafts were wrong on each replay. “Disapprove”
first appeared as “Disappear”, and “Purple” first appeared as “Table”.
Both corrected as more sound arrived. The settled text still spelt “Keira”
as “Kira”. Each channel delivered all 125,113 source frames.

This comparison used a developer Python environment and the cached model.
It measured recognition callbacks. The current Retrace fallback, its
governor, window drawing, human speech and system energy need separate
measurements before switching engines. The complete partials, timings and
input fingerprints are in
`docs/fixtures/live-preview-onset/mlx-tiny-paced-20261203.json`.

## Final source verification

On 2 December, the [source manifest](fixtures/phased-audio-20261113/receipts/validation-source-20261202.json)
recorded the sizes and SHA-256 hashes of 848 files at `c19fbbd`. The
[debug receipt](fixtures/phased-audio-20261113/receipts/validation-debug-20261202.json)
records one successful `swift package clean` step. Build and test results
come from the separate runs on 3 December below.

The clean debug suite at `0a03473` reported 1,867 Swift tests with 22
skipped and zero failures. All 96 Python tests passed against the same
source. A separate clean optimised build at `d7b713e` passed Developer ID
verification. Its application sources and runtime resources match the debug
run. The two commits differ in one test file and this journal. An explicit
native speech replay skipped both cases because the timed Australian English
module was unavailable to XCTest. The locked quality-worker runtime was
absent on the laptop. Its dependency checks and private fixtures ran
independently of a production inference run.

The signed application stayed closed. Build `2611.13.2` remains installed,
and recorded history is intact. The physical latency, speaker-calibration,
system-load and erasure gates are open. The full source fingerprints, test
counts, build timings and signed executable digest are in the
[validation receipt](fixtures/release-validation/validation-20261203.json).
