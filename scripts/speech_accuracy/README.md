# Offline speech and speaker scoring

Score independently annotated microphone and Mac-audio recordings against saved v2 audio-worker results. This Python 3.10+ tool reads an annotation file, requests, results and the checked-in worker contract and model pins. It uses the standard library and prints aggregate JSON.

From the repository root, use the directory containing the original SHA-256-named worker requests and the directory holding their published results.

```sh
PYTHONPATH=scripts python3 -m speech_accuracy.score \
  --reference /private/evaluation/reference.json \
  --jobs /private/evaluation/jobs --results /private/evaluation/results
```

The worker issues suggestions and anonymous or overlapping speaker labels. The default `names` report therefore records abstentions. To evaluate a proposed automatic-naming rule, choose its threshold on separate calibration recordings, freeze it, then add `--name-threshold <fixed-score>` to the command. This counts worker suggestions with similarity at or above that value in `names`. The `suggestions` report scores every original suggestion. Similarities range from −1 to 1.

## Prepare the reference

One entry covers one immutable worker job of up to 120 seconds. Use the job digest from its filename. All times are half-open, absolute 16 kHz sample intervals on that job’s native source timeline. For example, when `startSample` is 160000, a phrase starting one second into the audio starts at sample 176000. Keep each microphone or system source in its own entry. The scorer verifies the request digest, result identity, model pins and non-overlapping ranges on each native timeline.

```json
{
  "version": 1,
  "referenceKind": "authored",
  "recordings": [
    {
      "jobID": "<64 lowercase hex digits from the request>",
      "source": "microphone",
      "route": "wideband_microphone",
      "phrases": [
        {
          "startSample": 176000, "endSample": 220800,
          "text": "Do not pay Keira Lee 19.",
          "critical": [{"kind": "entity", "startWord": 3, "endWord": 5}]
        }
      ],
      "turns": [
        {"startSample": 170400, "endSample": 234400,
         "kind": "enrolled", "personID": "enrolment-id-1", "clean": true},
        {"startSample": 240000, "endSample": 276800, "kind": "unknown", "clean": true},
        {"startSample": 279200, "endSample": 309600, "kind": "overlap", "clean": false}
      ]
    }
  ]
}
```

- Use `human-held-out` for independently transcribed human recordings withheld from enrolment and threshold selection. Keep authored runs separate. The report repeats the operator’s corpus label. The acceptance record needs independent evidence of the recording conditions and enrolment and calibration split.
- Optionally annotate the audio route independently for each job. Choose `wideband_microphone`, `voip`, `narrowband_bluetooth`, `other` for a known different route, or `unreported`. Missing and null route labels map to `unreported`. Use that value when a route changed within the job or its bandwidth is uncertain. The route label comes from the operator’s recording notes.
- Transcribe **all speech** in each scored job. Annotate short phrases where the words were spoken, up to six seconds each. Use narrow windows around critical terms and repetitions. Silence between phrases is scored. An empty `phrases` list means reviewed silence throughout. A JSON `null` leaves the recording out of word and timing scores and increments `recordings_without_text_reference`.
- Set critical ranges using zero-based word indices with an exclusive end. The classes are `entity`, `negation`, `numeral` and `other`. The scorer automatically marks common English negations and contractions ending in `n't`, and tokens containing a decimal digit. Mark number words, domain-specific negations and multiword names or identifiers explicitly. An explicit range replaces automatic marks of the same class within it.
- For each speaker turn, enter the independently known enrolment ID, or label it `unknown` for a known unenrolled voice and `overlap` for simultaneous speakers. Mark recording noise or uncertain boundaries with `clean: false`. Partition simultaneous speech into explicit overlap intervals. Intersecting human turns or phrases are rejected within their own list. Gaps in speaker annotations and an empty `turns` list remain unlabelled.
- Missing result files count towards the denominators. A missing request, invalid published result or duplicate source window fails the run. Contradictory text in timed rows and the full transcript gives the fixed error `timed_and_full_text_disagree`. Malformed command-line arguments give `invalid_arguments`.

## Read the measurements

The `sources` section groups jobs by the verified microphone or system source. The `routes` section independently groups the same jobs by their annotated audio route. Each recording contributes once to each section. Read each section on its own. Both pool raw counts before division and raw timing errors before computing percentiles. Every rate gives its numerator and denominator. A zero denominator yields `null`.

**Recognition.** `lexical_word_error_rate` gives the standard minimum word edits / reference words for the full published transcript. Each job compares against its own complete reference in source time order, including the words in long merged rows. Both word scores normalise Unicode, case and apostrophes, ignore surrounding punctuation and currency symbols, and preserve numeric signs and separators. Different spellings and spoken versus digit forms can count as errors. Continuous writing such as an unspaced Chinese phrase can form a single orthographic token. Interpret its denominator accordingly.

**Time-anchored words.** `anchored_word_error_rate` gives (substitutions + deletions + insertions) / reference words under a timing constraint. A worker segment must last at most six seconds, intersect exactly one human phrase, and have more than half its duration in that phrase. Within the phrase the scorer performs a minimum-edit word alignment. Ties prefer more exact matches, then a diagonal edit, deletion and insertion in that order. A candidate word can satisfy one reference occurrence. Multiword critical occurrences require consecutive exact words in the same alignment. Each critical recall is matched occurrences / annotated occurrences of its class.

Words outside a qualified segment, including unlocated full-transcript tokens, count as insertions. Missing reference words count as deletions. A moved word can therefore contribute two errors. The worker inserts spaces when joining timed fragments. `retokenised_recordings` counts jobs where the scorer reconciled the fragments against the published spelling. A word split across worker rows stays unlocated. If an omitted fragment makes the lexical boundary ambiguous, `unresolved_tokenisation_recordings` counts the job and all its words stay unlocated. The full-text WER still includes its transcript. The worker’s own unplaced event count can include empty word events.

**Phrase boundaries.** The scorer compares the first and last assigned segment to each human phrase’s start and end. It snaps a seconds-to-samples conversion within one floating-point unit of an integer to that sample. Fractional boundaries round outwards. The report gives absolute error in milliseconds, the number of measured phrases, and nearest-rank p50 and p95. Missing phrases count in `phrases_without_candidate`. Merged worker rows provide phrase-level support. Individual word timing and time to first visible preview require a different source of evidence.

**Speakers.** An eligible enrolled turn is clean, has a known enrolment ID and lasts strictly more than three seconds. Each distinct person ID claimed on an intersecting segment counts once per human turn. A correct identity on a brief segment can therefore count towards prediction recall. The additional supported-turn measure requires every intersecting claim to match the expected ID and their union to cover at least half the turn. This coverage uses worker segment boundaries, which can include pauses between merged words.

| Measure | Numerator | Denominator |
| --- | --- | --- |
| Enrolled precision | Correct (turn, person ID) claims | All distinct (turn, person ID) claims on eligible turns |
| Enrolled recall | Eligible turns receiving their correct ID | All eligible turns, including abstentions and missing results |
| Unknown false claim rate | Annotated unknown turns touched by any claim | All annotated unknown turns of any length |
| Open-set precision | Correct (turn, person ID) claims | All distinct (turn, person ID) claims on eligible or unknown turns |
| Supported-turn precision | Eligible turns with one correct ID covering at least half the turn | Eligible turns with any claim |
| Supported-turn recall | Eligible turns with one correct ID covering at least half the turn | All eligible turns |

Short or unclean enrolled turns, overlap turns, and samples outside speaker annotations have separate claim counts or sample coverage. The report also shows eligible and unknown turns without any timed output. Read these denominators alongside precision to see abstentions and unscored coverage. Physical speech, representative held-out speakers and an independent threshold choice are needed for release acceptance.

## Verify the scorer

```sh
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=scripts python3 -m unittest discover -s scripts/speech_accuracy -v
```

The tests publish authored requests and results in a temporary directory and exercise the production worker contract and scoring CLI.


## Build the automatic naming policy

Choose the cosine-similarity threshold on a separate calibration set. Run the following on the independent human evaluation set using the same embedding model and the same enrolled reference voices as the worker.

```sh
PYTHONPATH=scripts python3 -m speech_accuracy.naming_policy --fixed-threshold "$THRESHOLD" --reference "$REFERENCES" --jobs "$JOBS" --results "$RESULTS"
```

The command emits a policy only for sources meeting 98% open-set naming precision and 75% correct naming on whole eligible turns in every required cohort. The correct identity must cover at least half of a clean turn longer than three seconds. It returns a failing exit status if no source qualifies. Microphone coverage includes wideband, narrowband Bluetooth and unreported routes. Mac audio includes VoIP and unreported routes. Each cohort needs evaluated unknown people and actual enrolled turns. Review the denominators, false names and threshold before placing the emitted JSON in `UI/Resources/SpeakerNamingCalibration.json` for packaging. A runtime with a different model or a changed voice library reverts to suggestions. Existing signed packages contain an empty policy until eligible evidence exists.

## Public Australian English transcript passes

This opt-in XCTest replays 23 pinned VCTK Australian English clips and eight quieter copies at −45 and −55 dBFS. It uses a prepared 16 kHz corpus and two existing local Whisper model files. Set the four paths below to a private working directory, the isolated debug XCTest bundle, the short-preview/ordinary baseline model and the quality model. Run from the repository root.

```sh
umask 077
PYTHONPATH=scripts python3 -m speech_accuracy.public_passes prepare \
  --inventory "$replay_dir/inventory.json" --pcm "$replay_dir/replay.pcm"

env -i HOME="$HOME" TMPDIR="$TMPDIR" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  RETRACE_TEST_DISABLE_FILE_LOGGING=1 RETRACE_TEST_NONINTERACTIVE=1 \
  RETRACE_PUBLIC_REPLAY_PCM="$replay_dir/replay.pcm" \
  RETRACE_PUBLIC_REPLAY_PREVIEW="$preview_model" \
  RETRACE_PUBLIC_REPLAY_QUALITY="$quality_model" \
  RETRACE_PUBLIC_REPLAY_CONTEXT=1 \
  nice -n 15 xcrun xctest -XCTest ProcessingTests.PublicTranscriptReplayTests "$test_bundle" \
  > "$replay_dir/replay.log" 2>&1 &&
PYTHONPATH=scripts python3 -m speech_accuracy.public_passes score \
  --inventory "$replay_dir/inventory.json" --log "$replay_dir/replay.log" \
  --test-executable "$test_bundle/Contents/MacOS/RetracePackageTests" \
  > "$replay_dir/aggregate.json"
```

Use the prepared ordered `inventory.json` beside its little-endian `.f32` clips. Each entry contains the cohort, speaker, reference, clip filename and SHA-256 of the float PCM. Preparation verifies the inventory, clips and resulting Swift corpus hash before writing a new PCM file. To prepare from scratch, use `prepare --fetch-public` and supply new paths for both the inventory and PCM. That explicit command fetches only the pinned VCTK files, uses local ffmpeg and discards its temporary downloads. A converter that produces different PCM will fail the corpus check.

The replay checks both model files against the pinned SHA-256 values before opening the decoder. All three passes use CPU with a one-thread permit. The replay emits one receipt with those settings and hashes for the corpus, models and loaded XCTest bundle executable. Keep that bundle available until scoring finishes. The offline scorer verifies the receipt against the supplied executable, requires the full ordered direct XCTest success markers for the single case, and validates the selected text using the revision decision and Swift’s word-change flag. It accepts replay output flushed after the final XCTest summary. Keep the raw log private because it contains the decoded public phrases. The aggregate JSON includes the verified receipt without paths or transcript text.

The report gives word error rate, exact first words, and matched counts over reference counts for recognised names, numbers and negations. It reports clip-level improvement, regression and ties by edit count, and whether the revision gate selected the reviewed text or kept the draft. Originals and the two attenuation levels appear separately. Timings show the first inference after model initialisation and the median and maximum subsequent inference in each cohort. The reviewed stage includes any retry taken in the production decoder. This small two-speaker comparison measures replay accuracy and local decode time with the chosen models. Live microphone capture, installed scheduling, saved transcript updates, speaker identification and whole-device resource use need separate measurements.

The context switch requests a version 2 receipt. On a declined quality revision, the replay can use the previous clip's confirmed result from the same speaker as a simulated neighbour. It applies production context filtering and checks for prompt copying. No reference transcript is supplied to recognition. The first clip from each speaker, quieter copies, missing or unconfirmed predecessors and prompts rejected by filtering cannot supply this evidence. These are isolated readings, so a preceding clip is only a test of contextual bias. A recorded continuous conversation needs its own evaluation.

Read `decision_effects` in each version 2 cohort. Quality compares its candidate with the draft. Context compares its candidate with `selected`, the text the replay kept after the quality decision. Both sections count attempted clips and reference words, then group them by outcome and the recorded revision-gate reason. Context attempts require a usable prompt. Use `context_replay` for coverage and final accuracy across the whole cohort, including clips the context pass skipped.

The replay logs a candidate after the storage eligibility checks. An unusable candidate may already be empty at this point.

`raw_candidate_better`, `raw_candidate_worse` and `raw_candidate_equal` count clips by the change in word edit errors against the same reference. The potential totals add the size of each clip's improvement or regression separately. The promoted totals show the effect of the selected text. Prevented errors and missed improvements measure the difference when the replay kept the previous text. Each clip's score counts insertions, deletions and substitutions. A tie can contain different mistakes.

Gate rejection takes precedence when both checks fail. An eligible quality reading is unchanged when Swift finds no word change. An eligible context reading is unchanged when the selection stays the same and the candidate has the same scored words. Other eligible context readings that fail the prompt safeguard appear under `prompt_safety_rejected`. The safeguard checks for copied wording and other unsafe edits. Each context attempt records only the combined safeguard result in its replay row. The report cannot count confirmed copies. The count in `prompt_safety_failed_clips` can overlap other outcomes, including unchanged readings. Version 1 keeps the earlier comparison without decision-level counts.

Run the companion's offline tests with `PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=scripts python3 -m unittest speech_accuracy.test_public_passes`.

## Which words survive the ordinary save and review path?

Use this diagnostic for a complete first save. It replays 24 public Australian VCTK 0.92 sentences (p326 and p374, 218 reference words) through AAC, the recording managers, private SQLite and the production Conversation view model. At each stage the saved wording in chronological order must match the text Conversation admits, byte for byte. A hidden guess, a filtered sound label or an order change can therefore stop publication of a misleading score. Each clip has its own recording. This check cannot measure a screen draw, live latency, microphone coverage, cross-recording overlap or speaker identity. These sentences have been used for diagnosis. Use a fresh, independent corpus for acceptance.

Use two new private directories (mode 0700) on a trusted Mac with Apple audio services available. Set `ref` and `run` to their absolute paths. Copy `saved_sentence_sources.json` byte-for-byte to `$ref/holdout.json`. For the text and microphone audio paths in each row, place each original file beside that copy using its basename prefixed by `decoded-`. For example, the first pair is `decoded-p326_361.txt` and `decoded-p326_361_mic1.flac`. The converter checks source and output hashes. FFmpeg 8.0 reproduced the pinned PCM.

```sh
umask 077
export RETRACE_TEST_DISABLE_FILE_LOGGING=1 RETRACE_TEST_NONINTERACTIVE=1
export RETRACE_RECORDED_PASS_DIR="$run"
python3 -B scripts/speech_accuracy/prepare_sentences.py --inventory "$ref/holdout.json" --output "$run/holdout.bin"
swift build --build-tests --jobs 2
suite="$(swift build --show-bin-path)/RetracePackageTests.xctest"
```

Run the following function in the same shell. Keep a separate private log for each attempt. Darwin XCTest and the recorder write to different streams. Saving them separately prevents an app diagnostic from splitting a test verdict in half. The scorer expects a direct run of one XCTest case, including its exit status. The extra suite emitted by `swift test` would make that evidence ambiguous.

```sh
replay_saved_conversation() {
  attempt=$(mktemp -d "$run/check.XXXXXXXX") || return 1
  log="$attempt/direct.log"
  result=0
  /usr/bin/nice -n 19 /usr/bin/xcrun xctest -XCTest \
    'RetraceTests.RecordedSentenceReplayTests/testOrdinarySavedSentenceThroughAutomaticReview' \
    "$suite" > "$attempt/stdout" 2> "$attempt/stderr" || result=$?
  cat "$attempt/stderr" "$attempt/stdout" > "$log" || return 1
  printf '\nRETRACE_XCTEST_EXIT status=%d\n' "$result" >> "$log" || return 1
  grep -E '^(SAVED_REPLAY |CONVERSATION_PROJECTION |PUBLIC_REQUESTS |RETRACE_XCTEST_EXIT )' "$log" || return 1
  return "$result"
}
replay_saved_conversation
```

The recording test stops with an explicit skip whenever a model reading is due. For each printed `PUBLIC_REQUESTS` batch, use its stage and SHA-256 as `stage` and `pin`. Set `model` to the local path of the pinned multilingual Small model for stage 1 or Large v3 Turbo for stages 2 and 3. Each request binds the PCM, prompt, language and timing options. The decoder checks the request digest and model bytes before inference. Keep the test data, generated requests, answers and results private. Use only public clips in this exchange.

```sh
RETRACE_RECORDED_PASS_STAGE="$stage" RETRACE_RECORDED_REQUEST_SHA256="$pin" \
  RETRACE_RECORDED_PASS_MODEL="$model" /usr/bin/nice -n 19 /usr/bin/xcrun xctest \
  -XCTest RetraceTests.RecordedModelReplayTests "$suite" &&
  replay_saved_conversation
```

Repeat only for outstanding requests. Keep the same scratch directory for all stages of one run. A selective third pass may make no request. Every stage still checks the words that survived. The test publishes a new `results.json` exclusively and refuses to replace an earlier result.

Use the final attempt's `$log`. Require a single passing case, zero skips, `SAVED_REPLAY stages=72 awaiting=0`, `CONVERSATION_PROJECTION stages=72 sha256=…` matching the file and the successful process exit. Keep the original log and file together. This check establishes consistency within a trusted local run. Record the source commit and test executable digest separately before comparing releases. Re-scoring an archived pair cannot establish the behaviour of a newer build.

```sh
python3 -B scripts/speech_accuracy/saved_sentences.py --inventory "$ref/holdout.json" \
  --results "$run/results.json" --log "$log"
PYTHONPATH=scripts python3 -B -m unittest discover -s scripts/speech_accuracy -p 'test_*.py'
```

### What happened to the saved preview?

The ordinary replay starts at the first full reading. To include the earlier
preview, start with a fresh private run directory and the same pinned
`holdout.bin`. Supply `previews.json` there from a separate measured run. It is
an array in inventory order with exactly 24 objects, each containing only
`index` (zero based), `samples` (the inventory's original 16 kHz frame count)
and `text` (one nonempty trimmed line of up to 4,096 UTF-8 bytes). Preserve the
original measurement log, model and test executable digests. A hash identifies
the supplied bytes. It cannot establish who generated those words.

For the short reading use the unpadded PCM payload of each record, omitting
the four-byte little-endian frame count. The December comparison used Tiny
multilingual with CPU only, one thread, live preview mode, English, no prompt
and no word timings. Each sentence supplies one enclosing window. The replay
assumes that review is available. It publishes those words through the
production excerpt ledger against the original PCM starting at frame 6,400
of the 15-second recording. The first full reader then reopens the verified
AAC. The ordinary replay can read raw PCM, so reuse only answers bound to the
same request and audio hash.

Set `RETRACE_RECORDED_PREVIEW_SHA256` to the independently recorded SHA-256 of
`previews.json`. Export it before running the function above, replacing the
XCTest selector with
`RetraceTests.RecordedSentenceReplayTests/testSavedPreviewThroughAutomaticReview`.
Follow the same request loop. Require the matching `PREVIEW_INPUT` receipt,
`SAVED_REPLAY stages=96 awaiting=0` and a matching 96-stage Conversation
projection. Unset the preview variable before any ordinary replay.

```sh
python3 -B scripts/speech_accuracy/saved_sentences.py --inventory "$ref/holdout.json" \
  --results "$run/results.json" --log "$log" \
  --preview-input "$run/previews.json" --preview-sha256 "$RETRACE_RECORDED_PREVIEW_SHA256"
```

Stage zero counts supplied words only. Stage one distinguishes a complete
first save from a retained excerpt. Stages two and three count attempts,
model calls and changes to the saved wording separately. Compare the
normalised word changes, errors corrected and correct words lost. An unchanged
transcript can still have had several model calls. The four snapshots per
clip measure saved words reaching Conversation. They cannot establish
latency, actual screen paint, recognition under load or performance on a
continuous stream of microphone input.

### Compare each proposed reading with Conversation

For a preview replay, keep the numbered answer files until this check
finishes. The new test writes one `PUBLIC_ANSWERS` receipt after every
expected stage completes. It hashes the concatenated binary SHA-256 digests
of the bytes actually decoded, ordered by clip, stage and call. The
comparison checks that receipt, the projected words, the supplied preview
and the original holdout inventory before reporting counts.

```sh
python3 -B scripts/speech_accuracy/reading_choices.py \
  --inventory "$ref/holdout.json" --results "$run/results.json" --log "$log" \
  --preview-input "$run/previews.json" --preview-sha256 "$RETRACE_RECORDED_PREVIEW_SHA256" \
  --answers-dir "$run"
```

Use `called_clips` to compare raw output and visible text on the same
recordings. Both are scored against the human reference, compared with
the words visible just before that stage. An empty answer counts as all
deletions. The separate nonempty comparison excludes those answers. The
all-clip view also counts unchanged text where the worker made no call.
An improvement held back means the proposed words scored better while
Conversation did not improve. A regression prevented means the proposed
words scored worse and the visible words held steady or improved. These
are end-to-end effects. Segmentation, filtering and the choice to save a
revision can all affect the outcome.

The receipt binds answers to this replay. Keep the separately verified
model-run logs, model hashes and test executable to establish where those
answers came from. Timing coverage describes the model's declaration,
checked for structural consistency. It does not establish that the word
really occurred at that instant. Earlier logs without this receipt and
stages with several calls cannot support this comparison. The existing
`saved_sentences.py` report remains available for those runs.

### Check paired saved readings before release

Use the preview replay above once all expected answers are available.
Build each policy with the same replay harness. For the baseline set
`RETRACE_RECORDED_PAIRED_AAC=freeze` in its test process. The test saves
one `public-<index>.m4a` per clip in its private exchange directory and
refuses overwrites. Copy just these 24 files alongside the candidate's
inputs in a fresh directory and set `RETRACE_RECORDED_PAIRED_AAC=reuse`
in the candidate process. Leave the variable unset for ordinary runs.

The candidate encodes the same synthetic recording again and requires all
240,000 decoded samples to match the baseline. It registers the exact
baseline bytes before inserting any recording, then checks them at every
stage. This keeps container metadata out of the comparison without
weakening the playback check. A missing file or different waveform fails
the replay. Use these options only for the pinned public clips.

Keep the baseline and candidate replays in separate private directories, each
with its own `results.json` and `direct.log`. Use one set of numbered answers,
the same pinned inventory and the same independently measured preview.

```sh
python3 -B scripts/speech_accuracy/compare_saved_readings.py \
  --inventory "$ref/holdout.json" --preview-input "$preview" \
  --preview-sha256 "$RETRACE_RECORDED_PREVIEW_SHA256" --answers-dir "$answers" \
  --baseline "$baseline" --candidate "$candidate"
```

The checker verifies both replay and answer receipts, pairs the AAC digests
for every clip and requires both replays to attempt the first two stages
with one model call per clip at each stage. The baseline must make at least
one third-stage model call. The candidate can omit a third-stage review or
call when that clip has fewer errors than the baseline by stage two. Any
additional third-stage attempt or call fails coverage. The report counts
permitted omissions and scores the text still visible in stage three.

The JSON contains clip indices, counts, scores and digests. Each stage compares
the candidate with the same baseline stage and with the candidate's previous
visible text, starting from the preview. Exit 1 means at least one clip gained
errors, lost a correct word or negation, or newly broke its opening word.
These losses can fail the check even when overall word error rate improves.
Exit 2 means the inputs or coverage did not support a paired comparison.
Exit 0 distinguishes an improvement over baseline from an equal clean
diagnostic. This gate covers fixed public replay clips only. Installed audio
performance and release acceptance need their own verification.
