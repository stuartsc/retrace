# Retrace transcription checkpoint · 22 December 2026

## Goal

Speak normally and see a single conversation within two seconds. Preserve both sides, the words, speaker corrections and links to the real audio and screen. Improve the same text in the background without making the laptop sluggish. Use the managed companion when ready and authorised. No monitoring or repeated feedback should be needed from Stuart.

## Verified starting point

The recording laptop runs signed 2612.21.2 from 40ecb0c. The public delivery branch was at 0da9e35. The delivery checkout also has private history. Publish only descendants of the public tip. See [prior tests and rollback](transcript-review-20261221.md). The preview is useful. Keep it responsive and retain the revision safeguards. Use local headless checks. Leave original recordings, previous history, privacy settings and rollback material intact.

The local logs from 04:55 to 15:56 Brisbane time showed 257 completed second-pass comparisons. Two saved changes, 50 equivalent readings and 205 declined proposals do not establish accuracy. There were 711 failed work lookups across both later passes and 221 contextual skips. These are attempts, not unique recordings. Both local reviews use Whisper large-v3-turbo. The contextual review requires preceding text on the same track. Only microphone recordings were observed in this sample.

## Source checkpoint · 8410abb

The public branch now contains the transcript review changes. The original measurement grouped read timeouts, a busy connection and other errors together. A private SQLite reproduction with about one million rows exceeded the 250 ms deadline. Both previous selectors succeeded in a later warm read of the laptop database, so the cause of each of the 711 logged failures remains unknown. Read failures now distinguish busy, time budget and privacy deferrals.

* Review uses bounded pages and a saved position in memory. Every fourth turn checks the newest speech again. Pass 3 looks for preceding words on the original track before selecting work. Its fast path can handle up to 8,192 earlier-pass rows, then falls back to chronological pages. The first implementation took 52 page reads for three contextual candidates on the seven-day sample. The revised selection took four. The same read-only run found 24 second-pass candidates in 27 reads. This measures selection, not inference speed.
* Pending live excerpts use a different queue. A full day of waiting speech could indefinitely delay repair. With no fresh work, one idle repair may now start after three recent attempts under the existing resource checks. The oldest first-pass job retains its turn. No extra parallel model or new permission is needed.
* A four-word match between a hint and the saved recording removes the matching sentence and later words from the recogniser's hint. The original surrounding text stays intact and is checked again before saving a correction or recording that a comparison kept the original wording.
* Revision checks guard deliberate repeats and critical words. A short saved beginning can gain a bounded continuation with a unique match and individual word evidence. Changed sentence-opening capitals use a local linguistic check. A new review flag allows another comparison under the revised rules in the normal review window. No backlog reset, schema change or bulk rewrite was run. A restored older app can revisit new review flags.

## Headless checks on the recording laptop

The focused run passed 72 tests. The native replay used the same 32-word authored Australian English recording in three scenarios, real AAC, local Whisper large-v3-turbo on Metal, SQLite and search. No recording bytes changed. The tests now require all words and all four key phrases in each scenario.

| Scenario | Previous word errors | Updated word errors | Updated key phrases |
|---|---:|---:|---:|
| Second pass, missing word | 0/32 | 0/32 | 4/4 |
| Third pass, repeated hint | 1/32 | 0/32 | 4/4 |
| Third pass, unrelated hint | 0/32 | 0/32 | 4/4 |

On a separate read-only laptop sample of 12 recent microphone excerpts awaiting repair, one proposed longer reading qualified, seven proposals changed protected terms, three had quality warnings and one lacked support. No candidates were saved by the probe. These are decisions without a reference transcript. Neither model confidence nor the number of changes measures accuracy.

The live recogniser, speaker naming, system-audio setting and recording formats are unchanged. Everyday accuracy, the two-second live target, sustained background throughput and matched energy and CPU remain unverified.

## Reading older conversations · 6893e33

The first candidate passed the hidden reader test on macOS 26.1 but stopped at 200 of 500 passages twice on macOS 15.7.4. A clean build of the previous source (40ecb0c) failed at 200 there too. With paragraphs of different heights, the system moved the end of the document after a jump. The reader could miss the request to load the next page. Expanding the prefetch distance for long jumps alone got to page five but missed the last few lines.

The final change completes an explicit End or Command–Down jump against the revised height, with at most two immediate corrections. A long jump can request one page near the end. Ordinary wheel movement retains its previous threshold. No delayed scroll callback runs after a new input. All eight hidden reader tests passed on macOS 15.7.4. The recording laptop ran 358 selected tests including the Metal replay, with one opt-in wake test skipped and no failures. No dashboard was brought forward.
