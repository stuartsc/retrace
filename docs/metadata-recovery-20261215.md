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

At 12:30 the [read-only mirror check](fixtures/release-validation/metadata-2612.15.1-mirror.json) found the same first post-restart segment time with app and title on both Macs. The focused terminal stayed in one segment. All 249 post-restart frames checked linked to video across three files. There were 49 new microphone recordings. At that check 8,639 of the latest 8,640 segments still lacked attribution. Real Chrome capture and a successful primary import remain pending. The app pair and running signature were checked again. The disposable build caches from this update were removed after verification, retaining the signed apps and receipts.
