# Second public speech comparison

This development check uses the 23 unmodified VCTK clips in the companion's
pinned `au20261229` inventory. It measures 283 words from two public speakers
with room between clips. The replay records 13 overlapping windows at 16 kHz.
The script checks the exact inventory, each float clip, the reference and
packed PCM digests, and the receipt for the original draft.

The draft receipt comes from the first ordinary conversation reading in
`paced261/replay.log`. It has 284 candidate words and 28 word errors
(17 substitutions, five deletions and six insertions). The verifier matches
the log digest, public snapshot sequence, PCM digest, recording bounds and
all three reference-position masks. Both local fixture directories are
siblings of the checkout used for the experiment.

From the checkout root, verify the public inputs and draft without loading a
model.

```sh
python3 -sB scripts/product_quality/public_second_pack.py verify-draft
python3 -sB -m unittest discover -s scripts/product_quality -p 'test_public_second_pack.py'
```

Run the PCM comparison with the existing [locked worker Python](../audio_worker/README.md#run-explicitly-on-the-primary-host).
It requires the pinned local model and 20 GiB of free space on the volumes
used for the inputs, model and temporary files.

```sh
"$RETRACE_WORKER_PYTHON" -sB scripts/product_quality/public_second_pack.py score
```

The PCM run reads the full recording once, applies midpoint ownership to
single windows and pairs, and separately tests both ways to remove overlap
from the audio before recognition. A word centred exactly on a midpoint
belongs to the later read. Each mode reports the word-error count and
substitutions, deletions and insertions. The paired comparisons describe
gains and losses at the same reference positions against the original draft
and, where available, the pair-midpoint result. A negative error delta
means fewer errors. The report separates positions supported by every
minimum-edit alignment from those that depend on one selected alignment.
Unmatched runs and entire missing clips remain visible even if total
errors fall.

For the AAC run, use the second-room native export from this same public
source. The loader validates the receipt, original recordings, and paired
PCM byte ranges before inference. Each pair's model response feeds both
midpoint selection and the native timed join.

```sh
RETRACE_TEST_DISABLE_FILE_LOGGING=1 RETRACE_TEST_NONINTERACTIVE=1 \
  RETRACE_RECORDED_PASS_DIR="$SECOND_PUBLIC_PACK_DIR" \
  RETRACE_PUBLIC_AAC_SECOND_ROOM="$SECOND_PUBLIC_AAC_EXPORT" \
  swift test --filter PublicWindowAudioTests/testExportSecondPublicAACWindows

"$RETRACE_WORKER_PYTHON" -sB scripts/product_quality/public_second_pack.py score \
  --aac-root "$SECOND_PUBLIC_AAC_EXPORT" --aac-receipt-sha256 "$SECOND_PUBLIC_AAC_RECEIPT_SHA256"
```

The export reads `holdout.bin` in `SECOND_PUBLIC_PACK_DIR` and binds it to
the same public PCM digest. Set `SECOND_PUBLIC_AAC_RECEIPT_SHA256` to the
reviewed export's `receipt.json` SHA-256. The benchmark accepts only the
expected public content. The recording files contain variable container
metadata. The benchmark checks the supplied receipt digest and each of the
13 file pairs, pins the digest of the ordered native PCM, and compares the
worker's full decode against it before any model inference. The first
two independent exports produced different media digests and identical
native PCM. Use the AAC report to measure additional
error changes, unresolved boundaries and source-range coverage.

A midpoint score requires identical token sequences from the model text and
timed rows, with usable timing for each token. If that fails, its accuracy
and direct comparisons are omitted. Untrimmed text scores can still be
calculated because they use no timing to select words. Exit 3 marks an
unscorable mode and retains the other aggregate results. Exit 2 means a
fixture, receipt, runtime or reserve check failed. Inference and simulated
serial availability timings are offline measurements.

## Recorded comparison on 2 January 2027

| Reading | Word errors out of 283 | Previously correct positions lost |
| --- | ---: | ---: |
| Original visible draft | 28 | — |
| Paired AAC, using the midpoint of the overlap | 5 | 2 |
| Paired original PCM, using the midpoint | 5 | 2 |
| Uninterrupted original PCM | 3 | 1 |

The two native AAC exports each took seven model calls after warm-up.
The model calls alone took 14.51 seconds in each run on the M3 Max. The
report retains this timing if joining fails. Transcript audits and joining
run outside the decoder timer. These are offline totals for the recording.

Both AAC runs gained 20 previously missed reference positions. A further
inspection of the public words found a regional spelling change and a
missing word. The PCM and AAC totals are equal despite different errors.
One AAC boundary lacked matching anchors. The proposed timed join was
unavailable and the command exited with status 3. The separate PCM run also returned 3 because the single-window
overlap comparison had ten invalid word spans.
None of these results qualifies a change to the saved wording.

The tool emits aggregate JSON and reads public experiment files only. The
experiment leaves the live wording, history and shipping code untouched.
These clips provide development evidence and do not establish how a change
would behave on independent speakers or in the installed app.

## Single-word comparison on pinned public replays

The follow-up recorded individual and two-file MLX readings on the companion
using the same locked decoder and public AAC exports. On the test laptop,
`python3 -I -B scripts/product_quality/public_consensus.py` scores the
hash-checked private lab receipts named in that script. It needs the public
reference folders and the frozen replay and decoder logs beside the checkout.
These receipts are external to Git. Normal tests need none of those files.

Each possible change needs two words either side, unique anchors in the
draft and both readings, a score of at least 0.95 on the disputed word and
0.85 on its neighbours. The five intervals must overlap between readings
with no boundary differing by more than 50 ms. All five must fit the part
of the original recording used by both reads and the draft input window
for each word. Unpaired endings supply only one reading. Matching the same
text elsewhere in a recording cannot replace a missing time check.

| Public speech | Initial edits | Hypothetical edits | Lost certain matches |
| --- | ---: | ---: | ---: |
| 24 clips with no extra pauses | 35 | 33 | 0 |
| Same 24 clips with pauses | 22 | 20 | 0 |
| Separate 23 clips with pauses | 28 | 25 | 0 |

One of eight initial suggestions fell outside the draft's own input window.
The first two rows reuse the same 218 reference words. The third has 283.
The 24-clip recording edges differ from the AAC crops by up to 480 samples
(30 ms), and the first replay lacks a PCM digest. The frozen model arrays
contain the words and timings but lack a signed recording manifest. The
comparison assumes their measured order and crop layout. It establishes
neither the exact timing of each draft word nor an independent vote on the
wording. A pair of wrong readings can agree. There is no automatic promotion.

Exit 2 indicates unavailable or invalid evidence. Exit 3 flags increased
word errors, any selected or definite reference loss, or a previously
certain match becoming ambiguous across optimal alignments. Exit 0 describes
only these frozen tests. The command never reads a personal library.
