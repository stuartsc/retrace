# Conversation history freeze, 14–15 December 2026

## What failed

On the recording laptop, the signed 2612.14.3 Dashboard stopped responding while reading older words. The three main-thread samples taken at 23:56, 23:57 and 00:01 Brisbane time spent 594/596, 419/422 and 272/273 ticks in the SwiftUI run-loop observer. The stacks showed the lazy layout looking up row identities and the scrolling system resolving the closest passage. A repeat at 00:18 showed the same observer on 163/163 ticks. The samples support a layout stall. They do not measure how much each individual view modifier contributed.

Microphone files continued to arrive. At 00:14 the newest saved frame was still dated 23:54:36.745, so uninterrupted screen coverage cannot be assumed. No personal recordings, text, process samples or database rows are included in this report.

## Repair

- Keep the reading position in the native scroll view. Record the first visible passage after input without sending the binding through the whole dashboard. Use explicit jumps for returning to live and restoring the reader.
- Resolve identifiers separately from paragraph content. Looking up one identifier used to copy both the paragraph and its neighbour.
- Request history once per completed page on actual movement towards the older edge. The final visible paragraph counts even when macOS revises its estimated document height. Continue to offer manual retry when loading fails.
- Let the reader own a cancellable request. Paging survives footer eviction, and two requests cannot collapse into one Boolean change during a render. Leaving the reader or returning to live cancels the request.

## Reproduction and discarded attempts

The hidden native mixed-height test on the predecessor missed the first append. The first repair at `d97ee19` still missed page changes. Its optimised build was excluded from signing and installation. The next revision at `e4e4917` uses direct request ownership and checks the final paragraph. Tests must wait for a fetched page to reach the native observer before issuing another End key. The post-input check must also run immediately after a jump, including when the last row is temporarily outside the realised layout. Waiting for that row before delivering the movement can leave the test waiting for its own missing input.

The checks use private SQLite data, authored words and hidden AppKit windows. They do not move the pointer or activate the dashboard.

## Verification

The clean optimised build used `e4e4917`. The production sources remained unchanged while the native tests were improved. The [build](fixtures/release-validation/conversation-freeze-2612.14.4-build.json), [signature](fixtures/release-validation/conversation-freeze-2612.14.4-signing.json), [rehearsal](fixtures/release-validation/conversation-freeze-2612.14.4-rehearsal.json) and [test results](fixtures/release-validation/conversation-freeze-2612.14.4-tests.json) are separate records.

- The full debug run reported 2,091 tests, 30 skips and zero failures. A separate repetition revealed that the mixed-height test still withheld its final movement while waiting for an estimated row. The final test delivers every step through the native observer and checks the position when prefetch actually starts. It then scrolls through the first added line, checks the oldest passage and returns to the newest.
- The final focused run passed 113 tests. All 11 native scrolling checks passed, including the opt-in traversal at widths of 820 and 1,280 points. Both loaded 100, 200, 300, 400, 500, 600 and finally 647 entries across two days. Each ended with 12 native rows realised. The two 500-paragraph cases each passed five additional isolated repetitions. These timings cover a private fixture, not whole-app performance.
- All 45 release tests passed. A private APFS exchange and rollback verified signed versions 2612.14.3 and 2612.14.4 and retained the authored history and privacy intervals.

## Laptop at 00:29 Brisbane time

The installer verified both bundles and prepared the replacement. At 00:26:10 a normal quit was requested. The old process remained active for the full 105-second timeout. The original quit preference was restored and verified, no force quit was issued, and no app exchange took place. The standalone installer checked the staged pair and refused to run with the old process open. At 00:29 the old app had saved microphone audio through 00:29:15, while the latest frame was still 23:54:36.745. No claim of screen coverage, live installation, physical scrolling acceptance or transcription accuracy is made.

## Installed on the laptop at 11:27 Brisbane time

The overnight instance had already exited. The next 2612.14.3 process had started at 01:43 and was saving both microphone and screen records before the update. The neighbouring screen timestamps around the overnight gap were 23:54:36.745 and 01:43:37.861. Measuring microphone file coverage from original media manifests, existing files and sample counts found one 7.347-second interval without coverage. Counting raw transcript rows alone overstated the uncovered time because some recordings had derived rows.

With restart approval, the running instance exited normally in 2.425 seconds. The installer exchanged only the app, reopened it in the background and restored the original quit preference. The [installation receipt](fixtures/release-validation/operational-install-2612.14.4.json) records the running executable, retained signed predecessor, unchanged database metadata during exchange and unchanged capture and preview settings. The microphone was enabled and Mac audio remained off.

The first five microphone files decoded with nonzero samples after a 6.337-second restart gap. No further gap over 10 ms occurred in that sample. The first 26 screen records all had video references. The preview reported resource pressure twice and returned to windowed preview both times. No dashboard was brought forward. The installed window still needs a physical deep scroll, resize and Return to live check. These recording checks establish neither speech accuracy nor preview latency.
