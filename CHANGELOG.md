# Updates and changelog

Last updated 3 January 2027.

This file records meaningful Retrace bug fixes and improvements. Dates under **Unreleased** identify when changes were documented. **Local trial** means a specific build has been installed and launched for assessment; it remains unreleased. Dated, versioned **Released** sections are added only after a verified release.

## Unreleased · 3 January 2027

- When Audio Recordings clears a changed page, retry a busy or superseded first read at the next one-second tick. After a second failure resume the usual 15-second wait. Keep revoked words hidden and leave the reader’s position and keyboard focus alone.
- In the offscreen public replay, check the original visible ending against the separate acoustic request using the same current-permission and recording comparison as Live. Keep the independent wording, playback and unassisted quality checks.
- Report a busy reader, expired read budget, privacy check and failed verification separately from an unreadable audio file. The new categories contain no audio, text or paths and leave fallback behaviour unchanged.
- Search while a recording is being saved with 500 waiting rows and an unavailable quality worker. Test registered AAC, recovery PCM and plain AAC, with explicit holds before media registration and playback checks on both sources.
- Use the pending queue’s read connection to check saved audio before and after reading its bytes. This avoids losing fresh words when a Timeline search reaches the busy recording connection. The writer still checks permission and recording identity before publishing.
- Give missed low-energy recordings a paced turn in busy sessions and retain the exact queue position when new speech crosses the one-day mark. New speech keeps its turns and the oldest queue still advances.
- Recheck both fast and acoustic ending permissions before comparing or displaying saved recordings. Turning one source off restores both original rows without moving a pinned passage or unfolding the other track.
- The public speech check verifies the precise spelling and spacing supplied by the second recording when the first page uses a spoken amount. It continues to count every missing reference word, including in older reports.
- Keep a checked closing phrase in the conversation once, with the original wording and both playback actions. Recheck the exact recordings, the timed reading and current permissions before joining. A normal stop may finish that check. Disabling the source retires the old permission even across a failed settings write.
- Add a separate first-page transcript score at every saved stage. Compare repeated words as well as total errors, require the complete independent audio audit, and retain the original unassisted score.
- If Whisper leaves a short connecting word untimed in its unprompted quality check, Retrace can use another timed word from the same phrase. Each pass must still place the corrected word and five unchanged neighbours. Retrace leaves missing timestamps empty.
- A later pass can repair one word inside an otherwise useful Live passage. The two unprompted readings and the context check must agree on the word and its location. Unrelated words, playback links and both original recordings stay intact.
- If the Mac was closed over a weekend, a recent recording marked quiet can still get its turn. Retrace checks up to seven days back after the current speech and last day are covered. It moves past missing files a page at a time and keeps the oldest work moving.
- While both live streams are busy, one recent saved recording can keep its turn on a lightly loaded Mac. A warmed, single-threaded local preview can run beside that turn for up to 1.5 seconds. Recording, dictation and pressure limits still take priority.
- Audio preparation uses Apple Accelerate for PCM conversion and sound levels. The samples sent to Whisper and the thresholds for prioritising quiet audio stay the same.

- After two audio checks run out of time, a routine screen text request can wait through the first 30 seconds of a longer retry already in progress. Live speech, dictation, explicit requests, resource pressure and screen work already queued keep their priority.

- A quiet recording that slipped through Live can get a background check after eight first readings. Current speech and the reserved turn for older work keep priority. Cancelling a check during model start leaves the turn available.

- When a voice picks up near the end of a quiet stretch, Live keeps the start of the phrase with the next words. A momentary dip no longer cuts a rising word in two.
- When exactly the same short draft grows into a longer reading, Conversation can show the expanded phrase once. Compare earlier draft keeps the original wording available. Each recording still has its own playback. The check requires the same source samples and compatible wording.

## Unreleased · 2 January 2027

- Keep a very soft syllable just before stronger speech as context, even when it begins on the edge of a quiet window. The microphone and permitted Mac audio use the same check. A click or steady background alone does not start recognition.
- Live now allows more of the first word to arrive after a long quiet lead. A short pause leaves the timing of later phrases alone, and the first read keeps a continuous run of speech together when there is no clear break.
- A first reading that detected a faint voice but returned no words can now share a reserved retry with unfinished drafts, even during continuous recording. The retry uses the existing processing allowance. Ordinary quiet recordings stay out of this priority slot.
- On reopening a conversation, recheck a previously verified repeated ending immediately. Both recordings remain playable until their current words, audio and privacy state agree. Fresh recognition still gives way to scrolling and dictation.
- A Dashboard refresh now reaches playable speech after a run of failed recordings. Each click still tries up to three. New arrivals keep priority, and the original files stay available for another attempt.
- Keep a missed recording in line for its independent third reading even when newer speech arrives or the database is briefly busy. A changed source still invalidates the reading.
- Give Live enough of a new phrase after a pause before making a draft eligible to save. Keep the earlier soft sound on the recording clock. A short final interjection can still be read when the recording ends.
- Keep both full readings and play buttons visible while comparing a new short ending with the previous recording. Show “Checking overlap” on that ending until the audio check finishes. Only verified shared speech is displayed once.
- Restore a missing opening word only when the later readings also agree on where it and the next two words occurred. Keep the saved wording when those timings disagree.

- Keep two readings of the same short clause together when Live revises the opening as more speech arrives. The earlier draft remains available with its recording. A separate check for repeated speech in a short final recording keeps both readings visible whenever the extra audio contains a nonzero sample.

- Check the phrase as well as individual word times before restoring a missing letter at the end of a sentence. Require both full reviews to agree on every word and on where the repaired ending was spoken. Keep the original recording and its playback link.

- Keep the saved words if no complete word of a repeated line can be placed clear of the neighbouring recordings. Two windows meeting in the middle of a word no longer make it look like a new utterance.

- Recheck which recording owns a repeated line before using its word times for playback. When the next recording changes during that check, retry the saved audio without counting it as a failed transcription.

- Keep a later reading from repeating words already covered by an adjacent recording. Use the original preview’s sample ranges to check additions at each end independently, and check again when saving. Preserve both original recordings, genuine repetition and the saved wording when an addition cannot be located.

- Keep Whisper’s built-in repetition check. A setting above its maximum score forced good readings of longer speech through repeated, less predictable retries. The rule for checking faint speech is unchanged.

- Recover a newly recorded AAC file after an interrupted save. Journal its exact sample identity and digest before writing the single audio copy. Recheck the complete recording before releasing any recovered text. A failed final sync can no longer create a second copy of the words through the fallback.
- Keep verified audio remaining after a partial erasure available to local transcription. Check the current media generation again at publication, and keep the recording clock available when the Pause & review control is hidden.
- Stop a scheduled slow review from updating a transcript after its minute has expired, even if the Mac sleeps or a load check arrives late. A fresh recording can use the slot once the earlier work has stopped.

- Keep the next healthy recording moving while a missing or changed file awaits a retry, even if macOS delays processing. Repeatedly unavailable recordings wait progressively longer, up to two minutes. Restoring the exact original lets processing resume.

- In Timeline, choose **Transcribe** on a waiting recording at the playhead. Cancel it without affecting recording. Changing the selected moment or closing Timeline cancels the request. If saved words still need another pass, Timeline says so.

- Check registered audio before recognition and again when saving text. If a recording changes or restarts before registration finishes, keep it waiting for its own audio. Preserve valid recordings through clock changes.

- If the database silently skips a transcript sentence or status change, keep the original recording queued for a retry. Report a successful transcription only after every write succeeds.

- Open Audio Recordings at the selected time, including when several recordings overlap. Use **Jump to selected time** to get back after scrolling. Show a gap if the loaded recordings do not cover the selection.
- Keep the audio panel open as saved words arrive. Show the original entries while speaker details load, then update the same view. A late update cannot replace a newer explicit selection.

- Keep recording during Live speech. When a recording closes, wait up to one second for matching words. Even if speech recognition is still reading the audio, it can send a final answer over the next four seconds without another request. A newer transcript or manual edit takes precedence.
- If settled words cross a recording boundary with no reliable split, allow recovery to start immediately.
- Give a recent recording without words a brief, single-threaded turn during sustained speech when resources permit. Dictation takes priority. Return to the waiting older recording when speech pauses.
- Require the two readings to agree on where a missing word belongs in a sentence. On an untimed Live draft, unchanged grammar away from the correction can be less certain when the local words and their positions agree. Keep whole-recording playback and preserve the original wording around the change.

## Unreleased · 31 December 2026

- Give a slow local transcription check one minute to finish after two short timeouts, when the Mac has been quiet and has spare capacity on mains power. New speech and foreground work still take priority.
- Allow a confidently recovered word inside an older sentence when two readings agree exactly and only a distant, unchanged word had weaker support. Keep the draft if the added word or its neighbours are uncertain.

- When an older missed recording has no useful earlier words, check up to three later clues from the same session. Skip neighbours that share audio. Save a proposed correction only when a second read of the original without the clue independently agrees, both reads have reliable word positions and confidence, and the usual wording and privacy checks pass. This runs during standalone catch-up on mains power outside Low Power Mode.

- Compare native encoder work on identical public speech and reject a speed result when the text, word positions, confidence or input sequence changes. The comparison is headless and optional.

- When a refined sentence meets a Live excerpt, check for the same words at the same position in both originals before showing them once. Keep the two readings if the sound or timing is uncertain.
- Give the opening of a conversation a third check when a later recording contains independently confirmed words entirely outside the opening. A later hint can only support the exact wording the earlier recording produced without it. Keep the original if that check fails or access changes.
- Keep short borrowed phrases, introduced repeats and changes between “unable” and “able” out of automatic corrections.
- After a passage break, use spare capacity to show the opening words sooner. Keep one conversation and preserve the original recording and playback when speaker results arrive.
- Keep word positions we can prove if the recogniser places the last word just beyond the recording. Use the full sentence for playback when the timing is incomplete. An identical partial reading now leaves the draft available for another check.
- A public speech comparison found that reusing the first audio analysis halved encoder calls with identical output on 11 paired windows. The experiment stays off by default pending sustained performance and accuracy measurements.
- Keep a quiet ending through a brief dropout at the five-second boundary. Preserve delayed Live words on the same recording if the full reading or its quiet retry found nothing. Show repeated untimed excerpts as partial until there is evidence of more complete speech.
- Keep each new word with its continuation. Give only longer, consistently quiet previews a gentle lift when it cannot clip the audio. Compare a running repair with Live words that arrive during that repair and reject the result if an edit intervenes.
- Let very quiet speech reach Live when processing capacity is free. If the first saved reading is empty but still sounds voiced, try a gently raised copy once in the background. Keep the original audio and any words already heard.
- Keep Live moving when a newer fragment overtakes a slow preview. Preserve the opening words and the original recording. Check repeated phrases against the shared audio before hiding them.
- Look back up to a week for missed speech, including short replies, while keeping recent words and the oldest waiting audio moving. Interrupting a check before recognition starts leaves its place available. Avoid repeatedly loading a slow model during short pauses in activity.
- Show a completed comparison even when the original words win. Distinguish unchecked recordings, disputed wording and unavailable audio. Keep a failure visible until a check succeeds.
- Protect speech alongside bracketed sounds from being dismissed as noise. Check flagged drafts against the registered audio on this Mac and keep them out of companion delivery. One unavailable hint no longer prevents a different eligible recording from supplying earlier context.
- See the [transcription journal](docs/transcription-handoff-20261229.md) for replay results, packaging and the separate CPU experiment. These changes still need signed installation and observation in normal use.

## Unreleased · 30 December 2026

- Only separate a third-pass hint from a preceding repeat if the repeat ends at a sentence boundary and all of its words occur together in the recording. This protects split negatives and amounts.
- Reject audio searches and previously selected playback links when the open library has moved, even if the cached reader can still fetch the old words.
- Keep the nearest useful sentence even if the one before it repeats the current recording. When both repeat, check up to four more from the same track in the previous 30 seconds. Use one independent hint for the third pass and discard the result if that hint changed during recognition.
- Keep audio results and exact playback links available while a screen search is reading. Audio search opens its own read-only connection and checks the current privacy rules even if the screen results are older.
- Let the contextual review run on mains in Low Power Mode after five idle minutes and a macOS grant. Keep the normal rest between checks. Unplugging or live speech stops that extra work.
- Recheck the oldest recent speech after a successful review. When a delayed draft appears near the top of yesterday’s queue, give it a turn while continuing through older recordings.
- Wait for another operation to finish before registering a new recording on the shared database. Only report a save when the recording has its own row. An unrelated rollback or an ignored insert could previously leave a file without the promised transcription job.
- When a third reading has only repeated words as context, try another recording. Scheduled and manual reviews can screen up to three recordings in one turn without decoding audio for duplicate hints. The [transcription checks](docs/transcription-handoff-20261229.md) cover test recordings, search, deadlines and manual review limits.
- Let the Mac check another recent recording sooner when it is idle, plugged in and still has background time. A new recording needing text can interrupt that extra check. Slow reviews, older work and active use keep their usual breaks.
- Keep a spoken draft eligible for review when an attempted repair keeps the original wording and its detected language. Skip standalone sound labels.
- Give missed recordings from the past day a second listening and a contextual check when needed. Preserve regular turns for the oldest recordings, even while newer speech keeps arriving.
- Keep a good draft when a later reading disagrees. An omitted short reply can now appear in Conversation and search when two timed readings support it and the earlier words still match. Keep manual corrections in front.
- Check for a final voice the companion worker heard but left out of its transcript. Two short reads must agree on the wording and location before it proposes the missing reply. Retain the full-window result if an optional read fails. A later retry cannot trade the end of a conversation for extra words earlier in the file.
- Check each separated reply before carrying a suggested name or linked speaker across a pause. Short responses without enough clean audio stay unlinked. Existing saved results and the recorder’s separate choice of displayed text remain unchanged.

- Keep the current live sentence when a longer reading returns only a sound label, punctuation or a decoder error. Exclude those results from saved preview excerpts while allowing spoken corrections.
- Give very quiet speech an earlier transcription turn when a saved recording contains changing voice pitches. Keep quiet recordings available for catch-up, including after a restart.
- Give the Mac a break between costly transcription jobs for recently saved audio when the app is above its CPU budget during use. Keep recording and live words independent of the pause.

## Unreleased · 29 December 2026

- Keep valid word positions when the decoder rounds the last segment up to the next 20 ms. Require every word to end within the original recording. A word without a valid time stays in the text.
- Stop a suggested correction from borrowing the end of a phrase from the previous recording. Report corrections a review missed separately from new errors it prevented on the public speech tests.
- Give a waiting recent recording a turn after two newest selections in each review pass. Allow a delayed database read to give way to new speech. Keep one of every four eligible turns for older work.
- Keep the oldest passage in view when a window resize changes the height of long paragraphs after End. Stop the correction when the reader scrolls elsewhere. Separate earlier pending recordings from arrivals in the diagnostic comparison.

- Keep uncertain excerpts marked as drafts until the original audio supports each word's timing. Preserve manually corrected turns alongside independently matching neighbours. Reject a whole sentence attached to just the final second of its recording.
- Prevent a confident full stop or suffix from inflating Whisper's confidence in an uncertain word. Allow explicit review of older native AAC after a bounded, privacy-checked read when it has no registration. Changed or denied recordings stay unavailable.

- Check recent speech before older repairs, including recordings whose original draft survived a rejected replacement. Keep the checked outcome separate from a wording change. Reject proposed changes that lose critical wording, quantities or repetition. Context comes from verified nearby recordings on the same track.
- Give **Process now** a bounded turn on recent quality and context work before historical backfill. Report retained wording, interruptions and errors. **Live → Details** explains the current wait for local review when the scheduler has a request.
- Keep speech input in order during native start-up. Use one early preview for new speech without letting a speculative fragment become saved history. Check the graphics backend before allocating an accelerated model and measure host recovery from regular CPU samples.
- Add [repeatable operator checks](scripts/product_quality/README.md) for the running build, recording and review queues, resource pressure and replay failures. See the [verification journal](docs/transcription-handoff-20261229.md) for deployment and acceptance limits.

## Installed screen update · 29 December 2026

- Keep a video when one write around it fails. A single failed database write, or a recovery file that could not be written, deleted the whole open video and its recovery folder. A video that failed to close lost its recovery folder on the second try. A video encoder that refused a picture was kept, so nothing more of that screen reached a video until recording was restarted. The video now stays in use, or is set aside with its folder and recovered at the next launch, and recording carries on in a new one. See [the notes](docs/smaller-screenshots-20261229.md).
- Recover the good screenshots before a damaged one. A damaged compressed screenshot kept the rest of its folder from being recovered, at every launch. A full disk could also leave one folder's details empty, which stopped recovery of all of them.
- Never keep a screenshot with more dots than the screen can show. macOS draws some scaled screens larger than their panel, and those screenshots were kept at the larger size: 92 MB each on a 3840 by 2160 screen drawn at 6400 by 3600, now 33 MB. A real 5K panel keeps all its detail. Hidden windows are still blacked out first, at full size. See [the notes](docs/smaller-screenshots-20261229.md).
- Compress screenshots waiting for their video. Each one was written to the recovery file as raw pixels, about 40 MB a second during use, then deleted when the video closed. They are now stored with LZ4, which returns every pixel exactly, or raw when that saves nothing. Recovery files from earlier versions still read. Anything that can't be read is kept. A failed write no longer leaves part of a frame in the file. Ported from [the original project's change](https://github.com/haseab/retrace/pull/48). See [the notes](docs/smaller-screenshots-20261229.md), including what to do before going back to an earlier build.
- Build 2612.29.1 of `d91d6765` matched the running recorder and its signed release receipt at 20:01 Brisbane time. The full suite ran on that source on macOS 15.8.5: 2,245 tests, 2,205 passed, 35 skipped, five failed. Three audio tests and one search test also fail on earlier builds' source; the fifth races a 0.2 s limit in code this build doesn't change.

## Unreleased · 28 December 2026

- Notice when macOS limits the processor because of heat. `ProcessInfo.thermalState` still says `fair` at system level 2, so the existing heat check never applied. Reviews, repairs, old screen text and folder scans now wait for the Mac to cool. While someone is working, saved first drafts continue one thread at a time. After each one they rest for twice as long as it took, up to a minute. An interrupted one earns no rest. Recording, live words, dictation and explicit requests are not held back. Waiting work stays in its queue.
- Measure storage only when a screen shows the total, at most every 15 minutes, instead of at every launch and every 15 minutes in the background. The library held 713,398 entries on 28 December. The Refresh button still measures at once.
- Dictation interrupts a saved first draft that is using the shared speech model. The interrupted recording stays pending.
- Automatic speech work uses one Whisper thread. Whisper's helper threads do not take the caller's utility priority. On a 30-second authored clip on a busy M3 Max, four threads spent 16.6 of 22.7 processor seconds in the unclassified priority that competes with the app in front, two spent 7.1 of 14.6, and one spent none of 17.6, for the same words. One thread took 16–18 seconds for a 15-second batch, so saved first drafts fall behind during continuous speech and catch up afterwards. The recording is saved first and waits in the queue. Dictation keeps its four threads.
- Add `firstPassMetalTrialEnabled`, off by default, to prepare saved first drafts on the graphics chip with the CPU model as fallback. The same clip used 0.3–0.6 processor seconds. [An earlier comparison](docs/progressive-recall-validation.md) found small spelling differences, so CPU remains the default.
- Register global shortcuts with macOS instead of filtering every key press on the Mac. Typing no longer waits for Retrace. A listen-only tap for modifier changes exists only while a hold shortcut is down. A shortcut another app also uses is logged and shared.
- Fix a write to freed memory in the hang report. A main thread frozen for more than 50 ms answered the probe after its storage had been released. Address Sanitizer named the write before the change and passes after it. This is a likely cause of the 24 and 28 December memory-corruption crashes, not a proven one.
- Convert only the rows of the screen that changed since the last capture. Every display has its own colour profile, so each 6400x3600 frame went through a whole colour conversion. On the M1 Max that cost about 300 ms of processor time. It now costs 8 ms when nothing changed, 48 ms when a tenth of the rows changed and the same as before when everything did. The stored bytes are identical, checked on generated images in sRGB, Display P3, Adobe RGB and four real display profiles. Retrace keeps one extra copy of the last screen in memory while recording, 88 MB at that size.
- Limit frames waiting in memory to the newest two captures and the newest eight for the writer. A 6400x3600 frame is 92 MB and the queues had no limit, so a stalled encoder could fill memory. Each skipped frame leaves a warning in the log.
- Measure the encoder's five-second limit in real time. It counted 5,000 one-millisecond sleeps, which take far longer on a stalled Mac: in a test, a 0.3-second limit took 51 seconds. After a timeout the finished video is kept and the next frame starts a new one. Before, every later frame at that screen size failed until restart. The frame that timed out is not kept.
- Read several old frames in one quiet turn, for up to ten seconds, while nobody is using the Mac. The turn was given back after every frame and then waited behind saved speech, so about 230 were read an hour and the queue reached 25,928. Live speech, someone's return or a request ends the turn.
- Build 2612.28.3 of `5b5e89fc` is signed and staged. It is not installed. The full suite ran on that source on macOS 15.8.5: 2,202 tests, 2,160 passed, 35 skipped, seven failed. Three audio tests and two scrolling tests fail the same way on the installed build's source. Two search tests race a 350 ms wait and fail as often there.
- Build 2612.28.2 of `b0406de8` was signed and staged but never installed. Do not install it. Its frame queues had no limit.
- Build 2612.28.1 of `fd99e371` was signed and staged but never installed. Do not install it. It ran timed captures and frame comparison at utility priority. On a stalled Mac that could refuse captures without a warning, and let 92 MB frames queue without a limit. Both now run at their earlier priority.
- Known, not fixed in this work: only tests call the signal for original recordings filling the disk (`setOriginalSpoolPressure`). A shortcut macOS refuses is logged but not shown. A dictation hold stays open if shortcuts change during it, or if the Mac sleeps or switches user; this one is also in the installed build. If saving a frame's record fails, the next frame removes that video and its raw copy, losing the few frames already in it; this is also in the installed build.

## Unreleased · 23 December 2026

- Resume Live from fresh audio after a single invalid input. Keep a delay for repeated failures.
- Limit saved first-pass work to one Whisper thread while over the active CPU budget. Live retains its existing allowance.

## Local trial · 23 December 2026 · 2612.23.3

- Keep pre-transcription checks on dedicated readers and revalidate changes at publication. Report retained wording separately from skipped work.
- Give live speech room for short input bursts. A real gap still invalidates the preview.
- Open finalised native screen videos at their recorded path for OCR. Check the file identity before and after decoding and discard stale cached decoders.

## Local trial · 23 December 2026 · 2612.23.2

- Apple Speech pulls preview audio in sample order without a second, smaller input queue. Gaps still interrupt recognition.
- First-pass selection and backlog counts use a separate reader. A transient read failure gets a shorter, interruptible retry. The writer checks the selected recording before transcription.
- A slow optional lookup can no longer discard a completed page of third-pass work. [Follow-up checks](docs/transcription-handoff-20261223.md)

## Local trial · 23 December 2026 · 2612.23.1

- Recent speech can get another check while older recordings keep moving. A difficult recording no longer blocks the next eligible repair. Older reviews remain eligible beyond seven days.
- When a second pass disagrees and the draft is safer, a third pass can check it with nearby speech. A rejected change keeps the original searchable words.
- Background review selects work through a separate read-only connection. The original writer still checks privacy and the current transcript before publishing. [Checks and limits](docs/transcription-handoff-20261223.md)

## Local trial · 22 December 2026 · 2612.22.2

- A recording waiting for its first transcription gives an automatic review up to 15 seconds from the start of that review. More arrivals cannot reset the clock. Live speech still takes priority.
- The review already running when the Mac reaches five minutes idle can finish its short turn. New idle work still requires a macOS grant.
- When the database is busy, the later passes can defer a read safely. The app records when it asked a review to stop and when the next job could take its place. These diagnostics contain no spoken words.
- The signed update restarted on the recording laptop at 17:13 Brisbane time. There was a 5.246-second microphone gap. New recordings decoded and saved words were searchable. [Capture checks and limitations](docs/transcription-handoff-20261222.md) are recorded separately from recognition accuracy.

## Local trial · 22 December 2026 · 2612.22.1

- Jumping down through a long conversation can load the next page even when macOS revises the height of earlier paragraphs. End follows the revised height so the final words stay reachable.
- Later transcription passes can continue through long stretches of quiet recordings without restarting the same search. A contextual check now waits for relevant words from the same audio source.
- During an idle period, a waiting repair can take a turn after three recent recordings. New speech still gets priority and the next overdue recording keeps its place.
- The recogniser gets less repeated text from overlapping recordings. Review keeps deliberate repetitions, protects names and negations, and can complete short drafts when the individual words have strong support.
- Previously reviewed wording in the existing seven-day automatic review window can be checked again under these rules. Original recordings, manual edits and privacy settings are unchanged.

Installed on the recording laptop with a verified rollback copy. The microphone restart gap was 6.76 seconds. The [transcript checks and recovery instructions](docs/transcription-handoff-20261222.md#installed-trial--2612221) distinguish the replay results from progress measured in the running app.

## Local trial · 21 December 2026 · 2612.21.2

A longer microphone preview or a later review could discard clear words. Each handoff now measures how much earlier wording survives. It keeps the saved draft when a rewrite drops words, changes protected details or lacks strong support for a correction. The reader reports changes to the same visible paragraph using counts only. Completed reviews that keep the original wording move out of the queue without changing the recording or its search status.

Installed on the recording laptop. The [quality checks and recovery instructions](docs/transcript-review-20261221.md#checking-the-words-at-each-pass) cover a local replay, the remaining recognition error, the limits of model confidence and the 8.709-second restart gap.

## Local trial · 21 December 2026 · 2612.21.1

The recording laptop now gives saved speech a chance to finish review when a new file arrives. Live speech still takes priority. Interrupted reviews retain their saved words and give another recording a turn before retrying. The larger speech model can stay available for 90 seconds between uses. The [illustrated guide](docs/retrace-transcription.pdf) explains the checks. The [installation record](docs/transcript-review-20261221.md) covers the 8.071-second microphone restart gap, playback verification and limits.

## Earlier local trial · 16 December 2026 · 2612.16.1

The recording laptop now skips a redundant screen comparison and its per-frame logging. Both screen video writers request hardware HEVC encoding with software fallback. The threshold for saving a screen change and the small-edit check are unchanged. New microphone and screen files decoded successfully after the restart. The [installation record](docs/native-storage-20261216.md#installed-local-trial-2612161) covers the 14.120-second microphone gap, retained rollback and outstanding performance measurements.

## Earlier local trial · 15 December 2026 · 2612.15.1

The recording laptop now keeps permitted app and window details when the system menu bar or cursor is visible. Chrome can supply a recent address for the same window visit, including the conversation ID for approved Claude and ChatGPT links. Other opaque paths remain scrubbed. The update retains the [Conversation scrolling repair](docs/conversation-freeze-20261215.md).

New video, microphone recordings, app names and window titles were verified after installation. Fuse Intel search on the primary Mac returned a real Claude conversation opened in Chrome. The [metadata recovery record](docs/metadata-recovery-20261215.md) explains the outstanding 24-hour health warning and the limits of identifying conversations in native Mac apps.

## Earlier local trial · 10 December 2026 · 2612.10.2

Conversation now checks the five seconds shared by neighbouring recordings before combining matching words. It checks the audio unique to each recording for genuine repetitions and keeps both readings when the words are uncertain. Each original recording still opens. Replaying the reported history removed five duplicated passages, including the 16-word and 13-word examples. One passage with a conflicting number kept both readings. The signed update is running on the recording laptop. [Audio verification](docs/live-speech-coverage.md) · [Installation and recording checks](docs/local-live-reader-update.md)

## Earlier local trial · 10 December 2026 · 2612.10.1

Live now asks an older transcription to yield as soon as it detects speech. A brief load spike keeps recognised words linked to their recording and preserves the last 400 ms of permitted audio for recovery. On the same busy-transcription test, the microphone's first correct word reached Live in 1.31 seconds, down from 2.40 seconds. The signed update is running on the recording laptop. Microphone capture resumed after a 5.254-second restart gap. [Investigation and replay](docs/live-speech-coverage.md) · [Installation checks](docs/local-live-reader-update.md)

## Earlier local trial · 9 December 2026 · 2612.9.1

Repaired missing words in Live and saved microphone transcripts. The fast recogniser now uses up to five seconds of surrounding speech as it revises a passage. The recording writer saves each recognised passage, including speech separated by a pause. Replaying the reported 65 seconds through the reader recovered 46 of 49 reference words in order and displayed the whole final phrase once. The signed app is installed on the recording laptop. Microphone capture resumed after a 6.57-second restart gap. [Incident and replay](docs/live-speech-coverage.md) · [Installation checks](docs/local-live-reader-update.md)

## Earlier local trial · 8 December 2026 · 2612.8.2

Fixed a Live reader regression that displayed the same speech from overlapping recordings in separate paragraphs. Five speech entries in the reported example now read as two passages. Each original still opens, including the later recording that caught a different final word. The laptop also gives fresh speech priority over saved transcription and uses the bundled fast model for local preview when Apple streaming is unavailable. The signed app is installed. Microphone capture resumed after a 5.843-second restart gap. [Overlap investigation](docs/live-transcript-overlap.md) · [Installation checks](docs/local-live-reader-update.md)

## Earlier local trial · 8 December 2026 · 2612.8.1

Fixed a fault that discarded an entire transcript when the speaker model placed a turn beyond the end of a short recording. Installed the signed fix on the recording laptop and its companion worker. Both the previously rejected 10.73-second recording and a full 15-second window returned all 32 expected timed words through the running companion service. The laptop resumed microphone capture after a 5.96-second gap during this restart. [Installation and recordings](docs/local-live-reader-update.md) · [Companion results](docs/fixtures/release-validation/companion-install-2612.8.1.json)

## Earlier local trial · 8 December 2026 · 2612.7.3

Installed the signed conversation reader on the recording laptop and activated the matching worker on the companion Mac. The laptop resumed recording after 5.09 seconds of missing microphone coverage. The companion preserved its eight acknowledged jobs and returned timed words for an authored recording over the private connection. [Deployment and recording checks](docs/local-live-reader-update.md)

## Unreleased

### 2026-12-07 — One conversation in Live

Signed local candidate `2612.7.3` completed separate debug and optimised builds. The Swift suite reported 2,012 tests, 28 skipped and zero failures. The rehearsal installed and rolled back the signed app on private test history. Stuart's laptop was still running `2611.13.2`. [Build and test record](docs/fixtures/release-validation/integrated-validation-2612.7.3.json) · [Installation rehearsal](docs/fixtures/release-validation/integrated-live-2612.7.3-rehearsal.json)

- Read a single transcript. Words and speaker labels update in their paragraph when Retrace can match them to the same audio. Scroll back to read and use Return to live for new speech.
- Find a phrase, mark a moment or play a passage from the reader. Open Details for recordings awaiting words, exact screen links and transcription progress. [Live conversation journal](docs/live-conversation-delivery.md)
- Keep recognised words when there is too little clean audio to identify a speaker. In a held-out test, the earlier worker rejected nine of 29 recordings on each of three audio routes. The corrected worker processed all 29 on every route. Narrowband calls still need speaker confirmation. [Speaker evaluation](scripts/speech_accuracy/public_speaker_check.md)
- Recheck uncertain words using the original audio. Fresh speech has priority over older repairs. A correction keeps its place in the conversation, its search result and its playback link. [How recordings become searchable](docs/live-conversation-delivery.md#how-a-recording-becomes-searchable)
- Recover consecutive five-minute erasures after an interruption, including when the first request has already replaced part of a recording. Two process-restart tests kept exactly the audio outside the requested intervals. [Privacy and playback verification](docs/audio-wording-and-blank-storage.md)

### 2026-12-07 — Following the conversation in Live

- Group consecutive recordings waiting for words into an expandable line. Quiet stretches have their own **Likely silence** line. Open either to play a particular recording or see its screens.
- Jump to the latest saved words by recording time. The link identifies a draft, refined passage or reviewed passage. Preparation details show the latest refined words and the outstanding queue. When a page contains only waiting audio, an explicit action checks further back.
- Repair the all-history date range used by Live and saved speaker search. Retained speaker turns can be read while the companion is disconnected. [Delivery journal](docs/live-conversation-delivery.md)

### 2026-12-06 — Live conversation on both audio tracks

- Add an independent Audio setting to save local preview excerpts for Timeline and MCP search while the original recording waits for its full transcription. Search marks the excerpt as provisional and links it to its recording.
- Keep late words with their first matching recording across overlapping files. Playback, Reveal in Finder and the full transcription pass verify the original recording. An unavailable file keeps its draft while other recordings can progress.
- Keep the full transcript searchable when a recogniser places a word outside the recording or gives it no duration. Playback then opens the original recording. Later passes preserve the microphone or Mac-audio source recorded at capture.
- Keep local draft words available on each permitted track when Apple speech files or a second stream are unavailable. The two tracks take turns on one local model. Microphone recordings, Mac recordings and later quality transcription retain independent paths.
- Avoid compiling Metal shaders when CPU Whisper enumerates devices. A GPU recogniser loads its shader library on first use.
- Add a movable captions panel to Live with the same provisional words as the dashboard. Retrace registers the panel for capture exclusion before drawing text.
- Add an opt-in Metal trial to Audio settings. Choose an existing local model for draft words and see which model actually returned text. Changing it restarts the affected local previews. Recording, dictation and quality work keep their own settings.
- Exercise both tracks against 500 waiting recordings and a failed quality worker in a signed background replay. [Delivery journal and measurements](docs/live-conversation-delivery.md)

### 2026-12-06 — Speech and speaker accuracy checks

- Score the quality worker against independently labelled recordings by source and physical audio route. The evaluator reports missed openings, critical terms, speaker suggestions, abstentions and false names on unknown voices. [Scoring definitions](scripts/speech_accuracy/README.md)

### 2026-12-06 — Private audio erasure checks

- Clarify which screen entries the recent-history control in Privacy settings removes from Timeline. The confirmation explains that Retrace keeps audio, transcripts and original video files.
- Verify removal of deleted and superseded words from an encrypted recording index, including its physical database pages. The test keeps a neighbouring transcript readable and checks that a busy reader leaves cleanup pending. Historical recordings require a separate audit and approval.

### 2026-12-03 — Live audio and searchable drafts

- Feed permitted Mac audio and microphone audio into the Live conversation, show recording and text preparation separately, and time the path to visible words. Saved drafts stay searchable while the quality worker is offline.
- Keep exact playback tied to the original track and prefer the latest saved quality revision. The quality worker checks its runtime before taking jobs and preserves anonymous voices across clean turns.
- Verify the clean debug suite, optimised build and signing. First words on the current Mac-audio fallback exceeded the two-second target. The installed build is 2611.13.2. [Delivery journal and measurements](docs/live-conversation-delivery.md)

### 2026-11-13 — New-audio storage integration candidate (not installed)

- Bring the validated V23 AAC padding compactor into the native-text branch. One immutable App policy enables lossless padding removal for new production audio and preserves normal output in private test containers.
- The single `audioContainerPaddingCompactionDisabled` preference disables compaction for all writers created after restart, including refinement/backfill and model-upgrade paths. Writer library defaults and both native-transcription gates remain off; existing media is untouched.
- Add private AAC policy/rollback tests and a native-text persistence check against the final compacted digest and byte count. Integrated Swift validation is queued; see [the delivery journal](docs/audio-delivery-integration-20261113.md).

### 2026-11-13 — Phased native text candidate (not installed, independently off)

- Add exact microphone reuse from native streaming results into the durable searchable first-pass row, retaining quiet-time CPU correction. Explicit ordered finalization, complete sample coverage, unchanged AAC digest and native decoded frame count are required; missing coverage retains CPU fallback.
- Keep recording independent of finalization waits, bound ephemeral proof metadata, and join native shutdown when microphone packets stop while screen recording continues.
- Fix terminal native coverage being published on result-stream end before analyzer success was known. Controlled lifecycle/private AAC/SQLite tests and an explicit framework continuous-coverage gate are added; assets, accuracy, latency and energy acceptance remain open. See [the candidate journal](docs/phased-native-first-pass-20261113.md).

### 2026-11-13 — Responsiveness repair candidate (not installed)

- Ordinary Timeline opening fetches the current saved head; wake and visible updates follow Now without replacing deliberate historical selections. Opening no longer takes another screenshot for OCR.
- Pending audio retains bounded first-pass eligibility after two minutes. Fresh text updates wake Live immediately; historical repair stays separate. Quiet/overdue work is paced during interaction and gets bounded catch-up sessions while idle.
- Add a separately selectable native microphone draft preview with bounded sample-timed replacement, clear fallback and joined shutdown. CPU first-pass persistence remains canonical; native latency/quality and system drafts are not accepted.
- Separate HEVC hardware availability from actual-use claims. Add a noninteractive low-concurrency validation command which clears visible/input flags and keeps live logging disabled.
- Source, validation and remaining delivery gates are recorded in [the repair journal](docs/repair-20261113-journal.md). No storage format or live history changes in this repair.

### 2026-10-22 — Restore transcript scrolling (source candidate)

- Restore newest-first Live transcripts and automatic older-history loading as the user scrolls down, including across days and beyond the former 500-record stop. Remove manual transcript pages; date filters apply only to explicit search. Preserve pinned reading, saved pending recordings, speaker labels and exact playback. Validation and installed status are tracked in [the Live ledger](docs/live-context-markers-plan.md).

### 2026-10-22 — Bounded older-audio reads local trial 2610.22.5

- Replace the historical tail scan with at most 512 raw candidates per read under the existing 250 ms budget and V23 index. Preserve long-overlap matches, continuation from the last inspected candidate and progress through empty accepted pages; disclose unchecked coverage separately from known matching results. No index/schema migration is introduced.
- Coalesce Live head/older reads and carry bounded continuation/coverage through Search, Copy context, MCP and companion readers. Generic/security review, full54 (**1,699 tests, 20 explicit skips, zero failures**), a fresh optimized build, responsive54 and pending54b passed. The latter used the unchanged binary with settled observations; original pending54's wide-sequence failure remains retained with unresolved attribution.
- Signed **2610.22.5** installed at **06:09:48 Brisbane** and launched at **06:09:51**, preserving V23. Final metadata at **06:14:11**, process age **4:20**, verifies advancing frame/audio records; this is bounded runtime evidence. Actual Load older increased **100→178** recordings without timeout, retaining the reading anchor and explicit incomplete coverage. A later unchanged page did not establish cursor progress. Pending-keyboard, Return, resize/tab privacy and pinned-arrival checks passed within scope; Live was left Following live.
- The previous .4 and recovery .19.6 bundles are retained. The saved-audio wall-clock restart gap was **17.372 seconds**, not exact acoustic coverage. Voice markers/MCP remain off and companion unconfigured; physical/performance/context-quality and broader acceptance remain open in the [delivery ledger](docs/live-context-markers-plan.md).

### 2026-10-22 — Audio reader and responsive Live local trial 2610.22.4

- Keep one App-owned read-only audio reader with coalesced opening and joined close so pagination retains its owner/cursor identity. Retry typed busy failures at most three times with 50/150 ms delays; failure diagnostics remain content-free.
- Make pending recording text selectable for native keyboard focus and preserve the same transcript across wide/narrow resizing and compact tabs. Responsive53 and pending53 passed actual native checks at both widths, including retained scroll identity/position, hidden-tab input, Return to live and exact preservation of 101 canonical recordings.
- Full53 passed **1,693 tests, 20 explicit skips, zero failures** after clean compilation; a separate fresh optimized build passed. Signed **2610.22.4** installed at **05:37:10 Brisbane** and launched at **05:37:13**, with V23 and new frame/audio advancement verified. The previous .3 bundle is retained and the restart gap disclosed. Pending52's eligibility-count fixture failure remains retained; the final oracle checks canonical rows directly without renaming copied AAC paths.
- Actual installed pending-text Page Up and resize/tab retention/privacy checks pass. **Load older failed twice with `budgetExceeded`** in the installed library, so audio paging remains unaccepted despite passing fixtures. The reviewed source54 bounded-read repair above is undergoing clean validation and is not installed. See the [delivery ledger](docs/live-context-markers-plan.md).

### 2026-10-22 — Live workspace local trial 2610.22.3

- Keep Live mounted across Settings, independently load screen/transcript evidence and revalidate retained material before showing it. Render up to 50 transcript rows with 10-row overlap; Earlier/Later preserves access to the canonical loaded history.
- Full47 passed **1,683 tests, 18 explicit skips, zero failures** after clean compilation; a separate clean optimized build passed. Native47 passed actual wide/narrow reading and Settings checks, with four external accessibility privacy checks. A separate maximum fixture reached all 1,064 authored items in both directions; measured layout cost improved, but long-run paging memory remains open.
- Signed **2610.22.3** installed at **04:44:56 Brisbane** and launched at **04:45:06**. V23 and new frame/audio advancement were verified after five minutes. The previous .2 and recovery .19.6 bundles are retained; installation caused a disclosed recording restart gap.
- Installed checks found pending-only Page Up failure and an intermittent recovering audio-list error. The **2610.22.4** source repairs above have focused/native responsive evidence, with final builds and installation pending. Complete installed workspace/MCP acceptance, physical speech timing and matched performance remain open. See the [delivery ledger](docs/live-context-markers-plan.md).

### 2026-10-22 — Governor monitor timer mitigation (included in local trial 2610.22.3)

- Replace only the governor monitor's one-second task sleep with `BackgroundProcessingMonitorDelay` in the existing `App/BackgroundProcessingGovernor.swift`. The one-shot native timer joins its event/cancel handlers and serial finalizer before returning; the next timer waits for the resource refresh to finish. Its dispatch clock excludes system sleep, so wake can retain up to the remaining one-second delay.
- Add six actual native timer regressions in `BackgroundProcessingMonitorDelayTests` and two held-resource-read governor tests covering refresh/rearm ordering and concurrent close/reopen fences. `BackgroundProcessingGovernorTests` also contains an opt-in 90-second native observation and joined-restart check.
- The reviewed mitigation passed clean full32 and full47 validation and the optimized governor32 90-second soak plus joined close/reopen (**94.524 seconds**). It is included in installed **2610.22.3**. Signed **2610.22.1** had reproduced the Swift sleep assertion and was rolled back to .19.6 before later trials; that failure history remains retained. The mitigation is not a demonstrated root-cause fix or broad stability/performance acceptance; see the [implementation and validation ledger](docs/live-context-markers-plan.md).

### 2026-10-22 — Initial Live following and native validation (included in local trial 2610.22.3)

- Address the populated Live transcript opening at its oldest row while labelled Following live. The follow-up establishes initial following after native layout and cancels pending movement when reading begins. Native47 checks pass at wide and narrow sizes, asserting the newest end before keyboard/wheel reading, a fresh arrival while pinned, and Return to live. The current implementation is included in full47 and installed **2610.22.3**; the pending-only keyboard issue above remains open.
- Signed candidate **2610.22.1** crashed during its first minute of installed use and was rolled back to **2610.19.6**. That historical failure is superseded as installed state by **2610.22.3**, while its crash cause and complete installed Live acceptance remain open. Private native settings and transport fixtures provide scoped evidence only; see the [implementation and validation ledger](docs/live-context-markers-plan.md).

### 2026-10-21 — Live context, spoken markers and private command access (source candidate)

- Replace Operating Brief with a resizable transcript and screen workspace, selected-range search, explicit coverage, manual markers and a reviewed Copy context selection. Voice-marker settings use literal microphone phrases and typed timeline actions; recording remains independent of recognition availability.
- Store marker anchors, recognition revisions, context proposals and manual corrections in a separate context database compatible with the V23 recording library. Provisional acknowledgement follows a durable write, exact AAC playback suppresses self-triggering, and automatic proposals preserve manual or pinned context. Superseded proposals retain their original evidence and can request fresh analysis after restart.
- Add durable private companion transport and locally retained speaker results, plus a default-disabled native command endpoint with client grants, revision checks, request receipts and confirmed destructive previews. Derived context requires current source validation and an evidence grant. Outlook's separate services remain intact.
- Expose content-free processing backlog and scheduler status through the same App owners, including CPU freshness and unavailable counts. Status reads do not activate optional models, companion transport or a storage scan.
- The implementation is included in signed local trial **2610.22.3** in the isolated recovery-based worktree. Native authored speech has exercised the streaming recognizer and exact audio mapping. Clean full47/optimized builds, signed installation and scoped native checks are recorded separately from complete acceptance; the failed .1 trial and rollback remain documented above. Physical microphone latency, matched CPU cost and complete installed UI/MCP acceptance remain open. See the [implementation and validation ledger](docs/live-context-markers-plan.md).

### 2026-10-20 — Periodic capture during menu tracking local trial 2610.19.6

- Keep the existing screen-capture timer running in AppKit's common run-loop modes. Both initial scheduling and window-change rescheduling use one helper; capture cadence, privacy checks and timer invalidation remain in their existing owners.
- A native run-loop regression first reproduced zero periodic ticks during event tracking, then passed after the correction. All **179 Capture tests pass, with two intentional skips and zero failures**. Independent source review is clear. No actor/protocol layout changed; the preceding 1,302-test combined suite remains a separate checkpoint. A separate clean optimized build passed in **289.02 seconds**. Signed build 2610.19.6/source `63ddce2` was installed and reopened on 20 October at 11:37:01 Brisbane; installed native tracking-mode acceptance remains open.
- Installed hashes/signature, V23, nine checked preferences and the retained .5 app pass verification. New screenshots, decodable microphone AAC, OCR and a new transcript are observed. The audio restart gap is **12.123 seconds**; the **1,752.241-second** separation between saved screenshots began before installation. Five complete CPU minutes average **20.68% of one core**, with a **205.55%** sample peak. Text lag and matched performance remain open; this is a short observation, not sustained acceptance. See the [recovery ledger](docs/recovery-20261019.md).

### 2026-10-19 — Timeline images and capture availability local trial 2610.19.5

- Display saved originals in ordinary Timeline while their video is unfinished, then use the exact finalized frame reader. Pending OCR no longer hides captures from filtered history; hidden-segment and privacy checks remain active.
- Preserve source, capture time and source proof through list queries and status refresh. Search handoffs retain their immutable reference, including when the surrounding history read is cancelled. The canvas no longer chooses a separate video/file-size path over verified pixels.
- Own and cancel one foreground image read at a time. Reopening a retained window, paging and window trimming resume the correct selected image. Failed live capture restores history; an older initial query cannot overwrite a newly accepted filter.
- Keep optional AX document enrichment outside screenshot admission. App/window/title attribution and all existing capture/privacy guards remain; document/pane/URL fields are absent rather than borrowed from a later observation. The separate activity observer keeps its source-bound enrichment. This corrects a path that repeatedly discarded captures while slow optional metadata was being read.
- Real private SQLite, original-frame journals, HEVC decoding and native AppKit hosting cover Timeline recovery. The clean debug suite passed **1,300 tests, nine intentional skips and zero failures** before the minimal capture follow-up; its **70 focused capture/privacy tests** also pass. The final combined debug suite passed **1,302 tests, nine intentional skips and zero failures**, and the separate clean optimized build passed in **321.61 seconds**. Signed build 2610.19.5/source `ce70ece` reopened at 16:29:59 Brisbane. V23 and nine checked preferences are preserved; new audio/screenshots are saved. Audio/screenshot restart gaps were 37.737/47.362 seconds. Rendered Timeline acceptance awaits the user because computer control is unavailable. A further menu-tracking timer pause and sustained capture/performance acceptance are tracked in the [recovery ledger](docs/recovery-20261019.md).

### 2026-10-19 — Capture display and observer local trial 2610.19.4

- Use the same checked visible-window geometry for display routing, capture attribution and document revalidation. Missing AX permission no longer forces a permitted secondary window onto the main display; invalid and transparent helper windows cannot choose its screen.
- Initialize display monitoring with the capture source actually opened, subscribe before reconciliation, and revoke delayed callbacks on Stop. Native observer ownership keeps callback context alive through removal and prevents a delayed install from surviving shutdown.
- Report fixed capture rejection reasons with bounded counters and a coalesced asynchronous log writer. Preserve exact identity, exclusions, inventory and notification checks; cancellation during metadata now stops before reading pixels.
- All 57 focused tests, a clean debug suite of **1,274 tests, nine intentional skips and zero failures**, and a separate clean optimized build pass. Signed build 2610.19.4/source `8f671b9` reopened at 14:32 Brisbane. V23 and nine checked preferences are unchanged; new audio and screenshots are saved. A transient audio-sync handle interrupted the installer before swap; the verified resume retained the original writer checks. Saved-audio/screenshot gaps were 305.409/319.663 seconds. Sustained capture and performance acceptance remain open in the [recovery ledger](docs/recovery-20261019.md).
- Subsequent checks found screenshots stopped advancing after 15:15 while audio continued. Forty-seven diagnostic intervals contained 999 rejected capture attempts and zero accepted attempts; the initial successful interval is not sustained acceptance. The following source candidate removes optional document enrichment from the capture bracket without weakening its guards.

### 2026-10-19 — Speech-priority local trial 2610.19.3

- Save low-energy classification alongside the pending audio row so likely speech gets the bounded fresh lane first. Quiet recordings remain eligible for historical and manual processing, with their original AAC preserved.
- Limit a fresh first pass to one native inference. Uncertain text survives in a durable repair row; enhancement waits for a separate ambient permit, resumes across restart and ranks against the original candidate. Empty or worse repair output cannot erase that text or repeat the raw attempt.
- Fence completion against a changed retained candidate and keep cancellation transactional. Content-free daily counters distinguish saved low-energy/unclassified recordings, queued repair and committed repair completion.
- All 68 focused checks, a clean debug suite of **1,261 tests, nine intentional skips and zero failures**, and an independent clean optimized build pass. Signed build 2610.19.3/source `ae20860` reopened at 13:27:57 Brisbane; V23 and checked preferences are unchanged. New audio scheduling hints and an exact screenshot render are verified. The saved-audio restart gap was 159.917 seconds. A two-minute unmatched observation averaged 23.57% of one core with 450.7 MiB peak RSS; audio/OCR were still waiting. Spoken accuracy, latency and matched performance remain open. The longer screenshot gap began before installation and remains under investigation in the [recovery ledger](docs/recovery-20261019.md).

### 2026-10-19 — Recovery follow-up local trial 2610.19.2

- Allow the read-only private-primary brief connection through exact IP ATS exceptions. A native packaged URLSession probe reproduced macOS error -1022 with the old plist and returned HTTP 200 with the corrected plist. Public HTTP remains restricted.
- Dashboard storage now uses the same 15-minute categorized report as Settings, includes audio and related copies, and labels unknown/partial/stale measurements. Remove repeated `du` scans and the misleading screen-only monthly extrapolation.
- Recover automatic admission after CPU stays below the 20% target for fifteen continuous seconds. The old below-15% release rule could leave fresh text waiting indefinitely when capture alone used 15–20%. Sustained load above 20% remains deferred; this does not establish transcript latency acceptance.
- All 119 focused tests pass, including a live primary BFF wire-contract read. Optimized compilation passes; signed build 2610.19.2/source `4042aac` was reopened at 12:24:38 Brisbane. Brief, Signals and Ahead populate, with the upstream service's degraded status retained. Dashboard shows the complete periodic accounting, including audio and rollback copies.
- V23 and checked preferences are unchanged. The normal Quit/install gap was 203.694 seconds between saved audio ranges and 216.964 seconds between screenshots. A two-minute unmatched observation averaged 24.13% of one core with 1,173.3 MiB peak RSS and one automatic probable-silence completion. New audio and OCR still outpaced processing; spoken-text freshness and matched CPU acceptance remain open.

### 2026-10-19 — Recovery local trial 2610.19.1: fresh audio, shared CPU control, search and useful Live context

- New audio has a bounded chronological first-pass lane during active use, with one Whisper thread in Low Power Mode or two otherwise. Historical repair continues to wait for quiet time. Cancellation retains durable pending work; native execution remains single-flight.
- Fixed native Whisper CPU cancellation reaching the scheduled encoder/decoder graphs, including language detection. The explicit small-model regression improved from a 12.233-second join to 0.008/0.062 seconds, with successful reuse and unchanged authored transcription. This is a measured fixture result, not a worst-case guarantee for all models/backends.
- OCR joins the same governor before claiming a frame. One stable OCR worker survives power-setting changes; cancelled work returns to its durable queue. Recording and foreground requests retain priority. An admitted fresh job may finish its own CPU burst, while subsequent admissions still obey measured resource limits.
- System Monitor describes the shared audio/OCR budget and no longer recommends increasing OCR priority for deferred history. The process table waits for sampled hardware information before displaying its capacity label.
- Opening System Monitor no longer decodes and compacts an entire process diagnostic log. Reads and retained samples are bounded, cancelled partial aggregates are retried, and sampling never rewrites history automatically. The legacy table is labelled as recent samples rather than a complete 12-hour history.
- Timeline's query also searches native transcript text and captured window titles. Exact transcript selections are revalidated and open the matching audio panel. Unsupported screen-only audio filters and bounded result truncation are explicit.
- Audio batch end times include the last PCM packet, and shutdown no longer writes an overlap-only duplicate tail. The existing overlapping storage format remains readable and unchanged.
- Live uses the configured private FuseIntel service and an origin-bound last-good cache with visible age. Recent work is limited to the last ten minutes and no longer describes the interval between sparse screenshots as time spent working.
- Storage settings show periodic categorized logical/allocated totals and volume free space. Scans are bounded, run off main, coalesce manual refreshes, and distinguish incomplete checks from zero usage.
- Clean debug validation passes **1,249 tests with nine intentional skips and zero failures**, and the separate clean optimized build passes with 366 unchanged product inputs. The explicit spare-Mac worker candidate uses pinned offline MLX/pyannote models and read-only Outlook voice matching; its authored native test passes. Automatic speaker naming, App transport/import, provisional streaming and semantic search integration remain separate work.
- Build 2610.19.1, source `42404ee`, was installed and reopened at 12:05 Brisbane. V23 and checked preferences remain unchanged; new screens and audio are durable. The normal Quit/install gap was 527.043 seconds between saved audio ranges and 535.573 seconds between screenshots. A two-minute unmatched observation averaged 20.53% of one core with 541.8 MiB peak RSS. These are scoped observations, not matched performance or fresh-transcript acceptance. Source verification, installation and remaining checks are tracked in the [recovery ledger](docs/recovery-20261019.md).

### 2026-10-06 — Follow the selected microphone (local trial 2610.6.2 installed 7 October)

- Live checks found a stale built-in microphone session delivering digital silence after a wake/device change while macOS had the Studio Display microphone selected. Normal pause/resume restored the intended input; locally recognized spoken-test words verify this runtime recovery, with an 8.641-second recording gap disclosed.
- A narrow source repair observes default-input/device changes, preserves the public audio stream and joins native callback teardown. Unrelated device changes leave a healthy input alone; a later pause prevents queued restarts from reviving recording. It changes neither the system input preference nor microphone permissions.
- All **38 focused tests** pass after a clean actor/protocol rebuild and again after a local native ownership correction. Source review is clear and the separate clean optimized build passes with all **379 product inputs unchanged**. Build **2610.6.2**, source `0dbdbe3`, was installed through the user's normal Terminal on 7 October. Native input startup and two new AAC signal checks pass; V23 and checked settings remain unchanged. The normal quit/reopen gap was **94.568 seconds**. Physical switching, sleep/wake, new spoken-phrase accuracy and new-build rendered UI acceptance remain separate in the [microphone input ledger](docs/microphone-input-repair.md).

### 2026-10-06 — Recent audio transcription queue repair (local trial 2610.6.1)

- Live diagnosis confirmed new microphone recordings were durable but still pending while admitted transcription processed September audio. Build **2610.6.1** now includes the 3 October saved-audio display repair and recent-first queue ordering.
- The narrow candidate prefers the newest pending recording from the last 24 hours for up to three admitted attempts, then attempts the oldest pending/repair recording. Cancellation and failure consume a turn so a broken older recording cannot monopolize subsequent admissions. The existing CPU governor, recording persistence and manual backfill remain unchanged.
- Clean focused debug validation passes **152 tests with one intentional skip**; a final **22-test** selection passes both added timing/shutdown regressions. The separate clean optimized build passes, and independent reviews are clear. Native installation preserves V23 and checked settings. Fresh saved audio is visible and plays in Live and Timeline; a brief native processing check completed a recent quiet AAC as probable silence. Spoken-phrase publication, broader catch-up performance and the separate microphone-switch repair remain distinct. Recovery receipts and restart gaps are tracked in the [freshness repair ledger](docs/audio-transcription-freshness-repair.md).

### 2026-10-03 — Show saved audio before text preparation

- Saved microphone recordings remain visible and available for explicit playback while transcription waits for quiet-time processing. The Timeline panel labels pending text, bounds its loaded range and refreshes without raising the window or starting background inference.
- The Live panel repair exposes recent saved recordings separately from completed speech text and dates older transcript blocks clearly. Delayed reads cannot revive a closed panel or replaced selection.
- The focused debug run passes **94 tests** and the optimized product build passes; independent source review is clear. The repair is included in local trial **2610.6.1**, installed 6 October and checked with fresh recordings in both panels. Native capture, codecs, CPU admission, preferences and stored history are unchanged by this display change. Native test limits are recorded in the [audio visibility ledger](docs/audio-recording-visibility-repair.md).

### 2026-10-01 — CPU monitoring and quiet-time audio preparation

- Added an App-owned CPU sampler with one-core percentages, rolling averages, peak load, sample coverage and bounded minute history independent of the System Monitor window.
- Automatic ambient transcription and refinement share one admission governor. They wait for five minutes without input, acceptable measured load and macOS scheduling, use two Whisper threads in Low Power Mode or four otherwise, and cancel interruptible native inference when activity returns.
- Successfully saved audio waits in durable pending rows. Cancellation, restart and shutdown preserve eligibility; exact pending completion is atomic, and explicit repairs remain owned through their last database write. Dictation remains immediately available.
- System Monitor distinguishes recording from audio text preparation and offers a cancellable Process now override. Existing screen capture, OCR, codecs, privacy settings and V23 history remain compatible.
- **Local trial 2610.1.1 installed and checked:** 1,137 clean debug tests pass (nine intentional skips), five explicit native/model tests pass, and the separate clean optimized build passes. Native Whisper cancellation joined in about 60 ms. Installed UI shows the governor waiting while screen/audio recording advances; V23, store identity and settings are preserved. A subsequent one-minute CPU observation averaged 69.9%, with Vision OCR still active. This is not matched performance acceptance or the 20% target. Recovery material and the disclosed quit/restart gap are recorded in the [CPU protection ledger](docs/installed-cpu-protection.md).

### 2026-09-29 — Open recordings that contain masked areas

- Fixed local screenshot, thumbnail and retained-text access for recordings whose excluded window regions were already blacked out during capture. A capture masking flag no longer hides the entire saved screen.
- Masked entries are labelled “Recorded screen”; their details explain that areas were masked when recorded and show the saved reason. The retained pixels, masking and exact frame reference stay intact.
- This narrow hotfix is based on the installed `83dc626` source (2609.18.1), with no database migration. Current app/window/URL restrictions and separate automatic/agent access checks remain in place. [Verification and delivery status](docs/progressive-recall-validation.md#masked-recording-display-repair--2026-09-29).
- **Local trial 2609.29.1 installed and checked:** 169 focused regressions and a separate clean optimized build pass. Installed checks show masked recordings and the reported historical frame, preserved V23/settings/identity, and resumed screen/audio recording. The source fix was also forward-ported into the uninstalled workspace, where 201 focused tests pass. This local trial is unreleased; the wider responsiveness/storage candidate remains separate.

### 2026-09-18 — Play audio from timeline transcripts

- Each recorded transcript entry has a compact play/pause button. Playback seeks to the matching section of its saved recording, stops at the entry's end, and supports pause, resume and replay. Selecting another entry or closing the panel stops the previous audio.
- Playback uses the configured storage directory and supports canonical batch recordings plus retained legacy sentence clips. Missing or unreadable audio shows a brief inline message. Finder access remains a separate button; rendering no longer checks files on the main thread.
- Playable ambient entries retain individual controls. Cancelled loads, replaced selections and stale window refreshes cannot start or restore old playback. New local usage metrics contain only outcome and source categories.
- The full suite passes **1,078 tests with five intentional skips and zero failures**; all twenty focused transcript checks and optimized compilation pass. Tests use authored AAC files, private SQLite, muted native playback and offscreen panel lifecycle checks. Independent review is clear; [validation and limits](docs/progressive-recall-validation.md#timeline-transcript-audio-playback--2026-09-18) are recorded. This source change is not installed or released.

### 2026-09-17 — Native admission for bounded, unpublished evidence artifacts

- Native derived work now has an owning policy session, an exact input-page fingerprint and a separate, short execution lease. Configuration changes deactivate the old policy before applying the new settings. Returning to earlier settings cannot revive earlier claims or receipts.
- The additive V23 migration protects retained source identity and stores bounded opaque artifacts with their checksums and receipts in one transaction. Every claim, result and read checks current source, privacy and consumer state. Staging leaves both search channels unready; no model worker or semantic search is enabled by this change.
- Service startup joins concurrent callers; shutdown joins partial startup and cleans up even when recording has not started. Failed rollback and shutdown retain their errors. Local-only actions record content-free metrics.
- The complete Swift suite passes **1,067 tests with five intentional skips and zero failures**, including all 63 added regressions. Optimized compilation passes after repairing an incomplete copied dependency in the private build cache; source and dependency pins stayed unchanged. Independent source review is clear. Validation is tracked in [the admission ledger](docs/progressive-recall-validation.md#native-writer-admission-and-unpublished-artifacts--2026-09-17). This change is uninstalled; **2609.15.1** remains the last recorded local trial.

### 2026-09-16 — Complete search questions and an authored retrieval benchmark

- Search preserves the full question, including quoted suffixes and exclusion chips formerly lost after fifteen words. Recent-search replay and corrective reruns retain original whitespace; pagination continues the submitted question while an unsubmitted draft is being edited. Explicit app/date/metadata restrictions and cursor validation remain in force.
- Filtered-search metrics now encode quoted, multiline and Unicode questions as valid JSON, with serialization off main and explicit refusal of malformed filter objects. The existing submitted/filtered metric types and action points are retained.
- Added an eight-screen independently reviewed authored corpus, twelve frozen questions and a real JPEG→Vision→SQLite→primary-search export. One ambiguous temporal oracle is explicitly excluded from interpretation while retaining the raw run. On the other eleven questions, MiniLM/fusion recovered all expected first results, compared with four for full-question lexical search; BGE showed no added accuracy at much higher cost. This developer experiment adds no production model worker or semantic-index readiness. Validation, measurement limits and remaining gates are in [the Phase 2D ledger](docs/progressive-recall-validation.md#full-questions-and-authored-retrieval-comparison--2026-09-16).
- The complete Swift suite passes **1,004 tests with five intentional skips and zero failures**. All eleven Python tokenizer/file/process/export-integrity regressions and optimized compilation pass; independent source and benchmark-result reviews are clear.
- This is an uninstalled change. The previously recorded **2609.15.1** local trial remains a separate checkpoint.

### 2026-09-15 — Durable native evidence feed and resumable bootstrap

- Native screen extraction, media/redaction changes and deletion now publish source-qualified events in the same database transaction. Current evidence state survives event compaction, and older events cannot replace newer state. The additive V22 migration preserves retained V21 data without scanning or backfilling the whole library.
- Added bounded, resumable bootstrap and replay for materialized native observations. Durable leases, applied-event identities, separate lexical/vector work and checkpoints commit together; interrupted writes roll back, and expired or gapped consumers require a fresh bootstrap. Work remains unready pending the later indexer and its policy/source checks.
- Local-only service calls record content-free action metrics. Debug tests can suppress file diagnostics at process launch, preserving live logs while native helper tests run normally. The complete suite passes **989 tests with five intentional skips and zero failures**, including the existing real Whisper regression. Optimized compilation passes and independent reviews are clear; see the [Phase 2C validation record](docs/progressive-recall-validation.md#native-screen-feed-and-bootstrap--2026-09-15).
- This is an uninstalled implementation. The installed **2609.15.1** trial and its last-verified V21 library remain separate; hybrid retrieval is the next plan slice.

### 2026-09-15 — Evidence in Screenshots and reliable timeline navigation

- Settings menu commands now open the requested panel before the dashboard first mounts, after it is hidden, and while another Settings section is already open. Repeated commands preserve the mounted view and its requested destination.
- Selecting a text-search result keeps its exact recording and extraction revision inside the historical timeline. Late OCR, source replacement, cancellation and old hide completions cannot substitute another frame or restore another app over the selection.
- Screenshots now shares the exact image, captured context and OCR inspector. Text is read in bounded pages; a newer extraction is an explicit choice. Pending screenshots can retry when ready. Project assignment, visit grouping and the separate Activity & Evidence window are removed; existing captured records remain intact and context collection is controlled in Capture settings.
- Screenshot selection and caches distinguish native/imported libraries, capture time and source replacement. Disconnected imported OCR no longer falls back to native text. Full OCR filtering runs off main, and exact thumbnail work is bounded.
- New OCR commits retain structured text, ranges, provenance and verified geometry, with explicit unknown ownership and compatible legacy fallback. Oversized payloads preserve the previous extraction and search contents through rollback. The full suite passes **938 tests with five intentional skips and zero failures**; a subsequent test-only addition passes in the final **167-test** focused selection. Phase 2A/2B progress, the local trial below, and later evidence-feed, semantic retrieval and optional bookmarking work are tracked in the [revised plan](docs/progressive-recall-plan.md) and [validation record](docs/progressive-recall-validation.md#evidence-focused-phase-2--2026-09-14).

### Local trial 2609.15.1 — 2026-09-15

- Installed the independently verified package and launched it hidden at **09:40:25 Brisbane**. Settings opened from the status menu. The final native check showed Retrace running in the background with no windows. Full timeline replay, Screenshots rendering and storage-picker visual checks remain separate from the automated regression results.
- All **31 fresh captures** in the **412.831-second** post-launch cohort completed, with no pending/processing work at the final read. Startup completion latency and the sparse later sample are recorded separately; this is not a matched performance or recall-accuracy result. Resource acceptance remains open.
- Recording autostart, context collection and the recorded capture/privacy settings stayed unchanged. The previous **2609.14.3** app is retained for rollback with the current V21 library; the installer made no library writes. Implementation commit: `0c8627b`. See the [local-trial evidence and limits](docs/progressive-recall-validation.md).

### 2026-09-14 — Preserve final words in audio timing

- Whisper's timed-word output now retains the final lexical word when a segment ends with control tokens. Previously, a real 32-word authored audio fixture produced only 28 timed words, omitting `draft`, `payment`, `yesterday` and `reply`. Backfill and refinement request this word-level output; live first-pass transcription currently requests untimed text.
- Contextual transcription shares the corrected parser and preserves its existing prompt limit. Production continues to use CPU Whisper. The authored audio, reference and provenance are versioned as test-only resources; both real-model entry points return all 32 timed words. The full suite passes **881 tests with five intentional skips and zero failures**. Validation and installation status are recorded in [the audio regression evidence](docs/progressive-recall-validation.md#audio-timed-word-completeness--2026-09-14).

### Local trial 2609.14.3 — 2026-09-14

- Installed and launched the timed-word correction at **15:27:57 Brisbane** after the passing **881-test** suite, optimized compilation and independent signed-package verification. The first bounded startup check found **19 fresh captures, all completed**; older processing work remains separate.
- A subsequent one-minute cohort completed **all 29 captures**, with processing completion at **237 ms p50 / 1,052 ms p95** and no pending/processing work at the final read. CPU and memory still exceed the targets in the uncontrolled shared-desktop observation; this does not establish a performance comparison or repair of older failed frames.
- Recording autostart and activity collection stayed On, preserving their values immediately before Quit. The previous **2609.14.2** app is retained for rollback with the current V21 library; the installer made no library writes. General accuracy, matched resources and wider recall acceptance remain open. See [the installed-trial evidence](docs/progressive-recall-validation.md#audio-timed-word-completeness--2026-09-14).

### 2026-09-14 — Native process identity and unavailable notifications

- Activity and screen context support native apps launched without a LaunchServices launch date. A bounded registry uses native application equality and the observed PID to preserve one process lifetime across polling; terminated handles and separate launches retain distinct identities.
- Unidentified focus notifications retain an unknown gap at their original observation time. Explicit reconciliation samples the current app separately, preserving its own provenance.
- Fixed route/reason diagnostics expose unavailable native identity with bounded transition counts and no app or document identifiers. File logging runs on a utility queue, keeping locks and rotation off the main thread. Independent source review is clear and **880 tests pass with five intentional skips and zero failures**. Native process and real SQLite regressions are tracked in [the validation record](docs/progressive-recall-validation.md#foreground-process-identity-investigation--2026-09-14).

### Local trial 2609.14.2 — 2026-09-14

- Installed and launched the native process-identity correction in the background at **12:34:20 Brisbane**, following the passing **880-test** suite, optimized compilation and independent signed-package verification. The first bounded read found **36 fresh completed captures**; Retrace remained hidden with zero windows.
- A subsequent one-minute cohort completed all **29 captures**, with processing completion at **233 ms p50 / 428 ms p95**. Recording stayed On and activity collection Off. CPU/memory targets and the wider recall/Timely comparison remain unaccepted; the fresh-capture result does not resolve older failed frames or the earlier unavailable-context interval. A later background profile found no main-thread blocker and identified OCR/image conversion for further measurement without establishing a specific optimization.
- A longer, concurrent process/stage profile identified live CPU Whisper transcription as the principal sampled busy path. All three fresh captures in that window completed; the sampled CPU peaks and **1.18–1.30 GB** footprint still exceed the resource targets. The profile supports a controlled backend comparison, with limits recorded in [the resource follow-up](docs/progressive-recall-validation.md#correlated-resource-follow-up--2026-09-14).
- Retained **2609.14.1** for rollback with the current V21 library. Normal Quit drained the previous app; the guarded installer made no library writes. This capture-only follow-up does not add a new saved-link UI acceptance result. Detailed measurements and remaining Phase 1 acceptance are recorded in [the validation ledger](docs/progressive-recall-validation.md#foreground-process-identity-investigation--2026-09-14).

### Local trial 2609.14.1 — 2026-09-14

- Installed and launched the activity notification correction at **10:54:45 Brisbane** after **866 tests, five intentional skips and zero failures**, optimized compilation and independent package verification. A bounded post-launch check found sixteen fresh completed captures.
- Saved links still open the two distinct same-title proposals and preserve the selected extraction revision across the app replacement. The previous 2609.13.1 app is retained for rollback with the current V21 library; the installer did not write the library.
- Activity collection was returned Off while ordinary recording stayed On. The shared-desktop probe disclosed foreground-context gaps and did not include Ghostty, so matched native coverage and resource acceptance remain open.
- Phase 0/1 source and this validation record are committed for continued development. This remains an unreleased local trial; installed measurement details and remaining Mac/Timely acceptance are recorded in [the validation ledger](docs/progressive-recall-validation.md#notification-correction--2026-09-14).

### 2026-09-14 — Activity notification correction

- Repeated AX title/move notifications preserve the observed window identity instead of manufacturing new focus visits and document enrichments. A separate notification revision rejects stale metadata, delayed enrichment and screenshots interrupted by an A→B→A transition.
- Document enrichment keeps one read in flight and one pending resample. A delayed retry samples the current app with explicit retry provenance; it cannot replay a previously focused app as a new visit.
- Twelve new regressions exercise the production notification route, real native window IDs and temporary SQLite. The **42-test focused selection** and final **866-test full suite** pass, with five intentional full-suite skips and zero failures. An existing maintenance test received a longer functional wait after a recorded timeout; its SQLite and shutdown assertions remain intact. Independent review has no remaining findings. Signed build and installed follow-up are tracked in [the validation ledger](docs/progressive-recall-validation.md#notification-correction--2026-09-14).

### Local trial 2609.13.1 — 2026-09-14

- Installed and launched the reviewed progressive-recall Phase 1 build at **09:33:55 Brisbane**. The installed executable matches the signed candidate; live read-only inspection confirms schema V21. Activity context was disabled at first launch and enabled through the UI for the authored-document trial.
- Retained the original app and a verified native library rollback copy. The separate copied-database V20→V21 migration, second-run no-op and defensive system/Python reader checks passed with bounded legacy-record and FTS preservation. The installed build corresponds to the **854-test, five-skip, zero-failure** checkpoint.
- Installed exact-evidence checks distinguished two same-title proposals (**42000 / DRAFT** and **47000 / SENT**), reopened UI-copied links and retained the selected extraction revision. The shared-desktop trial exposed excessive activity events from repeated AX title/move notifications; activity collection was restored Off while ordinary screen recording stayed On. A scoped correction is being tested before the next build.
- Installed recall checks and remaining Mac/Timely acceptance are tracked in [the trial ledger](docs/progressive-recall-validation.md#recovery-and-installed-trial--2026-09-14). At this checkpoint, source was uncommitted; this was not a public release or completed performance comparison.

### 2026-09-13 — Activity timing and controlled-trial preparation

- Activity notification latency now measures monotonic elapsed time through successful database acknowledgement. The old metric stopped at a timestamp assigned before COMMIT. Real SQLite tests cover a held acknowledgement, failed append and early test-gate release; prior Word/Claude measurement claims are corrected in the [validation ledger](docs/progressive-recall-validation.md#controlled-trial-preparation--2026-09-13).
- Quit now cancels and joins startup, prevents late recording starts, and awaits pipeline shutdown. Repeated Quit requests join the same operation; partial failure remains visible and retryable. Timeline metrics retain only unacknowledged increments across failures, timeouts and shortcut reloads. Real SQLite and AsyncStream regressions pass independent review; the rebuilt package and installed trial are tracked separately below.
- Corrected the data-access reference for retained OCR region text, exact media identity, supported V21 writers and coherent library recovery. The reference is now retained in Git. UI guidance distinguishes global recorded-text search (`Cmd+K`) from search within the current frame (`Cmd+F`) and respects configured global shortcuts.
- Recorded a bounded authored-Word baseline on the installed **2609.9.1** build, including Timely settings, exact action times, processing outcomes, corrected CPU units and host-load limitations. This follow-up has not yet installed a candidate; the full Mac acceptance gates remain open.
- The final integrated check passed **854 tests, five skips, zero failures**; optimized **2609.13.1** is signed, staged and independently reviewed. An external launch request restarted the old app during recovery verification, so installation remains paused. **2609.9.1** has been returned to normal recording, with four fresh completed captures verified. Failed copies remain explicitly incomplete; see [the recovery and restored-state checkpoint](docs/progressive-recall-validation.md#external-restart-and-restored-baseline--2026-09-13).

### 2026-09-12 — Progressive recall acceptance follow-up and pixel comparison cost

- Reworked the consequential-pixel safeguard with native SIMD while preserving the reviewed one-digit change, noise, alpha and boundary behavior. Warm 4K full-scan CPU p95 measured **2.93–5.08 ms** across three runs; cold and wall-time variability leave the strict performance gate open.
- Added opt-in native application acceptance against temporary SQLite. Word's unsaved document and two same-title saved documents passed metadata search before OCR, with distinct saved-file identities. Claude's generic window title passed; conversation/pane identity remains unavailable.
- Two finalized Word recordings passed copied-library keyword search, exact service resolution and immutable-link reopen. Each reopened image matched its original bytes; legacy context remains uncertain. The private temporary-alias adaptation and separate installed-navigation gate are documented in the validation record.
- Hardened benchmark receipts against incomplete pagination and accidental source/sidecar replacement. Both query shapes passed **27 focused tests**; the experimental metadata-loading order had mixed performance and was not adopted.
- Copied-library validation exposed persisted full-text shadow triggers that defensive SQLite readers reject. Revision tracking now uses connection-local temporary triggers on supported writers; defensive settings remain enabled. Five new real-database regressions and the 37-test focused check pass.
- The corrected package check passed **826 tests, five intentional skips, zero failures** with coverage enabled. Optimized candidate **2609.12.2** is signed and staged; **2609.12.1** was superseded before installation. **2609.9.1** remains installed. This is not an installed local trial or release. See [continued acceptance evidence and remaining gates](docs/progressive-recall-validation.md#continued-acceptance--2026-09-12-afternoon).

### 2026-09-12 — Progressive recall Phase 0 and Phase 1 implementation

- Added independent opt-in activity capture, durable feed/checkpoints, confirmed correction receipts and an episode → interval → evidence timeline. Gaps, pause/sleep and delayed document enrichment remain explicit; selected corrections preserve their scope and original captured facts.
- Fixed constrained search pagination and evidence-dropping deduplication. Real rendered-screen tests also exposed a lexical threshold that discarded valid amount/negation matches and a sampled pixel comparison that dropped a one-digit amount change; both now have regressions and fixes.
- Search selections and recorded-screen links use immutable source/store/frame/extraction references with strict encoded-frame and journal validation. Source changes, deletions and late async completion cannot substitute another screen or newer text. Queued OCR uses retained pixels and saved metadata; repair failures preserve existing text and provenance.
- Serialized capture startup/stop, preserved explicit pause during concurrent failure recovery, and joined final capture writes before replacement recording. Added privacy scrubbing, separate stage health and action metrics.
- The initial complete-package run passed **814 tests, four intentional skips, zero failures** with code coverage enabled; independent review and the sleep guardrail passed. Real SQLite, Vision, HEVC, journal, filesystem, AsyncStream and native-view validation, performance limits and remaining Mac/Timely acceptance work are recorded in [progressive recall validation](docs/progressive-recall-validation.md). This is an uninstalled development change; the prior local trial remains the installed version.

Status at 2026-09-09: **0.7.6 (2609.9.1) is installed and running**, launched at **07:15:27 Brisbane** after a fresh recovery snapshot and normal shutdown. The fixed 90-second trial completed **all eight captures**, with **1.005-second median** and **5.003-second maximum** capture-to-OCR completion; three sampled frames and all three controlled text screens passed actual FTS checks. At 07:31:32, sharply increased host load coincided with 10 newer frames pending and one processing, so sustained freshness remains variable. Missing historical source video and the newest unfinished-video preview remain separate limitations. This is a local trial, not a public release or an equal-workload accuracy, energy or disk benchmark.

### 2026-09-11 — Independent activity capture and document-first timeline planned

- Incorporated the Timely-informed review into the [saved plan](docs/progressive-recall-plan.md). Phase 1 now includes a durable activity stream independent of screenshot deduplication, encoding and OCR, application-specific context, and an expandable episode → activity interval → exact evidence timeline.
- Added separate engagement/capacity decisions, confirmed classification corrections, per-stage capture health, explicit pause/exclude/hide/rename/delete semantics, URL credential scrubbing across metadata sinks, and a matched Timely comparison adjudicated against reviewed recordings. Activity labels supplement direct evidence search; brief transitions and unknown coverage must be retained honestly.
- Checked official Timely documentation and the existing notification/metadata/health seams at `4207f4b`. This is a documentation amendment, not implementation, a completed comparison or an installed build. The existing SQL probe is unchanged; implementation remains on hold for review.

### 2026-09-11 — Progressive recall plan amended after checkpoint review

- Amended the [saved plan](docs/progressive-recall-plan.md) against checkpoint `118b790`: exact source-qualified evidence resolution, citation-driven historical navigation and journal-backed previews now belong in the first functional deliverable, alongside retrieval and preservation fixes.
- Added claim-to-evidence answers, full-pool scoring before expansion, explicit versus inferred constraints, capture micro-change tests, revision/highlight integrity, atomic change consumption, deletion precedence and privacy controls spanning Accessibility, helper processing and agent disclosure. Model choices remain benchmark candidates; running-job cancellation and measured memory/disk budgets are explicit requirements.
- Rechecked the relevant source and independently reproduced the shortlist loss with synthetic SQLite (2,000 out-of-scope matches; zero results before the query correction, one afterwards). This documentation amendment does not implement the fixes, rerun macOS acceptance or install a build. Implementation remains on hold for review.

### 2026-09-11 — Progressive recall plan saved for review

- Saved the [progressive recall and idle refinement plan](docs/progressive-recall-plan.md), covering contextual screen evidence, broad-to-precise retrieval, exact screenshot inspection and bounded background work across the two private Macs.
- The plan remains proposed and awaits Stuart's review. This checkpoint preserves the existing implementation and documentation; it does not implement the new plan or establish a new installed build or release.

### 2026-09-09 — Product requirement: screen context for agents

- Clarified the capture objective: an agent using text alone should understand visible content, its app/document/conversation ownership and supported changes. The [roadmap](docs/roadmap.md#screen-context-for-agents) now defines source context, content grouping, observed-versus-inferred activity and real-screen acceptance checks.
- Recorded the proposed sequence: immutable context at capture, visible-content attribution, complete agent exports, then temporal intelligence. This is a documentation/design update; it does not add these capabilities to installed build 2609.9.1.

### Local trial 2609.9.1 — 2026-09-09

- Installed the reviewed capture lifecycle and bounded maintenance fixes. Full validation passed **596 tests, four opt-in skips, zero failures**; optimized compilation took **743.25 seconds**. The signed installed executable and running process matched. Recovery completed before OCR workers started, recovering one session / 16 frames; the known damaged legacy journal remains preserved.
- In the fixed **07:16:12.108–07:17:42.108** window, **8/8 captures completed**, with no pending, processing, failed or unreadable frames. Capture-to-completion was **0.449–5.003 seconds**, median **1.005 seconds**. Three exact-frame FTS probes passed, and each of three harmless changing text screens was independently found within that same cohort. The first bounded maintenance batch ran during this window while fresh capture continued.
- At **07:31:32**, the later runtime check had **60 post-launch captures completed, 10 pending and one processing**, with none failed. Host load had risen to **92.47 / 58.87 / 57.60**. This separate observation does not change the fixed eight-frame result, but sustained low latency under heavy load is still unproven.
- Recording off/on passed through the UI, followed by two new completed/searchable frames. The Dashboard showed Text ready; an earlier trial image rendered correctly, actual UI search navigated to it, and timeline close/reopen passed. Existing Balanced level 3, one worker, 1 FPS, AC Low Power Mode and CPU Whisper settings were retained.
- Older repair attempts exposed missing source video: at **07:22:04**, all **44 newly failed records** were approximately 188-day-old frames from the same absent video, with no retained journal. Their existing text nodes and search links remain. These are separate from the original 334 failed and 237 unreadable records; the entire historical library is not repaired.
- The latest unfinalized recording can have searchable OCR before its timeline image is available. One strict playback read rejected the previous frame rather than showing it. This existing preview limitation remains; a scoped exact-journal preview is the next App/UI improvement, not part of this installed build. See [installed trial, rollback and remaining limits](docs/capture-improvements-validation.md#installed-trial-and-remaining-limits).

### 2026-09-09 — Recording lifecycle and bounded older-text repair

- Capture restart now waits for the previous worker to stop. Each worker owns its output stream, preventing a late completion or delayed metadata read from closing or publishing into a replacement session. Display changes use the same serialized lifecycle and reject stale sessions.
- Older OCR text repair no longer performs two full-library candidate counts at startup. After recovery and worker activation, one cancellable task checks at most 1,000 node rows per minute and queues at most 25 frames at low priority, within a 25-frame pending-work limit. A persisted cursor and fixed sweep boundary ensure ongoing capture cannot indefinitely postpone revisiting older records. Existing text and search remain until successful replacement.
- The restart blocker was observed directly: all 255 process samples were in the second global SQLite count, while the audio writer waited on the same connection. Removing that scan addresses this proven blocker; it does not conclusively explain the earlier 22-hour saved-capture gap. A normal restart restored recording on build 2609.7.4.
- Regression checks reproduced both lifecycle races and the unbounded scan. The final focused runs passed **25 Capture tests** and **44 Database/App tests**; the full suite passed **596 tests, four opt-in skips, zero failures** in 262.536 seconds, using three actual recorded screenshots. Independent code and database reviews approved the final source. See [9 September evidence](docs/capture-improvements-validation.md#recording-and-maintenance-follow-up-2026-09-09).

### Local trial 2609.7.4 — 2026-09-07

- Installed and launched the reviewed source safeguards. Recovery completed before OCR workers started, recovering two sessions / 25 frames. The known damaged legacy journal remains preserved; no new source-read or timestamp mismatch errors appeared in the bounded observation.
- In the fixed **10:13:45–10:15:15** capture window, 11 frames were captured; at **10:19:06**, two were complete, nine pending and none failed. The two completed frames took **60.135 and 105.671 seconds** from capture and passed actual FTS checks; a third fresh frame outside the cohort also passed. One historical frame older than 24 hours completed.
- Seven measured jobs spent **99.19% of logged elapsed job time in the OCR stage, including Vision waits**. The six fresh jobs took 6–26 ms to read frames and 22.8–63.8 seconds in OCR. Very high host load and substantial swap use prevent an equal-workload performance conclusion. Audio capture continued, but transcription saturation also remains unresolved.
- The Dashboard showed recording and loaded screenshot history; a selected moment opened in the timeline. Existing Balanced level 3 and Mac power settings were preserved. See [installed trial evidence and limits](docs/capture-improvements-validation.md#source-safeguard-local-trial-2026-09-07).

### Earlier signed-candidate checkpoint 2609.7.4 — 2026-09-07

- Optimized release compilation passed in **626.51 seconds**. The complete package passed strict signature verification and is staged for the normal replacement flow.
- At this earlier checkpoint, the canonical installed app was **2609.7.3**. The Mac locked during compilation; its last new capture was at 03:08:39 Brisbane. The candidate had not yet been launched. The later installation and live observations are recorded above.

### 2026-09-07 — Live screenshot source and orphan cleanup follow-up

- Final-build observation exposed a separate startup cleanup race: a new video placeholder was marked finalized before its first raw journal appeared. OCR then read an unfinished encoded video; 27 frames failed and some completed reads accepted a neighbouring image.
- All **64 frames** in the affected recording were verified in its normally finalized HEVC output, with matching frame indices and 30 fps timestamps. A backed-up, bounded repair reprocessed all 64 frames in 74.047 seconds, retaining existing text until successful atomic OCR replacement; three sampled frames passed real FTS lookups.
- Strict encoded-frame reads now reject a wrong timestamp after retrying with a fresh decoder. Explicitly tolerant playback remains available. A real HEVC regression reproduced the fault; all **11 StorageManager tests passed** after the fix. The reviewed **2609.7.4** source prefers exact raw frames, keeps fresh source retries ahead of old backlog, and restricts orphan cleanup to known candidates while protecting live writer placeholders. Retained damaged journals fall back to strict encoded reads; finished writers remain repairable if database publication fails. Independent review and **71 combined application regression checks passed with zero failures**. Build 2609.7.4 is now installed; its bounded live results are recorded above.

### 2026-09-07 — Recovery cleanup ownership

- Recording resume no longer deletes a recovery journal merely because an encoded video file is nonempty. RecoveryManager alone validates the recovered output, publishes frames and cleans the source journal.
- Live startup exposed this race after all ten affected frames had been recovered safely. The original chunk contained only six compressed video packets, demonstrating why nonzero size was insufficient proof for deletion. No database restoration was needed.
- Two real filesystem regressions reproduced the premature deletion; the corrected full App/recovery check passed **16 tests, zero failures in 55.145 seconds**, with independent review approved. This guard is installed in build **2609.7.3**.

### Local trial 2609.7.2 — 2026-09-07

- Installed and launched at **02:22:13 Brisbane**. The previous build quit normally; its app, preferences and persisted-data snapshot were retained.
- All **22 captures** in a fixed 90-second post-warmup observation completed in **18.913–49.778 seconds** from capture. Three exact-frame samples passed real FTS lookups; historical captures from 26 August also continued processing. This is a scoped freshness observation, not an equal-workload accuracy or speed benchmark.
- An older selected screenshot, behind 75 newer captures, changed automatically from “Indexing text” to **“Text ready”** without reselection. It had 56 stored regions and passed a real FTS lookup after a targeted priority diagnostic. That manually promoted frame is separate from the automatic fresh-capture cohort.
- The startup recovery cleanup race above prompted one final correction before handoff. See [live queue and UI evidence](docs/capture-improvements-validation.md#queue-and-dashboard-local-trial-2026-09-07).

### 2026-09-07 — Selected screenshot text refresh

- Older selected screenshots now refresh their stored OCR status and completed text independently of the newest 18 captures, preserving selection and list order. This fixes a completed screenshot remaining on “Indexing text.”
- Concurrent reads share work; selection changes and window/tab lifecycle invalidate stale results. Polling resumes when the Dashboard reopens, and failed reads remain retryable. The repair does not promote OCR priority or modify recorded data.
- Five real SQLite and concurrency checks passed with **0 failures in 0.707 seconds**, after the stale-frame regression reproduced three assertion failures. Independent review approved the source, and all five also passed in the combined application run. This fix first shipped in local build 2609.7.2 and is retained in 2609.7.3. See [selected-frame evidence](docs/capture-improvements-validation.md#selected-screenshot-and-native-ocr-diagnosis).
- Combined validation ran **562 tests with four opt-in skips**. One real screenshot test exceeded its 120-second deadline during heavy host load; it then passed unchanged in **23.374 seconds**, indexing all three screenshots. The failed run and retry are recorded separately in [validation notes](docs/capture-improvements-validation.md#combined-build-timeout-and-host-load).

### 2026-09-07 — OCR queue repair

- Automatic priority now expires after 60 seconds of capture age, so formerly recent screenshots cannot keep permanent precedence. After three current captures, historical work receives one FIFO turn, including deferred items. Explicit manual priority remains available.
- Displayed queue positions follow the same schedule and count each pending frame once. Atomic claims, rollback and duplicate removal remain intact; no queue reset or migration is needed.
- Source validation passed **557 tests, 4 opt-in skips, 0 failures**, including 23 focused queue persistence checks and independent review. This run predates the Dashboard refresh fix; both repairs first shipped in local build 2609.7.2 and are retained in 2609.7.3.
- The screenshot selected during diagnosis finished with **66 stored text regions** and passed an actual search-index lookup after a targeted priority check. Around 61,000 older frames remain queued; this is not a completed backlog repair. See [OCR investigation evidence](docs/capture-improvements-validation.md#ocr-backlog-investigation-2026-09-07).

### Local trial — 2026-09-07

- Launched corrected build **2609.7.1** at **00:41:18 Brisbane** (6 September 14:41:18 UTC). Startup recovery completed before OCR workers started; the former startup claim-reset race did not recur in this check.
- Preserved the user's selected **level 3, Balanced** setting: one worker, 1 FPS, utility priority; Low Power Mode remained on AC. The original comparison used level 1, so this is not an equal-settings speed comparison.
- Existing search returned results and navigated to the timeline. A new capture rendered and reopened, and the dashboard remained recording. The initial older selected frame needed Refresh after showing “Frame not ready”; a perfect startup timeline check is not claimed.
- New text remained queued: all nine new frames in the post-recovery observation were pending while nine backlog frames had completed since launch. Wait for **Text ready**, then check a distinctive phrase and its highlight. Opening a frame does not boost its OCR priority in this build.
- The first trial quit normally, and its app/preferences and a pre-switch persisted-data snapshot were retained. See [corrected-trial evidence and remaining issues](docs/capture-improvements-validation.md#corrected-local-trial-2026-09-07).

### Local trial — 2026-09-06

- Installed and launched build **2609.6.1** at 23:41:38 Brisbane time (13:41:38 UTC). Dashboard, timeline and search opened; capture and audio were active.
- The first observed OCR job processed old backlog in 479.34 seconds; the first observed fresh-frame OCR took 39.68 seconds. These observations prompted further corrections and do not establish capture-to-search improvement.
- The previous app, preferences and persisted-data recovery snapshots are retained for rollback. User settings were preserved, including processing level 1 and Low Power Mode on AC. Production transcription remains CPU Whisper.
- Detailed build identities, comparison limits and recovery notes: [local-trial validation](docs/capture-improvements-validation.md#local-trial-2026-09-06).

### 2026-09-07 — Follow-up corrections

- Startup recovery now completes before OCR workers activate, preventing recovery from resetting claims already being processed. Shutdown cancels and joins the owned startup task.
- Cancellation reaches the active recording-journal recovery task, preserves its source/checkpoint and permits retries with the same frame identifiers. Regression checks cover cancellation before work begins and after enqueue.
- Processing levels 1 and 2 now use utility priority, retaining their 0.25/0.5 FPS limits and one worker without changing saved preferences. A controlled Vision probe showed long delays at background priority on this Mac; it does not yet prove the full app is faster.
- Source validation and final App/Storage/Processing review passed. These corrections first shipped in local-trial build **2609.7.1**. Its historical observation did not establish fresh-frame search latency because those new frames remained queued; later scoped results are recorded above.

### 2026-09-06 — Bug fixes

- Packaged SwiftPM apps resolve UI assets inside the signed app bundle, without requiring the original build directory. Direct SwiftPM and Xcode resource layouts remain supported.
- Search app exclusions now preserve results from untitled windows. Invalid search queries return an error instead of silently appearing to have no matches, and equally ranked results have stable ordering.
- Legacy document operations use the current search index, preserve source metadata and reject duplicate insertion. Editing indexed text removes obsolete highlight boxes; partial writes roll back together.
- Video records save and return their actual frame counts instead of reporting a fixed 150 frames.
- Native timeline deletion uses the database transaction path and reports failures so the timeline can restore the item. Neighboring frames with the same timestamp remain intact.
- Frame and video deletion remove dependent OCR, queued processing and search data atomically. Shared documents and user notes remain where still referenced. Failures roll back the whole deletion.
- Repaired outdated test fixtures for deduplication, storage paths and database identities, and added real SQLite rollback and deletion coverage.

### 2026-09-05 — Capture and processing improvements

- Vision OCR reuses unchanged text and processes bounded changed regions at native pixel detail, with a full-frame fallback for larger changes. This is intended to improve responsiveness while preserving text detail.
- The OCR queue wakes promptly after new work arrives, prevents duplicate claims and balances recent captures with background work. Text, highlights, search links and completion status publish together.
- Microphone and system audio use separate persistent converters for 44.1/48 kHz input. Conversion handles integer/float and planar/interleaved layouts, preserves continuity during priming and drains buffered audio at shutdown.
- Capture recovery reads recording journals incrementally, resumes progress without duplicate frame/video records and retains incomplete or damaged source material for recovery.
- Retention removes old data in bounded transactions and validates file paths and references before deleting media. Routine retention no longer vacuums the database.

### Experimental

- Added an opt-in native Apple Speech batch comparison backend for macOS 26. It is **not enabled for recording or dictation**; production transcription continues to use CPU Whisper.
- One selected recording showed faster native transcription, but accuracy superiority, continuous capture behavior, power usage and disk savings remain unproven. See the [benchmark evidence](docs/capture-improvements-validation.md#native-comparison-one-authorized-recording).

### Validation

- Source for historical build **2609.7.1** passed the full suite on 2026-09-07: **548 tests, 4 opt-in skips, 0 failures**, reported test duration 143.059 seconds. The combined startup/recovery cancellation checks passed **14 tests, 0 failures** after reproducing the faults. Release packaging, signature verification and installed launch also passed.
- Before the first local trial, the full application/test build and suite passed on 2026-09-06: **541 tests, 4 opt-in skips, 0 failures**, including four resource-packaging checks. The earlier failure-repair run passed 537 tests. Coverage includes real recorded-screen OCR/queue pipelines, audio format conversion, filesystem recovery and transactional SQLite failure cases.
- The four skips were the interactive Accessibility inspector, live FuseIntel contract check and two explicit-audio native Speech tests. The selected native/Whisper audio comparison passed separately.
- Builds **2609.6.1 and 2609.7.1** verified launch, UI opening and active capture/audio, with the corrected trial's timeline limitation noted above. Sleep/wake, sustained lifecycle behavior and a valid old/new capture-to-search comparison remain outstanding. Synthetic probe pages were not verified as captured, so their zero search matches are excluded from latency comparisons.
- Detailed scope, reproduction steps and evidence: [Capture improvements: implementation and validation](docs/capture-improvements-validation.md).
