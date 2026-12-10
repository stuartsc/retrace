# Missing words during continuous speech

## 10 December 2026 · Repeated passages in Conversation

The main Conversation view repeated wording from adjacent draft recordings and completed first passes. Fourteen original microphone files in the two reports were verified against their media hashes. Their neighbouring files shared exactly 80,000 samples at 16 kHz. The old reader printed a 16-word passage twice and a 13-word passage twice. A separate local check of the shared and exclusive audio also found a short word spoken on two different occasions. The reader needs to preserve that distinction. [Aggregate replay and original-file checks](fixtures/release-validation/conversation-overlap-2612.10.2.json)

The first candidate shortened the long passages correctly on this history. An authored recording exposed a separate failure. A phrase spoken twice, with silence in the five shared seconds, was also shortened. That candidate was held before signing. The next revision checks where the speech occurred before it combines the readings.

When both recordings contain original words, the reader checks where their matching phrase was spoken before shortening either paragraph. The files encode their common five seconds separately. In the 12:34 example, the recogniser found six consecutive matching words at the end of the earlier file and fourteen at the start of the later file. The reader can use either rendering of those same samples. It also checks the parts unique to each recording for a second utterance. A conflicting number or uncertain repetition leaves both readings available.

Two drafts can briefly repeat a phrase while the check runs. When the audio confirms a shared phrase, Conversation keeps one reading and both original playback links. In Details each recording still has its complete excerpt. Reading older speech keeps its place as the wording changes.

Only passages visible in Conversation request this check. Live speech and dictation take priority. During the incident replay, the same twelve-word passage took 8.6 seconds to check with Metal and 246.9 seconds with a single CPU thread on the busy laptop. These single observations measure the background check after admission. Live preview latency has its own measurement below. The app honours the existing decoder setting and can use an installed local CPU model if Metal is unavailable.

The final source replay corrected five repeated passages and kept the separate short utterance. All fourteen originals were reachable through Conversation and Details. The signed update is running on the recording laptop. [Replay counts](fixtures/release-validation/conversation-overlap-2612.10.2.json) · [Laptop installation and resumed capture](local-live-reader-update.md#laptop-build-2612102)

## 10 December 2026 · Live delay on the recording laptop

At 10:23:09 am Brisbane time the installed `2612.9.1` app reported a real dashboard draw **4,249 ms** after the start of the microphone audio submitted for that update. The microphone callback took 5.6 ms. The recogniser started at 3,942.9 ms, returned words 261.1 ms later, and the visible text drew 45.0 ms after that. The audio start is the first sample of the submitted range. An independently labelled speech onset was unavailable for this observation.

The local preview paused for host load at 10:22:49 and 10:23:47, resuming after about 11 and 14 seconds. The microphone continued saving through these intervals. At 10:24:16 twelve microphone recordings had been saved in the preceding two minutes and one already contained draft text. The other recordings can include silence. The preceding release's 12 short headless tests timed first words at the controller with a worker that failed immediately. They did not exercise this delay on the installed Mac.

The old fallback gave an older transcription only 200 ms to yield once a complete 1.2-second speech window was ready. A load pause also revoked the input grant that tied previously recognised words to their recording. The repair signals older transcription as soon as a 250 ms probe detects speech. During a pause it keeps recognised words linked to their audio, stops inference and retains a single 400 ms lookback for recovery. Source and permission changes revoke the old grant. Thermal and memory protections still apply.

A signed replay held a real saved-transcription permit across speech onset and allowed 400 ms for its simulated cancellation to drain. Both versions used the same paced audio and decoder. The cold microphone opening reached Live in **2.402 seconds before** and **1.314 seconds after**. For Mac audio the figures were **2.490** and **1.243 seconds**. All four openings were correct on the repair. Search reopened the correct recording on both tracks. These are timings to the Live controller. [Paired timing, word coverage and original playback](fixtures/release-validation/live-repair-2612.10.1-signed-contention.json)

The checked-in benchmark now supports `--held-saved-permit`. A repeat using that option delivered all four correct openings in 1.03–1.31 seconds. The clean debug regression run passed 84 tests and skipped one optional native soak. [Repeat the contention check](../scripts/live_preview_benchmark/README.md) · [Clean regression results](fixtures/release-validation/live-repair-2612.10.1-clean-debug.json)

The signed update is installed on the recording laptop. Recording resumed after 5.254 seconds. The first 32 microphone files had continuous coverage. The dashboard was closed during the initial observation and no new physical draw timing was available. [Laptop recording, input level and display observations](local-live-reader-update.md#laptop-build-2612101)

## 9 December 2026

On the recording laptop, build `2612.8.2` showed fragments of a spoken test lasting several sentences. All six microphone AAC originals for the test decoded, matched their registered digests and covered 65.032 seconds on a single 16 kHz sample clock. Each neighbouring pair shared exactly 80,000 samples. There was no recording gap in the reported interval.

At inspection, all six recordings were awaiting further transcription. Four had saved short excerpts. The visible lines matched 17 of 49 reference words in order, and the saved excerpt rows matched 14. A blind local replay with a larger model and longer audio context matched 48 of 49 reference words in order and recovered the entire final tongue twister. This measure tolerates insertions. The personal audio, transcript and recording identifiers are kept off the repository.

## What went wrong

The fast local recogniser decoded successive 1.2-second slices independently. A word or phrase spanning those boundaries could lose its surrounding speech. The recording writer then picked only the longest consecutive group of successful results. A pause or an unfinished decode could leave words out of saved text even when those words had reached Live. The earlier timing check measured time to first words and could pass on a short fragment.

## Repair

- Start a local draft with the first 1.2 seconds, then revise that passage with more audio, up to five seconds. Prefer an acoustic pause for the next passage boundary. Each passage fits inside at least one original 15-second recording with its five-second overlap.
- Keep all returned passages that match exact source samples, including speech either side of a pause. Additional results for that recording extend its saved draft. A full transcription or a manual correction takes precedence. The recording continues to play in full.
- Show a growing passage in one place in Live. A saved excerpt offers **Play full recording** and indicates when its text is partial.
- Measure first words and whole-utterance coverage independently. Compare the previous and candidate paths on identical, paced speech. Report actual presentation on the physical display separately from headless callback timings.

## Paced results

Feeding the same recording to each version at its original speed produced the following results. Both used the bundled tiny model on the laptop, without a prompt. The native reader returned the same 65.023 seconds in each run, ending 9.375 ms before the physical file ended.

| Measure | Installed predecessor | Candidate |
| --- | ---: | ---: |
| Reference words in order, out of 49 | 35 | 46 |
| Whole final tongue twister | Missed | Recognised |
| Distinct speech passages published | 17 | 5 |
| First words from the start of the recognised sample range | 1.76 s | 1.73 s |

Coverage uses the latest revision for every passage observed during playback. The transient recent snapshot had expired some earlier words by the end of the test. These single-utterance timings end at the Live controller. Physical display latency and the 95th percentile across both sources need separate measurements. [Aggregate evidence](fixtures/release-validation/live-speech-coverage-2612.9.1.json)

## Reading a delayed result

A paced end-to-end replay also exercised the normal AAC writer, media registration, SQLite search and conversation reader. In the previous reader, a 300 ms delivery delay let a Live result grow by 90 ms past the last recognition input in a saved paragraph. Both results contained exactly the same 68 bytes of text. The reader repeated all 14 words. A separate two-word opening in a neighbouring original also appeared as its own paragraph.

The reader now compares the actual model-input ranges, the permissions at recognition time and the exact saved constituent. It folds the shorter original into the longer paragraph and keeps both playback choices. A changed ending or an independent repetition stays visible. The per-input byte counts live alongside recent sample ranges in memory. After a restart or eviction, pending older excerpts without that proof can still appear separately. A completed transcription uses its normal saved history.

The search test found and opened the opening phrase and the entire ending at their respective original recordings. Literal search matched the recogniser's two-word spellings. Compound spellings are a separate search-quality limitation.

On the final reader, the same recording with 300 ms of delivery lag produced three paragraphs. Across three fresh reads the saved conversation and the combined Live view both matched 46 of the 49 reference words in order. The complete tongue twister appeared once. The earlier two-word recording remained available as an alternative. All six original AACs were present, and search at both ends opened and decoded the expected original. [Final replay measurements](fixtures/release-validation/live-speech-coverage-2612.9.1.json)

Signed build `2612.9.1` is now running on the recording laptop. New microphone audio was saved after the restart. The six earlier entries were still waiting for full transcription when checked. [Installation and capture checks](local-live-reader-update.md#laptop-build-261291)
