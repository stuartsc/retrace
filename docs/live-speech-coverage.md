# Missing words during continuous speech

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
