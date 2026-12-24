# Retrace transcription checkpoint · 23 December 2026

## Follow-up to the signed trial

The first installed trial continued to report preview interruptions and repeated queue read errors. One local review was interrupted on renewed input. One contextual selection exceeded its time budget. Treating a deferred review as successful would conceal unfinished work.

The Apple Speech adapter could push a burst from a 32-packet subscription into an additional 16-packet queue before the recogniser read it. The follow-up pulls converted samples as requested. The existing upstream limit and discontinuity checks remain. The original logs cannot identify which queue produced every interruption.

Automatic first-pass selection now owns a separate read-only connection through shutdown. Recheck the selected row, current status and privacy fence on the writer before inference. An admission failure leaves the row pending. Retry from 250 ms to two seconds, waking on new audio. No audio paths or words are needed in failure diagnostics.

An optional third-pass lookup could visit all 5,303 second-pass rows on this laptop. Unbounded history now probes the 128 newest second-pass writes alongside normal chronological coverage. An expired shortcut returns the completed page boundary within the same time budget. The chronological cursor still covers older work.

An incremental trial failed to link an old AudioProcessingManager initialiser in previously compiled tests. Use separate empty scratch directories for final debug and optimised builds after the reader interface change.

## Why recent words were waiting

In the retained log sample on the recording laptop, 653 selection deferrals reported a busy connection and 19 reached the read deadline. The sample contained 187 second-pass decisions that kept the original wording, including 35 equivalent results, and no observed third-pass decision. These are event counts, not a database integrity check or an accuracy score. A quiet classification does not prove silence.

Saved microphone history had a gap from approximately 15:04:32 to 18:15:47 Brisbane time. A crash report was captured at 15:57 during that interval. The gap began earlier and its cause is unresolved. New microphone and screen records were observed again before this candidate. No microphone or capture settings were changed.

## Changes

- Give recent eligible speech from the last 15 minutes up to three quality turns before another backlog opportunity. Preserve the pass rotation when recent work arrives. Remove the seven-day expiry on older checks.
- Keep a bounded cursor through quiet first-pass work, pace recent repairs and back off individual failures. Keep both quiet and older speech eligible. Continue to yield to live use.
- Select automatic reviews through a separate read-only connection with a bounded retry. The writer still validates the current recording and evidence. A busy database remains a deferral.
- A second pass can preserve the first draft and request a contextual check if the words disagree. Use nearby words from the same track and revalidate them. Record a completed check even if the proposed correction is rejected. Do not infer disagreement from an ambiguous older review receipt.
- Preserve original recordings and earlier revisions. No schema change, backlog reset, mass rewrite or silence deletion.

## Verification before packaging

The first local compilation was invalidated by an edit during the build. The laptop was heavily loaded, so validation moved to the companion using project source and authored fixtures. The first focused run failed. A pending-page lookup left a read transaction open across the privacy fence. Finalising it first fixed that path without weakening privacy. Three new fixtures needed real first-pass provenance or repair flags, and the validation archive was missing its authored search recording.

The corrected run selected 195 tests, with 193 passed and two opt-in checks skipped. These cover paging across quiet rows, contention, cancellation, same-source contextual comparison, retaining the original searchable text through restart and draft search under a 500-row backlog. The native governor observation and local Turbo replay were not exercised in that run. Clean build, installation, live throughput and accuracy require separate evidence.

## Signed trial 2612.23.1

The frozen source 40bede8 passed the clean focused debug rerun on the companion (195 selected, two optional skips) and a separate clean optimised build. The laptop ran the skipped local Turbo test with Metal requested. Across the three scenarios using the same 32-word authored AAC fixture, the second pass and both contextual cases each matched 32/32 words and 4/4 key phrases. Each preserved the AAC and exact search hit. This is a narrow regression check. General recognition quality and speaker naming are unmeasured.

Packaging initially refused a source-directory mismatch in a Whisper runpath. Matching the frozen checkout to the build path fixed it with the checks unchanged. All 75 release script tests passed after using canonical sorted receipt bytes in the new failure fixtures. A failed post-swap check for this pair can restore only the verified predecessor while the library remains unchanged and stopped. Signed exchange and rollback were rehearsed on private APFS history.

The recording laptop launched 2612.23.1 in the background at 19:08 Brisbane time. The signed executable matched the running process. The restart left 10.978 seconds uncovered on microphone and 11.112 seconds between screen frames. The first 27 microphone windows after restart had continuous timestamp coverage, all files present. Three decoded with nonzero PCM. A read-only screen check was stopped when the query plan scanned a virtual table. The bounded row-ID check matched eight new screen entries and seven older audio entries. No newly searchable speech was confirmed in that check.

The first six minutes exposed 11 dropped-input notifications in two bursts, repeated initial queue read errors and a deferred contextual scan. The app process averaged 58.4% of one core in one unmatched minute with a 233.2% peak sample. These remain open. The governor reported host load and scheduler deferrals. No data was deleted to force progress. See the review-2612.23.1 receipts in docs/fixtures/release-validation. For rollback after normal quit use the pinned app-only installer with the 2026-12-23-transcript-review-2612.23.1-recovery directory under Retrace Candidates. That restores 2612.22.2 and preserves recordings.

## Follow-up installed · 2612.23.2

The companion ran a clean optimised build and 212 selected tests on frozen source 023c502. Four skipped, zero failed. Two of those skips passed separately on macOS 26 on the recording laptop, testing ordered Apple Speech input and rejection of gaps. The local Turbo replay also passed with zero word errors and four critical terms in each of three trials on the same 32-word reference. No additional accuracy or latency claim follows from one reference. All 81 release checks passed. Rehearsal covered signed exchange and reversal on private APFS history.

The signed app started in the background at 19:26:53 Brisbane time. The running binary and saved predecessor were verified. Use the app-only installer for this pair with the 2026-12-23-transcript-review-2612.23.2-recovery directory to return to 2612.23.1 after normal quit. The microphone restart gap was 6.817 seconds and the screen timestamp interval was 11.232 seconds. Ten new microphone windows had continuous timestamps and files, and three decoded to nonzero audio. All ten were still pending at the check. All eight sampled audio rows matched the index, one newly written since restart. That does not establish transcription of new speech.

Within 115 seconds there were four more preview interruptions and seven busy diagnostics. Review attempts are not completed revisions. In the first unmatched minute the process averaged 126.9% of a core, above budget. A second independent process sample again caught historical OCR walking the entire segment archive even though the exact relative path was available. The pre-inference checks for pending and later passes still use the shared database connection after independent selection. Address both. See the review-2612.23.2 receipts in docs/fixtures/release-validation.

## Contention and review accounting

The running 2612.23.2 trial eventually made real quality comparisons. One matched all 23 words from the earlier version. Other comparisons preserved existing wording on protected-term conflicts. The summary counted a kept transcript as silence. The follow-up counts only a committed decision as kept and reports unsuccessful saves as deferred. Neither is evidence of silence.

Use the same owned reader for selection, validation, retained text and preceding context. Require a fresh privacy check per read and preserve transactional publication checks on the writer. Separate selection and validation diagnostics. Real interruptions clustered around review work, but that correlation alone cannot identify the failing queue. Give each preview input stream up to 128 packets, delivered immediately, and report an overflow at the recogniser input separately. Coverage still ends if samples are lost.

Two short process samples caught archive enumeration for OCR. The recorded native location on this laptop matches the chunks/year-month/day/ID layout. Read that exact file for finalised OCR after checking the existing WAL precedence. Reject symlinks and invalidate the frame generator if the file changes. The worker's accepted path grammar stays unchanged. Legacy ID lookup and deletion remain separate.

The recording laptop had 221,027 pending rows and 25,114 repair rows around 19:34 Brisbane time. This is an index count by status and includes overlapping windows and possibly quiet audio. It is not a duration or count of missed conversations. Preserve history. No audio was selected for deletion.

## Verification before the third trial

On 2612.23.2 the 19:26:53–19:42:23 Brisbane sample recorded 23 first-pass decisions, five quality checks, one deferred context scan, one contextual decision, 15 busy diagnostics and 29 preview interruptions. The third pass at 19:40:16 proposed 33 words, matching two of the previous 12 with a protected-term conflict. The earlier wording stayed. A read-only query found a new recording with first-pass words and both review flags. This confirms review of an actual recording, not the accuracy of either hypothesis. Another unmatched minute averaged 170.6% of one core.

Clean optimised source 383c71e and the focused debug run share the same production files. The storage regression initially compared /var with /private/var and failed again on both Macs. Only the test changed in 6d31ce1 to resolve both paths. The clean rerun on the companion ran 232 tests, including database contention, privacy, source changes, WAL priority, exact video reads and replacement. Four skipped and zero failed. On the M1 Max, both native buffer cases, all three corrected video cases and the actual Turbo replay passed. The replay used the same 32-word reference with three different contexts. Keep corpus accuracy, speaker precision, live latency, thermal impact and backlog completion separate.

All 88 release checks passed after canonicalising a test receipt to the signed format. The signed 2612.23.3 pair passed private APFS exchange and reversal tests with authored history and privacy fences intact. An active reader check prevented the initial restart while other audio applications were using input. No app was forced to quit.

All four companion skips were run explicitly on the laptop. The final native observer check passed in 93.408 seconds including resource sample freshness, joined close and restart. It measures monitor behaviour only. A matched CPU comparison and first-word latency under a failing worker remain open. The three native video regressions passed on the corrected laptop test bundle too. Removed only the three private source, build and test scratch directories from the build Mac. Retained release evidence and recovery pairs.

## Laptop installation and follow-up · 2612.23.3

The guarded swap completed after the initial wait. The signed binary from 383c71e started at 20:09:39 Brisbane time. Its running executable and the rollback app were verified. The installer preserved database metadata during the exchange. For an app-only reversal after normal quit, the 2026-12-23-transcript-review-2612.23.3-recovery directory under Retrace Candidates holds the verified 2612.23.2 predecessor. Reversing the app does not reverse changes made by the running application. The companion was used to build and test with authored inputs.

The microphone restart gap measured 5.332 seconds and the screen timestamp interval was 5.857 seconds. The three restart gaps totalled 23.127 seconds. An earlier microphone gap from 15:04:32 to 18:15:47 predated these swaps. A crash report falls within that interval. Its cause remains open.

At 20:17, the first 44 microphone windows after launch all had files and continuous timestamp coverage. Three recent files decoded to nonzero PCM. Eight audio hits and eight screen hits matched the search index. These checks do not measure recognition accuracy or search latency. Of 44 files, 21 remained pending. There were 20 first-pass decisions, two quality decisions and no contextual decision yet. The second passes kept prior wording on protected-term conflicts, with 3 of 6 and 15 of 20 earlier words matched. Both files requested context. No pending-queue busy diagnostic was logged in the observation window. There is still a substantial backlog.

The 30-day screen policy ran on all three launches. Each run reported 10,000 older frames removed. In order, the logs reported removal of 1,875, 1,969 and 1,734 application sessions and 194, 289 and 246 video files. These were real history removals. The code limits file removal to screen chunks and skips sessions linked to audio or transcript words. No audio cleanup was requested by the installer. No retention setting was changed. Before further restarts account for this startup work and the recording gap. Avoid repeated restarts during diagnosis.

The first short unmatched CPU observation averaged 125.8% of one core and the next averaged 172.4%. A startup sample caught retention transactions. A later sample caught the saved first-pass queue in CPU Whisper attention. The two readings are well over the target. Neither is a controlled benchmark. A recogniser input overflow at startup caused one dropped-input event. The previewInterruptions field counts only that event type. Other states included discontinuities, brief resource pressure and invalid input at 20:13:47.006 followed by listening at 20:14:17.517. The 30.511 seconds reflect recogniser availability, not a gap in saved samples. See the review-2612.23.3 receipts in docs/fixtures/release-validation.

## Third pass verified on the recording laptop

By 20:20:28, a new recording had first-pass text and both review receipts. At 20:20:11 the contextual proposal matched 12 of 20 earlier words and the loss guard preserved the earlier text. This is a completed third-pass check. It is not proof that the draft is correct. A separate turn yielded to host load. Two quality selections ran over the read budget, distinct from a busy pending-queue warning. The second recogniser overflow occurred after resource pressure. The log showed listening again 108 ms after that dropped-input report.

The two context receipts record the later sample. All 63 microphone windows had corresponding files with no uncovered interval between them after the restart. Thirty were pending, six needed repair, two needed review and three were classed as probable silence. Twenty-two were marked transcribed. None of these counts measures unique speech duration. The window includes 26 first-pass decisions, two second-pass comparisons and one contextual comparison. The remaining backlog and performance are outside acceptance.

## Source follow-up · separate from the running app

A native invalid-input result used the same 30-second wait as a persistent service failure. Commit b2b813c allows one immediate recovery per normal retry interval, triggered by the next valid packet on that source. An input arriving between stop and wake registration is included. Repeated errors keep backoff. The packet subscription retains its existing lookback, privacy checks and revision invalidation. Commit fad2931 gives saved fresh first passes one Whisper thread while above the app budget. Live keeps its existing allocation and the normal saved allocation returns after sustained recovery.

The first companion test build selected the system command-line tools with SDK 15.5 and failed on differing SQLite module definitions. Selecting Xcode with SDK 26.2 and a fresh scratch directory corrected the toolchain. Against the installed production source both new invalid-input tests failed as expected. The patched focused debug run selected 108 tests, 107 passed and the opt-in monitor test skipped. Ten further runs of all 12 controller cases passed. The follow-up is not installed. Leave the recorder running during verification. Check recogniser overflow, actual latency, throughput and active CPU against matched workloads before making a performance claim.

The skipped native monitor test then passed separately on the companion in 93.271 seconds. The monitor test checks sampling, close and restart. The running laptop still uses 2612.23.3. There was no fourth restart, no settings change and no new optimised build of the source follow-up.

## Overnight check · 24 December, 10:22 Brisbane time

The laptop still ran 2612.23.3 from the prior evening. No restart, installation or settings change during this read-only check. The Live retry and first-pass CPU changes remain source only. No private audio, text or screen content was copied for this report.

- At 10:21, 223,376 rows were pending and 26,037 needed repair, up 2,349 and 923 from the 19:34 count. Overlap and low-energy rows preclude a speech-duration estimate. In 5,105 microphone windows since the last launch, 4,485 were pending with a low-energy flag. Never infer blank media from the flag.
- Of the 5,105 windows, 333 had text, 59 had evidence of a quality review, 57 requested context and 16 had a contextual review. A later timestamp check across 5,111 windows found no uncovered interval longer than a second, with 41 contextual requests still outstanding. The ordinary read exceeded a three-second diagnostic limit. An explicit time-index range completed within the limit.
- Across new and older material the log recorded 886 second-pass attempts, 866 kept, six refined and 14 deferred. Of 33 contextual attempts, 31 kept earlier words and two were deferred. There were 61 read-budget events in the logs. Zero busy warnings for pending queue selection does not establish database health. Compare actual candidates with reference speech before changing the replacement rules.
- A 60.5-second process CPU sample averaged 93.5% of one core, peaking at 186.4% in a two-second interval. The only two draw traces were 26.30 and 25.35 seconds. Both were logged at the same instant. Around 22 seconds came after recognition in both. They cannot establish visible Live latency without knowing when the view was on screen. Measure continuously visible speech independently of late display of older results.
- The existing 30-day screen policy continued hourly. Fifteen runs including the last launch reported 150,000 older frames and 3,272 video segments removed. Repeated startup is only one contributor. Account for the screen history policy independently of the audio backlog.
