# Live speech onset fixture

This fixture measures when the first words reach a recognition callback. A signed background executable feeds a stereo WAV at real-time speed. The two channels represent the microphone and permitted Mac audio. Both the normal stream and the Mac refusal fallback use Retrace's own recognition code. The fallback runs under the real governor with a controlled active-user state, measured thermal state and the host's Low Power setting.

Each authored utterance has a separate waveform. The oracle records its first nonzero sample when the waveform is inserted into digital silence. The harness checks the WAV hash, frame count, preceding silence and first sample before running recognition. The test uses Apple's Australian Karen synthesis voice. Human speech, Bluetooth, open speakers, pending-row load and display presentation have separate acceptance tests.

## Run on a Mac

Build the fixture from the repository root using the same Swift toolchain and package dependencies as Retrace. An installed en-AU timed speech model enables native recognition. The windowed run uses the already-configured Retrace Whisper model. Both runs leave capture devices and production recordings alone.

```sh
swift build --package-path scripts/live_preview_benchmark --product RetraceLivePreviewBenchmark
benchmark_bin="$(swift build --package-path scripts/live_preview_benchmark --show-bin-path)/RetraceLivePreviewBenchmark"
output_dir="$(mktemp -d)"
python3 scripts/live_preview_benchmark/run_signed.py --binary "$benchmark_bin" \
  --identity 'Developer ID Application: Your signing identity (TEAMID)' --output "$output_dir"
```

The runner copies the executable and Whisper libraries into a temporary background-only app, signs them, verifies the bundle and writes separate native and windowed JSON receipts. Its bundle identifier is `io.retrace.validation.live-preview`. Asset readiness and permissions are scoped to that identity. It never reserves or downloads speech assets. To regenerate the fixture independently, give the generator a directory with no existing fixture files.

```sh
python3 scripts/live_preview_benchmark/generate_fixture.py "$(mktemp -d)"
```

## Read the receipts

* `fedFrames`, `expectedUtterances`, `firstWordsObserved` and `missingPreviews` distinguish missing output from an unavailable engine. An unavailable exact model produces zero submitted frames and omits the missing count.
* `firstWordsSeconds` runs from the independently authored onset to the first nonempty hypothesis. A native word's sample location is included only when the recogniser provides a word boundary. Windowed Whisper provides a submitted audio interval. An untimed hypothesis must overlap exactly one labelled utterance for that interval to count.
* `initialWordAssessment` distinguishes agreement, number formatting, a missing leading string, omission and other substitutions. `firstWord` preserves the observed token. A textual suffix is evidence for a potential clipped word. Establishing acoustic clipping requires review of the original sound.
* Fallback counters distinguish silence, speech, displaced waiting windows, governor refusals, model completions and empty results. The cold and warm labels describe the first and second authored utterances in the same process. Operating system caches can persist across launches.
* The fixture has no visible window. The output reports zero observed draws. A visible-word p95 requires a separately observed in-window paint under Retrace's identity. Two utterances per track supply diagnostic examples.

The receipts and labelled WAV are in `docs/fixtures/live-preview-onset/`. The separate `whisper-context-20261203.json` records eight isolated synthetic fragments per encoder setting. It includes the original sample ranges, pinned model and library hashes, decoder settings and native output. Shortening the encoder context changed “invoice” to “voice”, produced “argument” over a previously empty fragment and made one marker fragment take over seven seconds. The production fallback retains the existing decoder settings.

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
