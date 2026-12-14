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
