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
