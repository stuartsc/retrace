# Public paced speech report

Both cases now live in the UI test target, so the worker can compare the
updated and reopened Conversation projections on the same private database.
Run `RetraceTests.PublicStreamReplayTests/testPublicContinuousStream` with
one of the two pinned public VCTK packs. Keep its full output in a private file.
Set the following environment for the replay.

```sh
umask 077
export RETRACE_TEST_DISABLE_FILE_LOGGING=1 RETRACE_TEST_NONINTERACTIVE=1
export RETRACE_RECORDED_PASS_DIR="$PUBLIC_REFERENCE_DIR"
export RETRACE_SUSTAINED_PREVIEW_MODEL="$PINNED_TINY_MODEL"
export RETRACE_PACED_EXPORT_PRESENTATION=1 RETRACE_PACED_SPACING=adjacent
export PUBLIC_PACK="$PUBLIC_REFERENCE_DIR/holdout.bin"
export RETRACE_PACED_CORPUS=primary
export PUBLIC_INVENTORY="$PUBLIC_REFERENCE_DIR/holdout.json"
```

For the second set, point the reference directory at the 23-clip pack
before setting the environment above. Then select its reference explicitly.

```sh
export RETRACE_PACED_CORPUS=additional
export PUBLIC_INVENTORY="$PUBLIC_REFERENCE_DIR/references.json"
```

Use `room` for the comparison with 400 ms gaps. The quality service is
deliberately unavailable during preview. Leave `RETRACE_PACED_REVIEW_MODELS`
unset for a preview-only run.

Pass the single `PACED_PRESENTATION_INPUT` payload to the UI public
`RetraceTests.PublicStreamPresentationTests/testPublicConversationPresentation`
case as `RETRACE_PACED_PRESENTATION_INPUT`.
Keep its single `PACED_PRESENTATION` line in a second private file. Save each
direct XCTest stderr stream separately. After each process terminates, append
`PACED_EXIT` and its actual numeric exit status to the corresponding stderr
file as the last line. The test receipts contain text and must stay out of
source control.

From the checkout, run:

```sh
python3 -B scripts/product_quality/paced_report.py \
  --inventory "$PUBLIC_INVENTORY" \
  --pcm "$PUBLIC_PACK" \
  --replay-log "$REPLAY_LOG" \
  --presentation "$PRESENTATION_RECEIPT" \
  --replay-stderr "$REPLAY_STDERR" \
  --presentation-stderr "$PRESENTATION_STDERR"
```

Keep the sets separate when comparing a change. Both are development data.

| Report reference | Clips | Reference words | Required inventory |
| --- | ---: | ---: | --- |
| `vctk-24` | 24 | 218 | Pinned manifest with the decoded text files beside it |
| `vctk-23` | 23 | 283 | Pinned JSON triples of clip ID, reference text and sample count |

Both packs use a four-byte little-endian frame count before each clip of
signed 16-bit mono PCM at 16 kHz. The second inventory contains p326 and
p374 in that order, clips 001 through 007, 010, 019, 025 and 035 for each,
then p374 clip 102. Its IDs are labels. The loader opens no path from that
inventory. Each new handoff includes the SHA-256 of the verified PCM pack,
covered by the presentation receipt. Older handoffs without that field can
only be used for the original 24 clips. A crossed reference, wrong file or
unverified second handoff fails the check.

The report verifies the reference and exact PCM bytes, then checks
that the saved excerpts and final Live snapshot agree with the presentation
handoff. Adjacent sentences and sentences with 400 ms gaps are separate runs.
A missing or invalid receipt exits with status 2 and emits a fixed error category.

The report aligns the complete selected reference against four readings.
Live keeps earlier spans after they fall entirely before the next snapshot's
first span, then uses the new snapshot for the rest. Raw saved uses database
excerpt text in recording order. History and Live plus History use the
dashboard's primary projected text in spoken order. Alternatives are excluded.
Word error rate divides total substitutions, deletions and insertions by the selected reference word count.
Repeated extra words count as insertions. The loss count compares the reference
positions matched by one selected alignment of each reading.

Each target reading also reports `paired_reference_positions`, keyed by the
earlier reading. `definite_gains` counts reference positions matched on every
minimum-edit path for the target and on none for the earlier reading.
`definite_losses` applies the same test with the readings reversed.
`alignment_dependent_gains` and `alignment_dependent_losses` count the
remaining gains and losses from the selected alignments. For example, if a
repeated word appears twice in Live and once in History, the missing
occurrence can be clear even when either reference position could account
for it. The paired counts use the same normalised words and one edit per
insertion, deletion or substitution. They include all minimum-edit paths,
even those with fewer exact matches than the selected alignment. The report
publishes counts only. The display gate continues to use the selected
alignments and overall edit counts.

Under History and Live plus History, the report counts visible earlier draft
endings separately from the primary wording used for word error rate.
It checks trimmed text against the original saved words and corroborates
omitted fragments with text from another recording that has the same decoder
input start, grant and recording clock.

For newer diagnostics, `receipt_linkage: verified` means the report checked the
ordered Live snapshot count and digest, matched the dashboard to the exact
replay handoff bytes, and confirmed both named XCTest cases and their selected
suites passed with exit status zero. Each stderr file must be supplied
explicitly. The exit and XCTest receipts cannot establish that a separately
supplied stderr file came from the stdout capture's process. Retain the
matching stdout and stderr pair from each invocation. Older receipts without
any digest produce `receipt_linkage: legacy_unlinked` and can be scored
without stderr files.
If a legacy projection omitted a conflicting final word from a verified
overlapping input, the report counts the hidden ending separately and
preserves the scoring of the primary displayed words.

This reports what the test diagnostics delivered. It does not exercise the
installed app or measure pixels drawn on screen.

## Comparing two releases

Run both releases on the same public pack with the same spacing and automatic
review enabled. Pass the original replay and presentation receipts and their
matching XCTest stderr files for each run.

```sh
python3 -B scripts/product_quality/compare_paced.py \
  --inventory "$PUBLIC_INVENTORY" --pcm "$PUBLIC_PACK" \
  --baseline-replay-log "$BASELINE_REPLAY_LOG" \
  --baseline-presentation "$BASELINE_PRESENTATION" \
  --baseline-replay-stderr "$BASELINE_REPLAY_STDERR" \
  --baseline-presentation-stderr "$BASELINE_PRESENTATION_STDERR" \
  --candidate-replay-log "$CANDIDATE_REPLAY_LOG" \
  --candidate-presentation "$CANDIDATE_PRESENTATION" \
  --candidate-replay-stderr "$CANDIDATE_REPLAY_STDERR" \
  --candidate-presentation-stderr "$CANDIDATE_PRESENTATION_STDERR"
```

The comparison requires digest-linked PCM, XCTest and overlap-verification
receipts. It reports edit counts for Live, Live plus History, the displayed
saved draft, processed and reviewed readings, and overlap-checked versions
of all three saved readings. Each delta is candidate minus baseline.
The matched gate blocks a rise in edits, a definite reference word loss,
or a drop in indexed rows, checked anchors or recovered recordings.

A loss is definite when a reference position matches every minimum-edit
baseline alignment and no candidate alignment. The check also counts a
definite occurrence loss when the baseline always matches more occurrences
of a word than the candidate contains, even when the missing positions
are ambiguous. If both checks identify losses for the same word, the
report uses the larger count. The command emits counts and categories.

Both original within-run gates are shown. Exit status 0 requires the
candidate's within-run gate and the matched gate to pass. Status 3 indicates
a gate blocked the candidate. Status 2 indicates invalid or incompatible
receipts.

## Timing of the Live preview

For verified, digest-linked replays, `controller_preview_timing_eligibility`
reports the maximum packet callback delay and its ceiling in nanoseconds,
along with the eligibility result and any reason for withholding timing.
The report checks that `PACED_DELAY_NS` matches the unsigned integer delay
in the digest-linked presentation input. A missing, malformed or mismatched
delay line fails validation.

A replay qualifies for timing at up to 200 ms of feed delay, 10% of the
two-second goal. Above that ceiling, late input can distort controller
latency. The report omits the preview timing sections and still scores word
accuracy and any automatic review. Older digest-linked replays with no
delay in the presentation input still score accuracy and report
`missing_bound_feed_delay`. Legacy unlinked receipts produce no timing fields.

For an eligible replay, the report subtracts each public clip's exact PCM
start frame from the first matching controller poll's `seenFrames` and
converts the result at 16 kHz. Clip bounds
come from the verified inventory and pack, including the replay's leading
silence and the selected spacing. The clock starts at the file clip boundary,
which can include silence. It measures the first poll that observed the
wording and can include feed, processing and polling delay. The receipts
provide neither word-level audio timestamps nor screen paint times.

* An opening word is eligible when it occurs once in that clip's reference.
  A preview span must sit entirely within that clip's samples and contain
  one occurrence of the word.
* An opening phrase is eligible when the first three consecutive reference
  words occur once in the ordered corpus, including across clip joins.
  The same full containment rule applies to a single occurrence of that
  exact phrase in the preview.
* Each exact preview span is evaluated at its first poll. A span that crosses
  the boundary, even by one sample, can only provide ambiguous evidence.
  A later contained range that overlaps the input carrying that wording
  cannot earn a timing match by cutting off the outside portion. A crossing
  update whose wording was previously seen in overlapping input wholly
  before the clip is excluded as inherited. A match may still be provisional
  and later change.

Each eligible clip ends as a contained match, an ambiguous boundary-only
observation or a miss. Ineligible clips are counted separately. The nearest-rank
p50 and p95 describe contained matches. Under-two-second fractions use all
eligible clips and all reference clips as separate denominators. Boundary
ambiguity and misses stay in both denominators and exactly two seconds falls
outside the threshold. The timing fields are independent of word error rate
and the automatic review gates.

### Estimated acoustic onset

Eligible replays also report `acoustic_onset_preview_timing`. It uses the
same first contained opening-word and opening-phrase matches and measures
from a band of estimated acoustic onset times within each verified PCM clip.
The per-clip rows use the one-based inventory order and emit no wording or
audio. Joins, leading replay silence and trailing replay silence are excluded
from the analysis of each clip.

The estimate finds the first 60 ms of consecutive 20 ms windows at each of
−48, −42 and −36 dBFS using RMS energy after removing the mean of each
window. The bands span the earliest threshold crossing through the end of
the latest crossing window. A sustained run beginning at the clip edge,
disagreement above 120 ms, or a response at only some thresholds makes the
onset ambiguous. A clip with no sustained response has no estimate. Each
threshold's candidate time is included so that sensitivity remains visible.
The band expresses threshold spread and window resolution. Background
sounds can trigger the estimate and quiet consonants can precede it.
Independent speech landmarks are required for word-level validation.

The supplement keeps ineligible, missed and boundary-ambiguous observations
in its counts. It withholds latency when onset is unresolved, when the
matching wording was already present by the earliest candidate, or when the
matching input ends before or within the onset band. Growth or a rewrite
that removes a repeated opening cannot turn already observed wording into
a first match. Wholly wrapped text such as a
standalone sound cue has uncertain presentation and also contributes no
latency. Each remaining provisional match reports a band from the latest
and earliest onset candidates to the same controller poll. The p50 and p95
bands rank the two endpoints separately over provisional matches. Read the
counts alongside these estimates.

### First lexical text at the controller poll

The same eligibility check also admits `acoustic_onset_first_text_timing`.
It reports the first observed span containing word tokens for a clip,
regardless of whether its wording matches the public reference. Each
provisional band measures from the latest and earliest estimated onset to
that controller poll. These are poll timings. Change receipts contain no
earlier unchanged poll, UI display time or word-level audio landmark. The
p50 and p95 bands describe the measurable subset, which can differ from
the correct-opening subsets.

A span must be wholly contained in the clip. The diagnostic ignores
prior-side crossing input only when both the poll and the end of that input
are at or before the earliest estimated onset. A later span that overlaps
that ignored input still earns no timing. Other boundary-crossing spans
and multiple qualifying spans at the first poll make the result ambiguous.
The diagnostic excludes all fully wrapped text. Live itself can show a
bracketed sentence when it contains ordinary speech. This conservative
exclusion keeps the report independent of the app’s changing sound cue
list. Timings therefore describe only unwrapped, attributable spans.
The report also counts missing, onset-unresolved, wrapped, pre-existing
and unsafe pre-onset or onset-overlapping observations. An ambiguous or
unsafe first observation cannot turn into a timing result through a later
rewrite.

Each measured first text is compared separately with the existing correct
opening word and opening phrase. The comparison counts a match in the same
poll, an earlier first text followed by a match, or earlier first text
without a match when the existing opening result is an unambiguous miss.
An earlier text followed by a matching rewrite requires a later span with
the same input start and an unbroken, non-shrinking range through the
intervening snapshots. At least one earlier word occurrence must be absent
from the later span. Adding words
counts as a later match. Partly overlapping ranges with different starts,
ambiguous matches and other exclusions leave the comparison unresolved.
The report emits clip numbers, bands and counts. These fields are independent
of the existing opening timing, accuracy, and review gates.

The early polls model Live wording before the test's final Conversation
projection. They provide no historical view updates or visible pixel times.
Provisional words can change later. The supplement introduces no pass
threshold and leaves the existing two-second and word-accuracy results intact.

## Follow the recordings through automatic review

To continue past the initial save, set `RETRACE_PACED_REVIEW_MODELS` to a
directory containing the pinned `ggml-small.bin` and
`ggml-large-v3-turbo.bin` before the first process starts. Both model
files must match their expected hashes. No microphone or personal database
is opened. The replay checks each saved file, the current text returned by
search and the projected wording before and after the automatic review
turns. The result includes separate counts of model calls, reviews recorded
in the database and passages visibly changed. A successful review can keep
the earlier wording. Independent alignments can disagree on the positions
of repeated words.

The test supplies a quiet machine and background grants, including a
one-second admission check while the saved-audio worker runs. Initial
processing uses elapsed time. Later turns advance the rest between grants
only. The inference calls, model loading and their readiness deadlines
run in real time. Progress messages count exact repeated model inputs
and verbatim responses within the run without printing their fingerprints.
Do not extrapolate these timings to throughput on an active laptop.

Run the same report command and check its exit status. In a review run,
`automatic_quality_replay.quality_gate` requires all three checks to pass.

* `worker_gate` requires finished first-pass work, exhausted eligible
  automatic work, no inference errors, successful calls and new review
  receipts. Context review can be skipped when no eligible work, calls or
  receipts were observed. Check the individual counters before reporting
  that a third pass ran.
* `display_gate` compares the reference words against Live with history,
  the saved draft, the first completed reading and the final review.
  More word errors or a loss of previously correct reference positions
  requires inspection, even if another part of the same sentence improved.
  Repeated words can yield tied alignments. Inspect the disputed words and
  the original source before drawing conclusions about a missing word.
* `improvement_gate` requires fewer errors in the final reviewed wording
  than in the saved draft when the draft has errors. A draft with zero
  errors passes this check when the final reviewed wording also has zero
  errors. The other checks still apply.

`word_error_reductions` reports the earlier error count minus the later count
for Live to draft, draft to processed, processed to reviewed and draft to
reviewed. A positive count is classified as `gain` and a negative count as
`regression`. A zero count is `unchanged_imperfect` when errors remain or
`perfect_no_headroom` when both readings have zero errors. Draft to reviewed
drives the improvement check. The comparison uses the primary displayed
wording for each stage.

New review runs also emit `PUBLIC_REVIEW_EVIDENCE` and
`PUBLIC_REVIEW_VERIFIED` receipts after the draft, processed and reviewed
readings. The same pinned Small model
runs on CPU to check the shared samples and the exclusive portions of both
original recordings. The test applies successful proofs to both the warmed
and freshly rebuilt Conversation projections and checks that their wording
agrees.

Each stage's `overlap_verified_reading` reports the number of verified pairs,
the visible passage counts and word accuracy for primary wording. Word
accuracy includes comparisons with Live, the stage before verification and
earlier verified stages. The report ties each verification to the matching
stage, saved text and original recording ranges. Only a corroborated pair
can trim the later passage or fold it when the checked words cover it all.
If a fold suppresses a known decoder growth link, the earlier passage can
restore its retained raw ending. Keep the full stdout, including the
evidence and verification receipts for all three stages. Older complete
logs still score the original readings. The primary readings drive both
`display_gate` and `improvement_gate`.

For a growing input with two readings of the same ending, the projection
must show the disputed wording, preserve the full earlier draft and keep
both original playback actions. The report validates this against the
ordered Live updates, grants and sample ranges. It scores the primary
reading once. Stored rows and the display are measured separately.

When the decoder verifies a shared PCM prefix, the digest-linked handoff
can carry small, run-local aliases for the input and the input it extends.
The scorer requires the same recording clock and grant, exactly five seconds
of file overlap, and an observed transition from the earlier recording's
last input to a strictly longer first input in the later recording.
The two original recordings must be eligible for playback. A transition can
include intermediate readings if each consecutive growth step appears in the
ordered snapshots, with the same input start and without a disappearance,
shortening or wording change at a fixed end.
The two texts normally share one longest contiguous run of at least three
exact words, including an all-letter word of at least five letters. A short
exception requires a four-word clause, two similar opening words revised
by the longer input, a single matching two-word ending with a distinctive
last word, a full stop and the start of a new sentence. Changed protected
terms and case-marked newer names are ineligible. An initial capital in
the older reading cannot distinguish an ordinary word from a name. Keep
the earlier wording and its audio available together in this case.
An unchanged unique opening after ignoring closing punctuation and case
uses the ordinary projection rule.
`visible_pcm_prefix_draft_fragments` counts the full earlier readings
preserved alongside the primary wording.

A short final file can contain a second reading of speech already heard
in the last one or two Live inputs. The optional `laterWordCount` in a
review evidence pair marks this case. It requires two pass-one rows,
exactly five seconds of shared recording, a timed and granted earlier draft
and a sole later reading. Compare the complete later text with a unique
suffix. Accept only literal agreement or one unsigned decimal half written
as an equivalent phrase. Reject an active preceding negation or a competing
occurrence. The Swift verifier checks the saved rows, shared audio and
intact recordings. The earlier whole-file decode must place each word
inside the overlap. Without complete later timing, the decoded overlap
must match byte for byte. Any nonzero sample after the shared interval
prevents folding, even if recognition missed it. This is a display rule.
When a single checked pair folds the entire later passage, the earlier
primary may show the four spoken words in place of its matching unsigned
decimal. The receipt must reproduce those four words exactly as written
in the folded passage, including case and whitespace. The surrounding
earlier text stays exact, including any punctuation, after an optional
overlap cut that leaves the verified words visible. Existing receipts that
keep the decimal still score that wording. Word accuracy uses the text
shown in the receipt and the same reference and checks for both forms.
The original words, media, search and playback remain available. The Python
report checks the structured evidence and window bounds, and relies on the
Swift process for recognition and decoded samples. It does not certify
an installed app, silent recordings or deletion.

Status 3 emits a valid report with at least one failed check, including
`reviewed_no_error_reduction_from_draft` for an unchanged imperfect error
count. Status 2 means the input could not be validated. Status 0 means the
requested checks passed. Preview-only runs report Live and saved accuracy
without a review result. A passing review run can still have errors inherited
from the initial Live words. Check the absolute error counts and the corpus
for every comparison.

### What appears when someone opens the conversation

Run both `paced_report.py` and `compare_paced.py` with `--require-first-pages` when
evaluating the first page. Keep all three `PUBLIC_REVIEW_FIRST_PAGE` receipts
from the same replay. Each receipt records the offscreen conversation after
the fast check of saved audio, before background verification. The test
compares that page with a fresh projection and checks both playback actions.
This measures the words a reader gets from the model. Actual window paint
time still needs an installed measurement.

For draft, processed and reviewed text, read `first_page_reading` inside the
stage. The separate `first_page_gate` checks for added errors and lost
reference words against Live, the saved draft, that stage before checking
and earlier pages. Missing receipts, an incomplete acoustic audit or a lost
repeat can fail the check even when the total error count falls. The
original `quality_gate` for the unassisted path remains in force. A report
may therefore pass the first-page check and still exit with status 3.

Comparisons accept a historical baseline without first-page measurements.
When both runs contain them, check `first_page_matched_gate` for regressions
against the same stage in the baseline. A missing baseline cannot establish
a measured first-page improvement.

### Compare the stock and reuse encoder paths

Start two fresh processes with the same pinned models. Verify the resolved
Whisper library in each process has the same digest and exports
`_retrace_whisper_full_review` (see the vendored Whisper README).
Set `RETRACE_PACED_ENCODER=baseline` for the first process and
`RETRACE_PACED_ENCODER=reuse` for the second. Keep spacing, model files and
the replay configuration identical. Leave the variable unset for ordinary
runs.

Keep the `RETRACE_REVIEW_PARITY` lines and the native timing output from
both runs. Each Turbo reading records the PCM SHA-256 and an input SHA-256
that also binds the fixed Turbo CPU beam-search configuration, worker
threads, word timing request, permit and explicit request flags, prompt
and language hint. Require identical ordered inputs, including any failed
or interrupted requests, and the same decoder lifecycle. Reordering can
change stock inference. Match successful outputs by input hash and occurrence.
A failed call or an output mismatch prevents a speed claim. The output hash binds the full returned text, language, duration,
timing coverage, model architecture and every ordered word's text, start,
end and confidence. The diagnostic lines contain no audio or wording.
The existing review report ignores these lines.

`elapsed_ms` measures the whole Turbo service call, including any model
load and result extraction. The native timing output separately reports
encoder run counts. Compare native encoder totals and the actual reuse
flags. The first and subsequent calls are separate totals. Subsequent
calls may include another cold start after the 121-second quiet wait.
Use native encoder totals to compare encoder work.
The replay fails if an eligible reuse call submits through the stock
path, if a fixed-language call submits through reuse or if no eligible
Turbo call completes on the requested path. Calls cancelled before native submission show
`reuse=-`. Use the existing automatic review totals to verify whether
both the second and third passes ran.

For full runs use the unmodified output streams, including the single
XCTest pass and final `PACED_EXIT 0` on each error stream.

```sh
python3 -sB scripts/product_quality/encoder_comparison.py \
  --baseline-stdout baseline.log --baseline-stderr baseline.err \
  --reuse-stdout reuse.log --reuse-stderr reuse.err
```

The fixture echoes its per-call receipt after each native timing block.
The comparison checks both streams, the exhausted queue and completed
quality and context review counts. Omitting both error streams checks
only the submitted receipts. That mode cannot establish completion or
speed. The separate paced report still owns accuracy and UI acceptance.
