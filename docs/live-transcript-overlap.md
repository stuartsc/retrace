# Repeated lines in the Live conversation

## What happened on 8 December

The recording laptop was running build `2612.8.1`. Five completed microphone transcripts shown together came from five separate files. Each adjacent file in the two examples shared 80,000 original microphone samples with its neighbour, or five seconds at 16 kHz. Each transcript covered a whole file. The fast first pass had no timing for individual words, so its existing timed-word overlap check could not join these readings.

In one sequence, three files yielded the opening of a sentence, the complete sentence, and its ending. In a second sequence the final sound of a word fell outside the earlier file. An independent, local recognition of the five-second intersections located the duplicated phrases in the shared samples. The original seven displayed passages, including two neighbouring sound descriptions, retained their playback references. This check read existing recordings and their metadata privately.

## How the reader handles overlap

The reader matches the original recording store, track, generation, continuous sample clock, rate and exact shared samples before comparing words. It can recover those recording boundaries from saved manifests after restart. Fetching a page uses indexed paths and saved metadata.

When the complete passage accounts for its neighbours, the reader displays it once. **Overlapping recordings** opens the original readings and their individual playback and screen links. If the next recording captures a different ending, **Other ending** keeps the changed word with that recording. Short repetitions and readings without enough evidence stay separate.

Whole-file transcripts without word timing can leave a genuine repetition ambiguous. The grouping changes presentation only. The disclosure retains the complete text and audio for every alternative. On the exact source signed for `2612.8.2`, the seven reported entries became two speech passages and two neighbouring sound descriptions. All seven original media links resolved. An authored hidden-window test verified the rendered paragraphs, the changed ending and its own playback action. [Read-only native verification](fixtures/release-validation/live-reader-overlap-2612.8.2.json)

## Live speed

Earlier that day, nine first-pass transcript rows were saved 26–48 seconds after their respective recordings began. The median was 41 seconds. These are database insertion times. The old app had no surviving screen-draw measurement for the incident.

The capture path feeds the local speech recogniser directly. On this laptop the native Australian English streaming assets were unavailable. The earlier fallback selected the full CPU model. The repair selects the bundled smaller model with Metal on supported hardware and honours an explicit decoder choice. Active speech interrupts automatic saved transcription; that work can resume after 2.4 seconds of quiet. The reader now recognises actual scrolling into history and measures its first visible draft draw.

On the exact source signed for the combined repair, three signed headless replays used 500 pending recordings and a failed quality worker. All six microphone openings and all six Mac-audio openings were correct. First words reached the Live controller in 0.93–1.35 seconds on microphone and 0.94–1.12 seconds on Mac audio. Each track used two authored utterances repeated across runs. Physical speech-to-visible-words latency needs a separate measurement. [Per-source cold and warm measurements](fixtures/release-validation/live-reader-overlap-2612.8.2.json)

The recording laptop reopened build `2612.8.2` at 6:43 pm Brisbane time. Its companion worker reported ready. [Install and capture checks](local-live-reader-update.md)
