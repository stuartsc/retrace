# Live speech onset fixture

This fixture measures when the first words reach a recognition callback. A signed background executable feeds a stereo WAV at real-time speed. The two channels represent the microphone and permitted Mac audio. Both the normal stream and the Mac refusal fallback use Retrace's own recognition code. The fallback runs under the real governor with a controlled active-user state, measured thermal state and the host's Low Power setting.

Each authored utterance has a separate waveform. The oracle records its first nonzero sample when the waveform is inserted into digital silence. The harness checks the WAV hash, frame count, preceding silence and first sample before running recognition. The test uses Apple's Australian Karen synthesis voice. Human speech, Bluetooth, open speakers and display presentation have separate acceptance tests.

## Run on a Mac

For the microphone and Mac-audio fallback that a fresh installation selects, run the signed conversation replay with `--only conversation --recording-excerpts full-recording --bundled-default /Applications/Retrace.app/Contents/Resources/LivePreview/ggml-tiny.bin`. The runner checks the shipped model hash, seals it into the validation app and leaves both decoder preferences unset. The receipt verifies that the normal selector actually decoded with that model. Times in this replay end at recognition delivery. A visible draw in the installed reader must be measured separately.

Build the fixture from the repository root using the same Swift toolchain and package dependencies as Retrace. An installed en-AU timed speech model enables native recognition. The windowed run uses the already-configured Retrace Whisper model. Both runs leave capture devices and production recordings alone.

```sh
cp Package.resolved scripts/live_preview_benchmark/Package.resolved
RETRACE_TEST_DISABLE_FILE_LOGGING=1 nice -n 15 swift test --jobs 2 --force-resolved-versions --package-path scripts/live_preview_benchmark
nice -n 15 swift build --jobs 2 --force-resolved-versions --package-path scripts/live_preview_benchmark --product RetraceLivePreviewBenchmark
benchmark_bin="$(swift build --package-path scripts/live_preview_benchmark --show-bin-path)/RetraceLivePreviewBenchmark"
output_dir="$(mktemp -d)"
python3 scripts/live_preview_benchmark/run_signed.py --binary "$benchmark_bin" \
  --identity 'Developer ID Application: Your signing identity (TEAMID)' --output "$output_dir"
```

The runner signs the debug executable and Whisper libraries in a temporary background-only app and verifies the signature. Its bundle identifier is `io.retrace.validation.live-preview`. Speech assets and permissions are scoped to that identity. The replay requires a debug build with file logging disabled and uses existing local models.

The default run produces three receipts. `native` checks Apple's streaming service. `windowed` forces the Mac-audio fallback. `conversation` sends both authored tracks through the production preview controller and recording pipeline together. It starts with 500 waiting SQLite rows and deliberately fails the quality model load. A successful recording receipt requires both new AAC files to decode to exactly 125,113 samples each. Add `--only conversation` to run just this case. For an offline model comparison, add `--preview-model /absolute/path/to/model.bin` and optionally `--metal-preview`. Those selections apply to the fixture process. A Metal run uses the ordinary Audio settings model-selection path through temporary, in-memory preferences. An explicit CPU model is a fixture override. The report gives the digest of the requested file and records it as the decoded model only when the shared preview recogniser confirms that file produced a result. A replacement or a missing preview remains visible in the receipt.

To regenerate the fixture independently, give the generator a directory with no existing fixture files.

```sh
python3 scripts/live_preview_benchmark/generate_fixture.py "$(mktemp -d)"
```

## Read the receipts

* `fedFrames`, `expectedUtterances`, `firstWordsObserved` and `missingPreviews` distinguish missing output from an unavailable engine. An unavailable exact model produces zero submitted frames and omits the missing count.
* `firstWordsSeconds` runs from the independently authored onset to the first nonempty hypothesis. A native word's sample location is included only when the recogniser provides a word boundary. Windowed Whisper provides a submitted audio interval. An untimed hypothesis must overlap exactly one labelled utterance for that interval to count.
* `initialWordAssessment` distinguishes agreement, number formatting, a missing leading string, omission and other substitutions. `firstWord` preserves the observed token. A textual suffix is evidence for a potential clipped word. Establishing acoustic clipping requires review of the original sound.
* `firstCorrectOpeningSeconds` times the earliest correct opening from the same recognised span or sample boundary. If a draft changes, the clock advances to the arrival of the correction. Repeated dashboard snapshots count once.
* Fallback counters distinguish silence, speech, displaced waiting windows, governor refusals, model completions and empty results. The cold and warm labels describe the first and second authored utterances in the same process. Operating system caches can persist across launches.
* The fixture has no visible window. The output reports zero observed draws. A visible-word p95 requires a separately observed in-window paint under Retrace's identity. Two utterances per track supply diagnostic examples.

The receipts and labelled WAV are in `docs/fixtures/live-preview-onset/`. The separate `whisper-context-20261203.json` records eight isolated synthetic fragments per encoder setting. It includes the original sample ranges, pinned model and library hashes, decoder settings and native output. Shortening the encoder context changed “invoice” to “voice”, produced “argument” over a previously empty fragment and made one marker fragment take over seven seconds. The production fallback retains the existing decoder settings.

## Searchable recording excerpts

Add `--only conversation --recording-excerpts full-recording` to the signed replay command to verify that both local Whisper streams produce a searchable excerpt. The replay uses an unavailable Apple recogniser, the real shared local decoder, 500 outstanding recordings and a failed quality worker. It pads the pinned WAV with digital silence until both sources reach their first 15-second save. The independent excerpt setting is enabled in the disposable process. The fixture tests one recording on each track.

The recorder checks eligible windows after its raw SQLite insert commits and the AAC is registered for playback. A window already submitted to the recogniser can still supply a draft while its original capture permission is active. The fixture searches the words Whisper returned and resolves each matching Timeline result. It checks the source, AAC digest, frame count and decoded waveform against both authored tracks. It reports recognition of the reference words separately.

Use a new output directory with each short recording comparison. Both modes feed 19,200 samples per track.

- `--only conversation --recording-excerpts stop-at-first-window` flushes the original recording input while both Live streams stay authorised. Each track is checked for searchable words independently. A matched late result needs the same recording generation, continuity interval, sample range and text, with a native return timestamp after the initial lookup.
- `--only conversation --recording-excerpts revoke-at-first-window` waits for both recording decisions, reads each saved row, then calls the Live controller’s capture stop. The report distinguishes a draft already present, a reservation stopped with empty search, and any publication whose order relative to stopping cannot be established.

The timing receipts measure from the raw recording INSERT’s SQLite PROFILE callback and from a uniquely matched native decoder return to the first observed exact search selection. A five-millisecond poll and the exact selection checks add measurement overhead. The final capture offer and post-insert lookup also bracket the time from commit. The callback measurement for first words in Live is independent. This headless fixture covers one file per source.

## Live speech while saved transcription holds a permit

Add `--held-saved-permit` to the bundled full-recording replay. The existing governor grants the benchmark one automatic saved-transcription permit before playback starts. When live speech requests cancellation, the fixture waits 400 ms before releasing it to simulate a native decoder unwinding. The signed benchmark still uses the same authored WAV, shipped model, 500 waiting rows and verified recording searches. The extra workload runs only when requested.

```sh
python3 scripts/live_preview_benchmark/run_signed.py --binary "$benchmark_bin" \
  --identity 'Developer ID Application: Your signing identity (TEAMID)' --output "$(mktemp -d)" \
  --only conversation --recording-excerpts full-recording \
  --bundled-default /Applications/Retrace.app/Contents/Resources/LivePreview/ggml-tiny.bin \
  --held-saved-permit
```

Compare the two revisions using the same benchmark code and model. Read `heldSavedPermit` for the observed cancellation and release times from replay setup. The runner rejects a missing cancellation or a simulated unwind outside 400–650 ms. Compare `firstCorrectOpeningSeconds` against the authored onset on each track and check the exact recording search outcomes. The test measures recognition delivery in isolation. [Retained 10 December comparison](../../docs/fixtures/release-validation/live-repair-2612.10.1-signed-contention.json)

## Retained 3 December run

The signed background executable on the M1 Max reported the exact en-AU timed Apple transcriber as `supported`. The Australian locale also appeared in Apple's installed-locale list. Neither source submitted frames to that unavailable module.

Under forced simultaneous-stream refusal, the production local fallback published both expected Mac-audio first words. “Disapprove” took 15.07 seconds from its labelled onset, and spoken “seven” appeared as “7” after 15.84 seconds. The first inference took 14.36 seconds, including model initialisation. Two quiet windows skipped inference. Of four speech-like windows, three decoded and the newest two displaced one waiting preview during the slow start. Original recordings use a separate writer. The two-second release requirement remains open.

## Australian English asset inventory

Run this headless check to see which speech engines this Mac already has permission and assets to use. It reads each configured module's status and the existing legacy-recogniser authorisation. It submits zero audio frames.

```sh
python3 scripts/live_preview_benchmark/run_signed.py --inventory-only \
  --identity 'Developer ID Application: Your signing identity (TEAMID)' --output "$(mktemp -d)"
```

On 3 December, all 13 SpeechTranscriber configurations and all 10 DictationTranscriber configurations selected en-AU and returned `supported`. Apple defines this state as requiring an asset download. Both locale lists also contained en-AU. The legacy recogniser reported that the service and on-device recognition were available, with permission `notDetermined` for the signed validation identity. Consequently, no alternative met the conditions for submitting the microphone and Mac-audio fixtures. The detailed receipt is `docs/fixtures/live-preview-onset/signed-apple-asset-inventory-20261203.json`. [Apple asset states](https://developer.apple.com/documentation/speech/assetinventory/status) · [Apple speech permission](https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition)

## Comparing a cached MLX model

Use an existing Apple Silicon Python environment with `mlx-whisper` installed
and a local model snapshot. The script replays the two channels of the authored
WAV together and measures when a single shared recogniser returns partial
words. Run it from the repository root and choose a new output filename.

```sh
python scripts/live_preview_benchmark/mlx_paced_preview.py \
  --model /absolute/path/to/local/whisper-tiny-mlx/snapshot \
  --output /tmp/retrace-mlx-paced-report.json
```

Each utterance has separate times for the first nonempty draft and the first
correct opening word. Compare these with the settled text and the captured
wrong guesses. The first inference in the cold run loads the model, and both
sources subsequently reuse it. The test reads the published audio fixture
offline. Live window drawing, the app's processing governor, physical input
and human speakers need their own measurements.
