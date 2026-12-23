# Retrace transcription checkpoint · 23 December 2026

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
