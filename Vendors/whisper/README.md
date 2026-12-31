# Bundled whisper.cpp

This checkout carries an **arm64** macOS 13+ build of whisper.cpp **v1.8.2**,
upstream commit `4979e04f5dcaccb36057e059bbaed8a2f5288315`, with CPU
cancellation, deferred Metal shader compilation and an optional CPU review shortcut. The public `whisper.h` matches
that upstream commit byte for byte (SHA-256
`0525b758571ab71c00ddd8ea2845f74af7c62dfa5100c5586655f75bdc5ef4be`).

`lib/` contains `libwhisper.dylib`, its two versioned aliases, and five retained
ggml libraries: base, CPU, BLAS, Metal and the backend registry. The aliases are
regular copies. Swift uses `module.modulemap` and the headers under `include/`.
Packaged apps resolve libraries from `Contents/lib`; release verification must
reject developer-directory runtime paths. Models are selected/downloaded by the
app and stored outside the application bundle.

## CPU cancellation repair

[`patches/v1.8.2-cancellable-cpu-graphs.patch`](patches/v1.8.2-cancellable-cpu-graphs.patch)
passes the owned abort token into each scheduled encoder/decoder graph and the
private language-detection path. A scoped cleanup clears borrowed backend
callbacks only after synchronous graph execution has joined. The public ABI and
uncancelled graph operations stay unchanged.

The CPU backend checks cancellation between graph nodes. An individual BLAS
operation and external encoders remain noninterruptible. The generic registry
does not expose Metal cancellation; this patch does not establish Metal support
or a worst-case bound for every model and input.

On 19 October the real small-model tests joined cancellation in 0.0076 s with
English selected and 0.0625 s during automatic language detection, then reused
the model successfully. The unpatched English case took 12.233 s. Full text,
timed words and spans on both uncancelled authored regressions were unchanged.
See [the recovery ledger](../../docs/recovery-20261019.md) for limits and receipts.

## First-use Metal shader compilation

CPU-only Whisper enumerates all bundled backends at first use. In a 3 December
CPU diagnostic this enumeration spent 7.84 seconds compiling GPU shaders.
The [Metal patch](patches/v1.8.2-lazy-metal-library.patch) defers compilation
until a Metal context or encoder asks the device for its library. Concurrent
contexts share that first compilation.

On the M1 Max, CPU decoding requested zero shader compilations and two
concurrent GPU contexts requested one. Eight authored windows produced the
same text before and after the change on CPU, and separately on Metal.
The [native receipt](tests/lazy-metal-validation.json) records the file hashes,
words, timings and limits of the comparison. When both preview preferences
are unset and the app includes a compatible `ggml-tiny.bin`, provisional
windowed previews request Metal with that model. Without the bundled model,
the default uses the configured model on CPU. An explicit decoder or model
choice in Settings takes precedence.

## Rebuild the native libraries

Use an isolated source and build directory. Verify the exact upstream commit,
then check and apply both patches with `git apply --check` and `git apply`.

```sh
cmake -S . -B build-retrace \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 -DBUILD_SHARED_LIBS=ON \
  -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF \
  -DWHISPER_COREML=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_BLAS=ON -DGGML_BLAS_VENDOR=Apple -DGGML_OPENMP=OFF
cmake --build build-retrace --config Release --parallel 2
```

For the CPU cancellation repair, stage `build-retrace/src/libwhisper.1.8.2.dylib`.
Remove all three absolute build rpaths (`ggml/src`, `ggml/src/ggml-blas`, and
`ggml/src/ggml-metal`) with `install_name_tool -delete_rpath`, then add
`@loader_path` using `-add_rpath`. Ad-hoc sign the staged binary for local native
tests. Confirm `otool -l` reports only `@loader_path` and `otool -L` retains the
same ggml dependency names. Copy the verified native payload to all three vendored Whisper
names; packaging copies `libwhisper.1.dylib` and re-signs it before the app.

The normalized, ad-hoc-signed payload tested for this repair has SHA-256
`8afb4558cb047ffced1b58e063b13b943c076118fc9ca21baa15e4afeb2ac35a`.
Developer ID signing changes its file hash; retain both hashes in the release
receipt. Compiler/signing differences can change hashes on a rebuild, so new
payloads require their own native validation.

For the Metal repair, configure the same isolated source in a second build
directory with the flags above plus `-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON` and
`-DCMAKE_INSTALL_RPATH=@loader_path`. Build the `ggml-metal` target. Stage
`ggml/src/ggml-metal/libggml-metal.dylib` from that build alongside the seven
retained Retrace dylibs. Sign the new file with
`codesign --force --sign - --timestamp=none` and verify its strict signature,
arm64 deployment target, exported symbols and single `@loader_path` runpath.
The receipt records the hashes of all eight libraries.

Run the [concurrent device check](tests/lazy-metal-library.cpp) from the
repository root on a Metal-capable Mac with the staged libraries in
`$staged_libs`. Set `$probe_dir` to a temporary directory.

```sh
clang++ -std=c++17 -O2 -I Vendors/whisper/include \
  Vendors/whisper/tests/lazy-metal-library.cpp -L "$staged_libs" \
  -lggml -lggml-base -lggml-metal "-Wl,-rpath,$staged_libs" \
  -o "$probe_dir/lazy-metal-library"
"$probe_dir/lazy-metal-library"
```

Run `WhisperModelResidencyTests` with `RETRACE_TEST_DISABLE_FILE_LOGGING=1` and
an explicit `RETRACE_WHISPER_WORD_TEST_MODEL_PATH`. The tests use authored audio,
cover English/automatic-language cancellation and reuse, and verify timed-word
coverage. A suite that skips these tests is not native cancellation acceptance.

## CPU review encoder reuse

The candidate library can reuse the language detection result for the first
decode window of the same automatic CPU review. Only the measured native
Apple M1 Max configuration on build 25B78 is eligible by default. Setting
`localAudioReviewEncoderReuseTrialEnabled` to Boolean false disables reuse.
The Metal trial (including its fallback), unknown hosts, unrecognised
settings and other model weights keep the ordinary decoder. The loader
checks SHA-256 over the Turbo bytes supplied to each new CPU context.
A cold manual load stays on the ordinary path until that context unloads.

Reuse requires an admitted single-thread five-beam review, timed words,
automatic language selection and the private entry point in the same loaded
Whisper image. Add `RETRACE_CHECK_SCHEDULED_FACTORY=1` to the paired debug
review or paced encoder replay to include the App factory and cold verification. A revoked automatic
grant prevents native submission on either path. Dictation, preview, manual
requests and GPU inference keep the public entry. All three regular copies
of the local candidate carry SHA-256
`ad9745629c9063c89af1320b2cf45cbf73df739aabcaba775b75b2d6cf8fadc6`.
The five ggml libraries and the C interface are unchanged. The earlier
cancellation payload is available at commit
`91cd2f16294dc8b38fd040b01994e3f619acc3a7`.
Run the following in a private checkout, leaving the installed app untouched.
Use two distinct
authored speech clips of 1–120 seconds each, as headerless signed
16-bit little-endian mono PCM at 16 kHz, and a local multilingual model.
Use clips under 30 seconds to check the single-window encoder count.

From the Retrace root, set `upstream_path` to an isolated Whisper source
checkout at `4979e04f5dcaccb36057e059bbaed8a2f5288315`. Set `model_path`,
`fixture_a` and `fixture_b` to absolute local paths. Use a clean upstream
checkout, then run the following in a shell that stops on errors.

```sh
vendor_path="$PWD/Vendors/whisper"
trial_path=$(mktemp -d "${TMPDIR:-/tmp}/retrace-review.XXXXXX")
stock_path="$trial_path/stock"
build_path="$trial_path/review"
mkdir "$stock_path" "$build_path"
cp "$vendor_path/lib"/libggml*.dylib "$stock_path/"
cp "$stock_path"/libggml*.dylib "$build_path/"
for alias in libwhisper.dylib libwhisper.1.dylib libwhisper.1.8.2.dylib; do
  git show "91cd2f16294dc8b38fd040b01994e3f619acc3a7:Vendors/whisper/lib/$alias" >"$stock_path/$alias"
  echo "8afb4558cb047ffced1b58e063b13b943c076118fc9ca21baa15e4afeb2ac35a  $stock_path/$alias" |
    shasum -a 256 -c -
done

(
  cd "$upstream_path"
  test "$(git rev-parse HEAD)" = 4979e04f5dcaccb36057e059bbaed8a2f5288315
  for patch in v1.8.2-cancellable-cpu-graphs.patch v1.8.2-reuse-review-encoder.patch; do
    git apply --check "$vendor_path/patches/$patch"
    git apply "$vendor_path/patches/$patch"
  done
  xcrun clang++ -std=c++17 -arch arm64 -mmacosx-version-min=13.0 -fPIC -O3 -DNDEBUG \
    -DGGML_SHARED -DGGML_USE_CPU -DGGML_USE_ACCELERATE -DGGML_USE_BLAS -DGGML_USE_METAL \
    -DWHISPER_VERSION='"1.8.2"' -DWHISPER_SHARED -DWHISPER_BUILD \
    -Iinclude -Isrc -Iggml/include src/whisper.cpp -dynamiclib \
    -install_name @rpath/libwhisper.1.dylib -compatibility_version 1.0.0 \
    -current_version 1.8.2 -L"$build_path" -lggml -lggml-cpu -lggml-blas \
    -lggml-metal -lggml-base -Wl,-rpath,@loader_path -o "$build_path/libwhisper.1.dylib"
)
ln -s libwhisper.1.dylib "$build_path/libwhisper.dylib"
codesign --force --sign - --timestamp=none "$build_path/libwhisper.1.dylib"
codesign --verify --strict "$build_path/libwhisper.1.dylib"

probe="$vendor_path/tests/automatic-review-parity.cpp"
xcrun clang++ -std=c++17 -arch arm64 -O2 -DRETRACE_STOCK_ONLY -I"$vendor_path/include" \
  "$probe" -L"$stock_path" -lwhisper "-Wl,-rpath,$stock_path" -o "$trial_path/hashA-stock"
xcrun clang++ -std=c++17 -arch arm64 -O2 -DRETRACE_STOCK_ONLY -I"$vendor_path/include" \
  "$probe" -L"$build_path" -lwhisper "-Wl,-rpath,$build_path" -o "$trial_path/hashA-public"
xcrun clang++ -std=c++17 -arch arm64 -O2 -I"$vendor_path/include" \
  "$probe" -L"$build_path" -lwhisper "-Wl,-rpath,$build_path" -o "$trial_path/hashA-review"

otool -L "$trial_path/hashA-stock" "$trial_path/hashA-public" "$trial_path/hashA-review" "$build_path/libwhisper.1.dylib"
otool -l "$trial_path/hashA-stock" "$trial_path/hashA-public" "$trial_path/hashA-review" "$build_path/libwhisper.1.dylib" |
  grep -A2 LC_RPATH
nm -gU "$stock_path/libwhisper.1.dylib" "$build_path/libwhisper.1.dylib" |
  grep -E 'dylib:|_retrace_whisper_full_review$'
```

Check that each probe links `@rpath/libwhisper.1.dylib`, with its own private
library directory as the runpath. The candidate library should use
`@loader_path`, link the retained ggml names and be the only library exporting
`retrace_whisper_full_review`. The existing Metal repair travels with the
copied ggml payload.

```sh
"$trial_path/hashA-stock" --fingerprints --threads 1 "$model_path" "$fixture_a" "$fixture_b" \
  > "$trial_path/stock.sha"
"$trial_path/hashA-review" --fingerprints --threads 1 "$model_path" "$fixture_a" "$fixture_b" \
  > "$trial_path/review.sha"
"$trial_path/hashA-public" --fingerprints --threads 1 "$model_path" "$fixture_a" "$fixture_b" \
  > "$trial_path/public.sha"
diff -u "$trial_path/stock.sha" "$trial_path/public.sha"
diff -u "$trial_path/stock.sha" "$trial_path/review.sha"
"$trial_path/hashA-review" --threads 1 "$model_path" "$fixture_a" "$fixture_b"
```

Both fingerprint comparisons check exact outputs across the two binaries,
including the candidate with reuse switched off. The final probe checks
encoder counts, elapsed time and process CPU time within the candidate.
Its cancellation cases include the encoder boundary, an eighth poll during
CPU graph execution, reuse after cancellation and a second decode window. On an eligible single-window review, expect two encoder runs on the
stock entry and one on the trial entry.

Run the application-side checks in a separate private copy of the committed
Retrace source. Run once with the preceding libraries and once with
the candidate copied over the three Whisper aliases inside that private
copy. Use different SwiftPM scratch paths and `otool -l` on each test binary
to confirm that the vendored Whisper runpath resolves inside the private copy.

```sh
mkdir "$trial_path/retrace"
git archive HEAD | tar -xf - -C "$trial_path/retrace"
(
  cd "$trial_path/retrace"
  export RETRACE_TEST_DISABLE_FILE_LOGGING=1 RETRACE_TEST_NONINTERACTIVE=1
  export RETRACE_WHISPER_WORD_TEST_MODEL_PATH="$model_path"
  for alias in libwhisper.dylib libwhisper.1.dylib libwhisper.1.8.2.dylib; do
    cp "$stock_path/$alias" "Vendors/whisper/lib/$alias"
  done
  RETRACE_EXPECT_REVIEW_ENCODER_REUSE=0 swift test --scratch-path "$trial_path/swift-stock" \
    --filter 'WhisperModelResidencyTests/testAutomaticReviewEncoderReuseTrial|AutomaticReviewBacklogTests/testScheduledWhisperReviewEncoderReuse'
  for alias in libwhisper.dylib libwhisper.1.dylib libwhisper.1.8.2.dylib; do
    cp "$build_path/libwhisper.1.dylib" "Vendors/whisper/lib/$alias"
  done
  RETRACE_EXPECT_REVIEW_ENCODER_REUSE=1 swift test --scratch-path "$trial_path/swift-review" \
    --filter 'WhisperModelResidencyTests/testAutomaticReviewEncoderReuseTrial|AutomaticReviewBacklogTests/testScheduledWhisperReviewEncoderReuse'
)
```

All three tests should execute with the bundled authored WAV. They check default
and opt-in routing, manual and explicit requests, missing or expired admission,
cancellation at submission and a subsequent retry. In the App test, check
that both the ordinary and contextual turns produce the expected native
encoder count after each `RETRACE_ENCODER_TEST` line. Compare the same calls in the same
order on each fresh decoder. Repeated runs of the stock decoder within a
session can differ in text, placement and confidence.

On 31 December 2026 the earlier isolated M1 Max trial used 342.01 s of processor time
against 669.16 s for the shipped library on ten public Australian recordings
(149.52 seconds of 16 kHz PCM including overlaps). Elapsed times were
351.40 and 693.96 s. Both runs used the same Turbo model and inputs.
All ten result fingerprints matched including token scores and timestamps.
This measures automatic CPU reviews in isolation. It does not establish
sustained dual-source throughput, energy, GPU performance or app acceptance.

## License

The upstream MIT license is retained in [LICENSE](LICENSE) and must accompany
redistributed libraries. Upstream: https://github.com/ggml-org/whisper.cpp.
