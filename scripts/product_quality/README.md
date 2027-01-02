# Retrace transcription checks

Use one cycle per meaningful decision. Start with the running recorder, reproduce
one failure on private test data, change the smallest responsible component,
repeat the same measurements and inspect what got worse. No part of this
workflow schedules a task, edits a library, installs an app or sends recordings.

Use the [paced replay](PACED.md) to compare incoming words with saved excerpts
and the text shown by Conversation on the same public audio. The report
checks that the two processes used the same input and completed successfully.
See the [timing eligibility rules](PACED.md#timing-of-the-live-preview) before
using its controller latency figures.

Compare the same saved words with independent model runs using the
[first public recording set](PUBLIC_WINDOWS.md) and
[second public recording set](PUBLIC_SECOND_PACK.md). These checks measure
both errors and losses of previously correct words. A low error count
alone cannot authorise a change to the saved transcript.

## 1. Inspect the laptop

Run from the checkout root with Python 3.10 or later.

```sh
umask 077
python3 -B scripts/product_quality/cycle.py
```

The check matches the running image and its open default library to the files
on disk before and after reading. The checkout can differ from that image.
It uses a time-limited, read-only database helper and bounded log reads. A
privacy hold stops the content-dependent counts. The second privacy check runs
after scanning the logs. Each report describes its read snapshot. It cannot
authorise future disclosure after another privacy change. The saved-word
counts indicate possible spoken text in the database. They exclude decoder
placeholders and stand-alone sound labels recognised by the Conversation
filter, and keep speech mixed with labels. The counts cannot verify what was
shown on screen. The report shows missing CPU sample coverage separately.

Each source and time window shows `recorder_marked_blank` separately. This
counts a recording only if the scoped group has a single raw, transcribed
pass-one row with an audio path, a positive duration, empty text and the exact
recorder blank marker. These entries still count towards recording coverage.
They are separate from low-energy recordings awaiting recognition, and a lack
of words alone never qualifies. The count cannot establish that a file is
safe to delete. After upgrading from a report without this field, the first
comparison skips the changed window format and retains the backlog comparison.

Never bypass the privacy fence.
Aggregate evidence stays in the owner's private
`~/Library/Caches/RetraceProductChecks` directory. Keep those receipts and
build logs out of source control. An interrupted check or a change of image
or store starts a fresh comparison.

Exit 2 means the check itself could not run. Exit 1 means investigate the
listed conditions. Exit 0 still requires independent acceptance evidence.
First check for deliberate pause, missing evidence or capture gaps. Next
separate missing words from stalled quality reviews, missing context and
retained wording. Compare review permits, pressure reasons, persistence and
sampling coverage before changing CPU policy. Low activity alone cannot prove
that a recording is blank. Overlapping windows, sentence rows and distinct
recordings have different denominators.

`logs.audio_persistence` counts four types of error events from the audio
recording manager in the last hour. A recent recording can be healthy while
another recording's audio write fails (`media_save_failures`) or its saved
audio fails registration in the pending queue (`pending_row_registration_failures`).
The cycle flags each observed stage separately. It also counts calls to the
immediate transcription fallback (`fallback_invocations`). The immediate batch
worker reports some errors during model start, recognition and saving text
(`immediate_transcription_errors`). A fallback call
supplies a general persistence finding when the scan finds neither explicit
persistence error. Immediate transcription errors always have their own
finding. The same recording can generate several events. The counters have
no recording identifiers or error details and cannot establish how many
recordings were lost or recovered. Check log coverage alongside the counts.

Within the saved-draft and review checks, the report lists the last hour's
findings before recordings older than one hour and up to 24 hours.
`trace_older_quality_wait` points to saved words awaiting a quality review,
`trace_older_context_wait` to outstanding context requests, and
`check_older_saved_draft_coverage` to pending recordings where the check found
no saved words. To see how many, subtract each source's `1h` count from its
`24h` count for the corresponding measure. Each window uses the latest start
time within a recording group. Missing or inconsistent windows supply no
older finding for that source. The three categories can overlap, and their
counts cannot establish silence or transcription accuracy.

The global queue change includes arrivals. On consecutive valid checks at most
24 hours apart, `comparison.dated_backlog` compares pending and repair row
counts strictly before the previous check's millisecond timestamp, using the
same boundary in both database snapshots. It also counts current rows dated
from that boundary through the current check. Undated, invalid and future starts
are excluded from the date split and still contribute to the global queue total.
The older-row change measures net status movement, which can include status
reclassification, backdated rows and deletions. Completed transcriptions require
separate evidence. Without a valid prior baseline, the next valid check supplies
one for a later comparison.

On the same pair of observations, `comparison.review_windows` measures the
net change in each source's 15-minute, one-hour and 24-hour counts. All six
intervals end at the **previous** observation. The new read uses the same
transaction as the current windows. It may use up to 400 ms within the
overall limit and leaves 1.2 seconds for logs plus the separate privacy
check allowance. A slow reread drops only the optional comparison. Read
`net_change.microphone.24h` for the earlier day's microphone activity.
Use `quality_checked` and `context_checked` for saved review evidence, and
`quality_promoted` and `context_promoted` for saved later-pass words. A check
can leave the original words intact. A change in pass number can also move
a group from one category to another.

Each figure is a difference in totals. New recordings dated after the
cutoff are excluded. Late writes, deletions or corrected times inside that
period can still change group membership. Check `recordings`, `words` and
the pending counts before attributing an improvement to a worker. Invalid or
missing evidence withholds this comparison. No recording IDs or words appear
in the report.

For a one-off breakdown of the pending queue, run:

```sh
python3 -B scripts/product_quality/health.py --profile-pending \
  --database "$HOME/Library/Application Support/Retrace/retrace.db"
```

The protected snapshot counts pending rows in disjoint age buckets up to 15
minutes, 24 hours and seven days, then older, undated or invalid, and future.
Each boundary belongs to the younger bucket. Counts distinguish unclassified
batch candidates, exact low-energy hints, saved excerpt markers awaiting review,
and other pending rows. These markers describe queue state only. The command
runs the same privacy checks without reading logs or reporting any recording
content or identifiers. It leaves the regular cycle and its comparison alone.

For review work, use `--profile-reviews` with the same database argument. It
defaults to the last 24 hours. Add `--review-days` with an integer from 1 to 7
to extend this rolling window. Each source and recording is counted once across
the entire window, including recordings with rows on multiple days. The highest
saved pass tracks what was published. A reviewer can finish successfully and
retain an earlier version.
Compare `words_awaiting_quality_by_kind` with its repair breakdown to separate
saved sentences, unfinished repairs and drafts that were kept. The existing
`words_awaiting_quality` total still includes all recordings with readable
words and no quality-check receipt. Two disjoint counts describe the pass-one
portion of that total. `unchecked_pass_one_without_junk_flag` counts recordings
with at least one pass-one row with words and neither junk marker.
`unchecked_pass_one_with_junk_flag` counts recordings whose pass-one words all
carry the `probable_junk` status or the exact `junk_pattern` flag. A row with
words and neither marker takes precedence over a marked row in the same
recording. Unchecked describes receipt coverage. Eligibility also depends on
the recorder's junk and repair checks, valid media, matching ownership,
current visibility and an execution permit.

For outstanding context requests, the report seeks other transcribed batches
on the same track within 30 seconds. It uses an agreeing raw recording start
from the reporting window, then a valid canonical batch timestamp. It reports
legacy estimates and unavailable anchors separately. A following-only match
cannot supply an earlier prompt. Even an earlier match can fail the recorder's
checks for current text, recording origin or duplicated speech. No paths,
timestamps or words are included in the report.

For repair rows, use `--profile-repairs` with the same database argument.
It reports `needs_repair_rows` and the same age buckets. The classifications
apply in order.

1. `no_automatic_batch_path` counts rows whose `audio_path` fails the automatic
   selector's batch pattern. This check does not access recorded files.
2. `saved_excerpt` counts rows with the exact `windowed_recording_excerpt_v1`
   field value.
3. `first_pass_repair` counts rows carrying the exact comma-delimited
   `first_pass_repair_pending_v1` flag.
4. `other_repair` counts the rest.

The last two groups use the suffixes `_with_words` and `_without_words` for
possible spoken text using the same filter as the saved-word counts. An absent
transcript counts as without words.
Non-text values, invalid encodings and text above 32 KiB count as `_unchecked`.
The counts describe database rows and do not establish audio availability,
recognition accuracy or distinct recordings. Run one queue profile at a time.
The repair profile returns `sqlite_upgrade_required` on SQLite older than 3.43,
which lacks the required byte-size check.

When a recorder sends recognised native draft events, `logs.native_draft`
shows counts by microphone or system audio. Older logs omit the field. Only
fixed categories are accepted. No words, file details or recording IDs are
needed. The stages answer different questions.

- `proof` shows whether the saved file has a complete, single source range.
- `lookup` reports what the recogniser could supply. A wait for the final
  packet is separate from a request that was accepted without an ordered
  acknowledgement. A complete response may contain no spoken words. A
  recognised word crossing the cut can prevent a safe split.
- `analyser` counts failures while requesting finalisation. A failure can
  coincide with an acknowledgement timeout.
- `queue` counts native queue pressure. A later fallback can still save words.
- `save` reports whether the native write committed. The windowed outcome
  means the separate excerpt path handled the request. Check the saved row
  to establish whether it contains words. For registered originals,
  `reader_busy` and `read_budget` distinguish a busy database from a
  timed-out read. A failed privacy check reports `privacy_check`. Other
  unclassified verification failures report `verification_failed`. None of
  those outcomes establishes an audio decoding failure or allows a file
  to be discarded. Earlier builds could report these as `decode_failed`.

A single attempt can appear in several stages. Do not add them together
or use them to infer speech, silence or deletion eligibility. Check the
saved rows and revision receipts for coverage and subsequent reviews.

The last hour of `initial_readings` counts first readings without existing
words to compare. The app can flag a reading before it saves it. The
`revision_checks` counters separate updates to a preview, first-save
comparisons, quality checks and context checks. The four keys are
`preview`, `firstPass`, `quality` and `context`. Only logged comparisons
appear. A zero preview count is possible while live words are arriving.
Preview comparisons carry no model confidence score.

Within each stage, `kept` groups the reasons the earlier words won.
`eligible` includes unchanged wording (`equivalent`) and corrections,
including `corroboratedCorrection` for independent readings that agree
during the quality pass. The `corroboratedExtension` count requires a
correction within a uniquely located excerpt and a separate successful
check of the words before or after it. Both readers must agree on the
whole recording. These counts measure choices before saving.
Check the database for actual changes to the words. Compare the database counts,
`review_receipt_errors`, log coverage and source ages. A failed write needs
investigation. A deferred write or a protected term alone does not show a
database failure. No hypothesis, source path or transcript is reported.

`read_budget_by_phase` separates the search for a job (`selection`) from
reading the chosen recording (`recording`). Selection can stop at a database
deadline or after an explicit review exhausts its three search attempts.
The context pass also counts deadlines while reading nearby words (`context`).
The five counts add up to `read_budget_exceeded`. They count log events.
One recording may have several attempts.

`review_observations` reports timeouts separately from interruptions by
input, live speech or other governor reasons. The ordinary budget for a
short pause or waiting fresh speech is 15 seconds. If a fresh request
interrupts a full quiet grant, actual progress on a fresh recording can
earn one recovery turn in the next five minutes. This needs mains power,
five minutes of inactivity and another macOS grant. It stops at 60 seconds
or earlier if the user returns, speech needs the model, or pressure rises.
Ordinary quiet work without competing fresh requests can run past 15 seconds.

Separately, if two submitted short reviews time out within five minutes,
the governor normally waits five minutes before trying another short review.
During that wait it can make one 60-second attempt on mains power after at
least one minute without input, outside Low Power Mode, with current CPU
headroom and enough time left in the wait. Live speech, new or recent audio,
manual work, fresh OCR, temperature or memory pressure can stop it early.
A queued historical first pass alone does not prevent this attempt. The
native cancellation callback and database checks use a clock that counts
sleep, even before the next resource sample has arrived.
These observations do not change the cycle's exit
status. `review_release_elapsed_ms` counts releases with a measured duration,
shows how many logged at least 15 seconds after rounding to milliseconds
and reports the maximum. The governor can
release a turn after revocation. Check saved review receipts to establish
whether a result was committed.

## 2. Challenge consequential decisions

Request a single read-only second opinion after two fixes fail the same
reproduction, when observations conflict, or before a consequential change
to architecture, privacy, data integrity or release safety. Routine patches
use tests. Name the unresolved question, the alternatives and what measurement
would disprove the preferred explanation.

```sh
python3 -B scripts/product_quality/cycle.py --advice release_risk --check-auth
```

Other triggers are `repeated_failure`, `conflicting_observations`,
`architecture_risk` and `privacy_risk`. The optional check only inspects
local Claude Code status. It never invokes a model. Stuart's requested route
is Opus at maximum effort within included Claude Pro usage. An account type
alone cannot verify included usage. If the plan, charge route or requested
effort is unverified, record the block and run the local counter-test. Do
not change accounts, consume extra usage, send data via API or fall back to
another subscription. Keep advisory input to de-identified, authored cases
and aggregate measurements. Validate advice independently.

## 3. Reproduce and measure

```sh
python3 -B -m unittest discover -s scripts/product_quality
python3 -B scripts/validate_noninteractive.py debug --filter 'LiveTranscriptionControllerTests|LocalWindowedPreviewAdmissionTests|AutomaticAudioSelectionTests|RetainedDraftReviewIntegrationTests|SavedDraftSearchLatencyTests|InstalledManualRefinementTests|ManualRefinementPresentationTests'
python3 -B scripts/validate_noninteractive.py debug --sustained-preview-model "$TINY" --sustained-preview-fixtures "$WAV_DIR"
python3 -B scripts/product_quality/replay_report.py "$TRIAL_DIR"
```

The paced replay requires the pinned tiny model. Omit the fixtures option to
render the two authored sentences locally with Karen, or supply the verified
pair `microphone.wav` and `system.wav`. Do not supply recordings. For a series,
keep a fresh private directory with one unmodified direct XCTest log per run
named `trial-1.log` through `trial-20.log` and a `completed` file with one
space-separated trial number and exit status per line. Run the entire
`AppTests.SustainedLivePreviewTests` class each time against the same build,
backend and workload. Keep failed runs. The report checks the loaded test
binary digest, the pinned WAV pair, the selected model and backend requests.
The request alone cannot prove which hardware executed inference. Locally
rendered speech and samples of fewer than 20 runs are diagnostic only.
Each source needs its own timing receipt, the correct opening pair on the
first delivery, the final word, at least 75% of the ordered sentence words and
a passing enclosing suite. The report measures time to append, inference,
worst feed delay across the sentence and words reaching the controller. Only an
actual draw can establish visible latency. Cold and warmed replay logs record
feed delay in whole milliseconds rounded down. Every source in every trial
must report less than 200 ms to establish that the feed stayed within the
200 ms ceiling. The report shows each source's threshold, highest observed
delay and number of trials at or above the threshold. It separately counts
trials without complete feed evidence, including missing or invalid logs,
unconfirmed trial status and missing timing or controller observations.
Either measured late feed or incomplete feed evidence fails timing acceptance
and withholds controller and stage p95s for both sources, which share a feed
loop. Transcript and delivery checks still report available observations and
failures.

The warmed fallback run must also
observe a missing quality model, 500 pending metadata rows, 20 selector reads
and one governed recheck during the paced feed. It verifies that no rows
changed. This exercises the actual queue and a local model failure. A remote
worker outage and native speech session rollover need separate checks.

The final word and the final audio range are separate checks. The test uses
the full length of each original WAV, including quiet endings. The microphone
has 86,274 frames and Mac audio has 78,047. The extra two seconds of zeros
on each track give the decoder time to finish. A split in those zeros can
leave the final spoken passage shorter than a padded decoder block.
The test records the published range at the end of the feed, then allows up
to 500 ms for an outstanding result. It never waits for particular words or
gives the first word more time. The passage containing the last source sample
must have the right recording and continuity, and end in the expected word.
A late, missing, duplicated or incorrect ending fails the run.
The report requires one `TAIL_DELIVERY` line per source and distinguishes
results delivered by feed end from those arriving during the drain. Older
logs, including the former shared target of 96,000 frames, still yield timing
statistics when the feed evidence is complete and meets the timing ceiling.
These logs fail the delivery check.

The offline quality replay uses the fixed 32-word recording in
`Processing/Tests/Fixtures/WhisperTimedWords` and a separate in-memory
database per case. `LocalQualityReplayTests` always checks a repeated
neighbour. It must leave the second reading searchable and the AAC intact
without starting another decode. With `RETRACE_LOCAL_QUALITY_REPLAY_MODEL`
pointing to a local Turbo file, two more cases require all 32 words, four
critical phrases, a matching audio link and unchanged media. One restores a
missing word on pass two. The other has an independent earlier sentence and
corrects a substitution on pass three. A review skipped for lack of new
context does not count as a correction.

For a cold check, start a fresh process without first decoding a warm-up clip.
The test requires the pinned audio pair so synthesis cannot prime the audio stack.

```sh
python3 -B scripts/validate_noninteractive.py debug --cold-preview --sustained-preview-model "$TINY" --sustained-preview-fixtures "$WAV_DIR"
```

For a series, use a separate directory and a new XCTest process per trial.
Select only `AppTests.ColdLivePreviewTests`, set `RETRACE_COLD_PREVIEW=1`
and use the same explicit model and pinned fixture variables as the warmed test.
Keep the same `trial-N.log` and `completed` format. Score the cold runs separately.

```sh
python3 -B scripts/product_quality/replay_report.py "$COLD_TRIAL_DIR" --cold
```

The cold report requires an unprimed feed receipt from the single cold test
and reports the backend request from the replay identity. Startup checks are
inapplicable. Timing, transcript and queue evidence must meet the same gates
as the warmed replay. Keep cold and warmed logs in separate directories.

## 4. Release and recheck

Record the source hash, clean debug results including skips, a separate clean
optimised build, bundle and model hashes, signature, permissions and verified
rollback before replacing anything. Keep capture and storage changes separate.
Run the same checks against the mapped installed image after any approved
change. A signed bundle on disk cannot prove a running upgrade.

- Under 500 queued recordings and broken quality work, measure missing words
  and p95 below two seconds on each track, separately for cold, warm, rollover
  and refusal cases. Measure search from recording commit separately.
- Use [independently labelled speech](../speech_accuracy/README.md) for word
  errors, critical terms, leading words, uncertain speech and speaker precision
  and recall. A saved review receipt does not establish accuracy. Keep speaker
  names gated at 98% precision and 75% recall on eligible enrolled turns.
- Require exact playback, surviving corrections, non-leaking captions and
  continuous coverage. Rehearse failure, cancellation, restart and rollback
  with private fixtures. An untested privacy or storage change stays off.
- Use [matched performance comparisons](../live_context_acceptance/README.md)
  for three hour-long dual-source pairs. CPU, memory, energy and foreground
  latency must stay within 10% of the baseline. Report the one-core CPU
  target and active-use reduction separately. Include the measurement gaps.

Keep installation, performance and acceptance open until independently
verified. Recheck after an observed regression, host or route change, or a
new build. A quiet interval and a green test suite alone cannot close a
reported defect.

## Prepare a local candidate

Use the recording Mac's normal signing session, a fresh detached worktree and the full reviewed commit. Run with Python 3.11 or later. The laptop's verified interpreter is shown below. A plain preflight leaves the checkout untouched.

```sh
umask 077
python_path=/Library/Frameworks/Python.framework/Versions/3.13/bin/python3
"$python_path" -B scripts/release_validation/stage_transcription.py --commit "$reviewed_commit" --check-only
```

Omit `--check-only` to run the full headless suite and a separate clean optimised build, then stage the signed candidate in a new private directory. The helper checks the source, the installed app and its matching Developer ID, the pinned preview model, storage headroom and the existing Sparkle archive. Supply `--sparkle-archive` with an absolute path if the pinned archive is outside the usual SwiftPM cache. Logs and receipts stay outside the worktree. Preserve a failed run for diagnosis and use a fresh workspace for the retry.

Staging leaves the recorder running. Independently verify the signed package and receipt before pinning them for the installer. Require the private rollback rehearsal and a fresh recording check before declaring an installation successful. No staging or signing check proves installed accuracy or acceptable CPU.

### First words in the native Conversation view

For a separate headless run, use a debug build with the pinned Tiny model
and both authored WAV files above. The hidden test refuses to acknowledge
a screen draw. It checks the actual first nonempty native text fields
intersecting the visible part of the transcript inside the hidden window.

```sh
umask 077
export RETRACE_TEST_DISABLE_FILE_LOGGING=1 RETRACE_TEST_NONINTERACTIVE=1
export RETRACE_TEST_NATIVE_PACED_DRAFT=1
export RETRACE_SUSTAINED_PREVIEW_MODEL="$PINNED_TINY"
export RETRACE_SUSTAINED_PREVIEW_FIXTURES="$AUTHORED_WAV_DIR"
for mode in cold warm; do
  RETRACE_PACED_DRAFT_MODE="$mode" swift test --filter \
    LiveDraftPresentationLatencyTests/testPacedPCMFirstWordsMountOnBothTracksWithPendingBacklog
done
```

The quality-model preflight must fail with a missing model. The test plays
the two authored tracks in real time through the shared fallback recogniser,
queries the actual pending selector 20 times during each feed and checks that
all 500 private pending rows survive. One process per trial. Warm runs first
decode the pinned readiness clip. Collect stdout separately from XCTest
stderr, require a passing test and keep failures. Each `PACED_DRAFT` row
reports time since the start of the WAV including leading quiet. Polling
the view every 10 ms can miss a transient change. Count wrong openings and
misses separately. Do not use a hidden-window measurement as screen latency
or as evidence of an active remote worker outage, acoustic performance or a
particular GPU backend.
