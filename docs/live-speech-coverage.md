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
