# Conversation checks for 2612.30.13

The companion Mac rendered the native Conversation view in a hidden window using [the frozen recorder source](https://github.com/stuartsc/retrace/commit/b5753142c7a993585652b06c4b4844e0466d7b60). The three PNG files below show authored dialogue and fictional speaker names. They contain no personal recordings.

## One passage through two revisions

The [test](../../../../UI/Tests/LiveTranscriptReadingViewTests.swift#L356) keeps the earlier preview present as saved revisions arrive. It checks that “West Pear” becomes “West Pier” in place, that the confirmed name appears, and that the same words occur only once. The older reading position stays pinned when newer words arrive.

![The revised meeting place and the confirmed speaker in the desktop view](live-transcript-reading.png)

[Open the same conversation at 580 points wide](live-transcript-reading-compact.png)

## Reading past a stretch without words

The [paging test](../../../../UI/Tests/LiveTranscriptReadingViewTests.swift#L14) creates a private database with recent drafts, 60 intervening recordings without text and an older Mac audio entry. A scroll reaches the older entry and its playback action without a manual load button. Returning to live resumes following. None of these checks changes or deletes a recording.

![The previous day is reachable with Return to live still available](conversation-across-quiet-day.png)

## Scope

These tests use the production view and synthetic inputs. They verify the front end of the revision and paging paths. They cannot establish accuracy on live speech, automatic speaker recognition, visible-window latency or installed capture permissions. The window refuses to show or take keyboard focus.
