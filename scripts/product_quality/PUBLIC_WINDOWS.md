# Public speech window comparison

This developer benchmark compares five ways to read the same 24 public VCTK clips. The clips produce two cohorts with the same 218 reference words. One plays the clips back-to-back and the other leaves the original 400 ms room-style gaps. Both retain the original replay lead-in and tail. The visible draft is the primary wording from the first `PUBLIC_REVIEW_READING` receipt for each cohort.

## Score on the companion

Run in the installed, version-locked worker Python environment with the pinned MLX model already present in the local Hugging Face cache. Use the already prepared `holdout23` folder with `holdout.bin`, `holdout.json` and the 24 `decoded-*.txt` reference files. The benchmark checks the Python and package versions, including the tokenizer, as well as the runtime lock, model pins and model files before importing MLX. It also verifies the checked-in text-free baseline and the public pack. A preflight and each decode require at least 20 GiB of free space on the checked volumes.

```sh
/absolute/locked-worker/bin/python -I -B \
  scripts/product_quality/public_windows.py score \
  --pack-dir /absolute/public/holdout23
```

The model reads local in-memory PCM with the same auto-language, word-time and independent-context settings as the original comparison. Each call uses the same random seed. The command emits aggregate JSON after both cohorts finish. Inference and timing can vary across devices.

| Read pattern | Audio used |
| --- | --- |
| Whole | One model call over the entire replay. |
| Overlap midpoint | One call per exact recorded window of roughly 15 seconds. Timed words are retained on their own side of the midpoint of the roughly five-second overlap. |
| Pair midpoint | One call over each pair of consecutive recordings, counting audio shared within the pair once. The midpoint rule still applies between pairs. The last unpaired recording is read on its own. |
| Non-overlap oldest | Each overlap belongs to the earlier recording. Calls move forward through the recording. |
| Non-overlap newest | Each overlap belongs to the later recording. Calls move forward through the recording. |

Each reading is independently aligned to the same reference. The report contains substitutions, deletions, insertions, total word edits and paired reference-position gains and losses relative to the actual visible draft. Definite gains and losses survive repeated-word alignment ties. The report also counts runs of three or more unmatched reference words, the longest unmatched run and completely unmatched reference clips. Each appears for the selected alignment and for positions unmatched under every minimum-edit alignment.

Midpoint modes use timed word centres in source samples. At a cut the centre belongs to the later read. Each trimmed read requires the transcript and timed word stream to contain identical normalised tokens in order. If they differ, accuracy for that mode and cohort is unavailable and the report keeps its timing diagnostics. This avoids choosing which instance of a repeated word belongs on either side of a cut. Invalid timing spans are counted and excluded from otherwise scorable midpoint reads. Whole and non-overlap modes can score all recognised text since their inputs already own the entire read interval.

The first call warms the model with the fixed opening 15-second recording and reports its elapsed time separately, so no mode absorbs cold startup. Each mode reports first, median, maximum and total elapsed model-call wall time after warm-up. The pacing estimate models sequential decoder availability from the sample bounds and inference times. Capture delay, worker admission, actual screen delivery and the arrival of the baseline draft remain unmeasured. The two public replays are the full scope of the experiment.

## Reproduce the baseline receipt

The checked-in receipt contains recording sample bounds, edit counts and three masks of reference word positions for each visible draft. These encode the chosen alignment, matches guaranteed in every minimum-edit alignment and matches possible in at least one. The receipt contains no transcript text. Scoring needs no replay logs.

On the replay machine, the exporter verifies the pack, inventory and every reference before using a replay. The two source logs must have the pinned prefixes through the first primary draft receipt. Subsequent review output is outside the read limit.

Run from the checkout and use a new output path. The resulting mode 0600 file must match the checked-in receipt byte for byte, and it can be supplied to `score` with `--draft`.

```sh
/Library/Frameworks/Python.framework/Versions/3.13/bin/python3 -sB \
  scripts/product_quality/public_windows.py export-draft \
  --pack-dir ../holdout23 --replay-dir .. --draft /absolute/private-folder/public-draft.json
```

## Unit checks

```sh
/Library/Frameworks/Python.framework/Versions/3.13/bin/python3 -sB \
  -m unittest discover -s scripts/product_quality -p test_public_windows.py
```

These tests exercise bounds, timing and input rejection without loading MLX.

## Check native AAC and overlap timing

`PublicWindowAudioTests/testExportPublicAACWindows` writes a fresh export of the pinned public speech only. Use a new private export directory and set `RETRACE_RECORDED_PASS_DIR` to the existing public pack directory. Set `RETRACE_PUBLIC_AAC_EXPORT` to the new directory and both `RETRACE_TEST_DISABLE_FILE_LOGGING` and `RETRACE_TEST_NONINTERACTIVE` to `1` for that test. Take the SHA-256 of the completed `receipt.json` on the export machine and keep it separately. On the companion, point the same locked Python environment at both inputs, with the worker FFmpeg on PATH.

```sh
/absolute/locked-worker/bin/python -I -B \
  scripts/product_quality/public_windows.py score-aac \
  --pack-dir /absolute/public/holdout23 --aac-root /absolute/public/export \
  --receipt-sha256 "$EXPORT_SHA256"
```

The loader checks the 21 AAC files and Swift decodes against the export receipt. It independently decodes every full recording, compares sample positions and counts with Swift (one Int16 step of rounding allowed), then requires exact bytes for each requested crop. The temporary jobs use public fixture identities. They confer no access to other media.

One model response per pair supplies both comparisons. The simple comparison assigns words by midpoint. The second looks for matching consecutive timed words in the overlap, preferring a measured quiet gap. It checks that each selected range maps back to the right original bytes, including words across files. These checks establish where the model placed each word. They cannot establish the true spoken boundaries.

A refused join leaves the other scores visible with exit status 3. Exit status 2 means an input or runtime failure. A successful comparison can still report `boundaries_fully_accounted_for: false` when it finds an untimed word outside the owned interval, a disputed clipped word or large timing differences. Read those counts with the error rates. No score promotes a model, authorises a transfer or replaces saved words. These clips have been used for development and cannot serve as independent acceptance data.

Run the full headless checks with `python3 -sB -m unittest discover -s scripts/product_quality -p 'test_*.py'`. The numeric runtime check requires NumPy.
