# Retrace capture metadata, 15 December 2026

## Why the importer stopped

The installed laptop build 2612.14.4 was writing audio and video. None of the newest 300 segments had an app, window title or URL. The primary Mac's mirror showed the same pattern. Its most recent AI-chat run returned 3, the importer's signal that it cannot identify conversations.

Two separate capture rules caused the loss of context. WindowServer overlays counted as private windows and stripped the context for the whole frame. In Chrome the accessibility title may include the app and profile after the tab title, so the URL lookup rejected valid matches. The ordinary URL scrubber also removed conversation IDs.

## Source and limits

The candidate uses the recording and scrolling repair from 2612.14.4. Source `49eb87b` applies the six changes from the Chrome repair branch on top of `c841328` and adds checks for fresh document attribution and the signed app pair.

- Only a non-zero layer owned by the resolved WindowServer executable gets the system overlay exception. Unidentified apps, private windows and user exclusions still go through the existing checks.
- A permitted browser visit can reuse the activity monitor's accepted HTTP or HTTPS address. Process and window generations, display, adapter, title and the window notification revision must match. The two-second reconciliation refreshes a three-second expiry. A failed read, a changed visit or pause withdraws the address. The first frame of a visit can lack a URL.
- Four approved HTTPS address forms keep their conversation UUID. Other opaque paths remain scrubbed. Query strings and fragments stay excluded. Chat text, titles and addresses are absent from these validation records.
- The recording library, audio worker, transcription settings and Fuse Intel code are outside this change. The repair cannot reconstruct missing context in earlier segments.

## Operations

The outgoing build also had a period of rejected captures during repeated window notifications. At 11:58 Brisbane time the recorder reported changes both before and during pixel capture. The 12:00:34 sample showed 16 of 16 accepted after the burst subsided. A fresh video file contained mapped frames and the segments still lacked metadata. This separates the notification issue from the missing metadata. No capture checks were disabled.

The importer counts unidentified segments over the most recent 24 hours of capture. At noon all 7,980 in the laptop sample were unidentified. A working local capture, a mirrored conversation, a successful import and a cleared health warning must therefore be checked separately.

## Test and installation record

The [targeted test record](fixtures/release-validation/metadata-2612.15.1-tests.json) covers 19 requested tests and eight additional Accessibility notification regressions. The first debug build had already compiled the shared policy before the malformed path checks were added. It failed three assertions on doubled slashes and route case. The rerun rebuilt the policy and passed all 27 tests. The tested Swift files matched the frozen release tree. No full suite ran on the recording laptop.

The [clean optimised build](fixtures/release-validation/metadata-2612.15.1-build.json) and [Developer ID signing receipt](fixtures/release-validation/metadata-2612.15.1-signing.json) cover the five production files. The exact macOS designated requirement matched the installed app under team CC88WZ5SQ7. All 49 updater and packaging tests passed. The [APFS rehearsal](fixtures/release-validation/metadata-2612.15.1-rehearsal.json) verified both signed apps and preserved private test history, including held and erased intervals.

At 12:22 Brisbane time the old app quit normally. The installer exchanged only the app bundles and relaunched in the background. The [installation receipt](fixtures/release-validation/metadata-2612.15.1-installation.json) confirms the running executable, unchanged database file metadata during exchange, restored quit preference and the retained, signed 2612.14.4 bundle. Recovery uses the project installer's `rollback` action with the private `2026-12-15-metadata-2612.15.1-recovery` directory after the app and other writers have stopped.

The [restart sample](fixtures/release-validation/metadata-2612.15.1-resume.json) measured 5.801 seconds between saved screen frames and a 6.097-second microphone gap. The first 62 frames all linked to video. Eleven new microphone files arrived without another gap over 10 ms and five decoded with nonzero PCM. Microphone capture remained enabled and Mac audio remained off. The first new segment carried a real terminal app and window title. It covered multiple frames while focus stayed unchanged. The new app recorded no permission-loss event. A separate diagnostic process could not read the system permission database. No grant was modified.

## Chrome and primary status

The [isolated contract test](fixtures/release-validation/metadata-2612.15.1-import-contract.json) passed four synthetic addresses from the frozen Swift policy to the importer with the same SHA-256 as the primary. All four conversations landed in temporary SQLite and full-text search. No redacted text landed. The graph client was a test double.

At 12:28 no live Chrome conversation had been observed after restart. The last primary run at 12:23 returned 3 with a mirror that only reached 12:14. This cannot validate the new build. The browser connection was unavailable and no private chat was brought to the foreground. A temporary read-only check on the laptop looks for a permitted Chrome conversation with an unredacted frame, a corresponding nonempty document on the primary, an advanced scan marker and an AI-chat run returning zero. It stores aggregate status in the private verification directory, stops on success or a build change and expires at 16:22 Brisbane time on 16 December. No importer settings, capture preferences or historical records were changed.

At 12:30 the [read-only mirror check](fixtures/release-validation/metadata-2612.15.1-mirror.json) found the same first post-restart segment time with app and title on both Macs. The focused terminal stayed in one segment. All 249 post-restart frames checked linked to video across three files. There were 49 new microphone recordings. At that check 8,639 of the latest 8,640 segments still lacked attribution. A real Chrome visit was still pending then. The app pair and running signature were checked again. The disposable build caches from this update were removed after verification, retaining the signed apps and receipts.

## Real conversation and search

At 13:50 Brisbane time a Claude chat opened in Chrome. All four unredacted frames contained text on the laptop and on the primary mirror. A single requested run of the normal AI-chat importer at 14:06 wrote one conversation with zero record errors. A read-only full-text query through Fuse Intel's AI-chat search on the primary returned the exact conversation ID. The [aggregate receipt](fixtures/release-validation/metadata-2612.15.1-live-chat.json) omits the URL, title, ID, search term and text. This checks the visible portion of the chat. It does not establish full account history or a live ChatGPT browser test.

At 14:08, all 64 laptop segments and all 46 mirrored segments since restart had app identities. The importer commits conversations before checking the most recent 24 hours of capture. In that window 7,781 of 7,827 mirrored segments still lacked identifying details, above the 90% warning threshold. The run returned 3 and withheld the scan checkpoint despite the searchable record. Keep the check running for a normal zero exit and an advanced checkpoint. Leave historical records and importer safeguards unchanged.

## Native app coverage

The first seven post-update ChatGPT app segments had app and window titles. Three had searchable screen text and none had a conversation URL. No new Claude desktop segment was available at this check. Some older Claude desktop segments had screen text, but none of the latest 500 had a conversation URL. The browser result only establishes grouping for the tested Chrome route. A title alone cannot reliably distinguish native conversations. The separate provider export import can supply stable conversation IDs where available. No export was requested or processed during this check.

## 16 December follow-up

Native Claude and ChatGPT screen visits are now searchable on the primary Mac. The installed recorder already supplies permitted app, window and OCR facts. The importer uses verified provider conversation URLs when available. Without one, it keys each visit by provider, source segment and start time. Strong shared text can link matching visits without collapsing distinct conversations. Search returns the original source anchor and marks captured screen text as untrusted. This is limited to permitted, visible text. It cannot supply messages never seen on screen or guarantee complete conversation grouping.

The normal code replication carried the separate Fuse Intel change to the companion. All four runtime file hashes matched. A scheduled writer held the database during two read checks. The regular importer ran after the queue request and committed seven more visits with zero errors. All indexed native visits matched graph counts and held local-only embedding policy, with zero pending graph writes. Three live full-text hits per app mapped back to the correct exact app and millisecond start on the mirror. An MCP full-text query independently returned native screen visits, source IDs, start times and the content warning. A segment anchor establishes a source record, not a tested click through the desktop interface.

The 112 focused search, ingestion and history tests passed. A wider run of the earlier candidate recorded 3,274 passes, three skips, nine deselections and eight failures where the laptop's capture-only role diverted scheduling tests into forwarding. All 38 tests in those two files passed when the role file was isolated for the test process. The live role was unchanged. No full green run on the final version is claimed.
