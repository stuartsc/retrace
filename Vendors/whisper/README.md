# Bundled whisper.cpp

This checkout carries an **arm64** macOS 13+ build of whisper.cpp **v1.8.2**,
upstream commit `4979e04f5dcaccb36057e059bbaed8a2f5288315`, with CPU
cancellation and deferred Metal shader compilation. The public `whisper.h` matches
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

## License

The upstream MIT license is retained in [LICENSE](LICENSE) and must accompany
redistributed libraries. Upstream: https://github.com/ggml-org/whisper.cpp.
