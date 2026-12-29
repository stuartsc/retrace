# Smaller screenshots, 29 December 2026

Two changes that make recording lighter, and seven faults around failed writes that a review of them found.
None adds a setting.

## What was wrong

**Screenshots were larger than the screen.** macOS can draw a screen larger than its panel and shrink the
result to fit. A 3840 by 2160 panel set to look like 3200 by 1800 is drawn at 6400 by 3600, and a
screenshot has the drawn size: 92 MB instead of 33 MB. Every later step carried the extra dots. The
configured maximum (`CaptureConfig.maxResolution`, 4K by default) had not been applied since `907ed6d`.

**Every screenshot was written to disk raw.** It waits in `wal/active_segment_*/frames.bin` until its video
closes, then it is deleted. During use that was about 40 MB a second.

## What changed

**Size.** A stored picture has no more dots than the larger of the configured maximum and the panel's own
size (the largest mode macOS marks as native). It keeps its shape, never grows, and has even sides, which
the video encoder needs. With no native mode, as on virtual screens, the configured maximum applies alone.

| Drawn | Panel | Stored |
|---|---|---|
| 6400x3600, 6720x3780, 6016x3384 | 3840x2160 | 3840x2160 |
| 5120x2880 | 5120x2880 | 5120x2880 |
| 3024x1964, 2816x1760 | 3024x1964 | unchanged |
| 1920x1080 | 1920x1080 | unchanged |

Hidden windows are blacked out first, at full size, and the picture is shrunk after that. An unchanged
screen is not shrunk again.

**Compression.** The waiting pixels are stored with LZ4, which returns every byte exactly, or raw when that
saves nothing. This is [the original project's change](https://github.com/haseab/retrace/pull/48), ported by
hand. The 36-byte header is the same. A payload that isn't the raw size must start with `RWZ4` and unpack to
exactly the raw size; otherwise it is an error and the file is kept. Raw records still read, also mixed with
compressed ones in one file. A failed write is cut off the file, so the next frame doesn't follow half a record.

## Failed writes, found in review

1. **One failed database write deleted the open video.** The picture was in the video but not in the count, so
   the next one looked like a broken encoder. The count, and the note that the picture still has to be made
   readable, are now saved straight away. A writer that does break is set aside if it holds pictures: its
   recovery folder stays, its video isn't marked finished, and the next launch recovers it. Only a writer with
   no pictures is removed.
2. **A video that couldn't close lost its recovery folder on the second try.** The encoder returned as if it had
   worked. It now fails every time. The picture that met the failure, and later ones, go into a new video. If the
   file did close and only the database update failed, its pictures are still made readable and the regular
   clean-up finishes the entry.
3. **One damaged compressed screenshot blocked its whole folder.** Recovery now unpacks each one while scanning
   and stops at the first it can't read. The good ones before it are published and the folder is kept.
4. **A full disk could stop all recovery** by leaving `metadata.json` empty. It is now replaced in one step, and
   written before the frames file, so a folder can't have frames without it.
5. **Half a record that couldn't be removed was ignored,** and the next picture was written behind it. That file is
   now taken out of use, as in 1.
6. **An encoder that refused a picture was kept.** The recovery file already held that picture, so later ones were
   noted in the wrong place, and a stopped encoder refused everything after it. The writer is now set aside, and
   the next picture starts a new video. Whether a writer holds pictures is decided by its recovery folder, so a
   refused first picture is kept too. Stopping a recording still closes its video as usual.
7. **One pending picture that couldn't be updated hid the ones after it.** Each is now handled by itself when its
   video closes.

## What was measured and tested

- Storage: 21 tests of the recovery file. They cover compressed, raw and mixed sessions in every reader, a cut-off tail,
  damaged payloads (refused, session kept), and sizes checked before memory is set aside.
- Capture: the size rule for every size above, odd sizes, turned and very wide screens, and no known panel.
  An unchanged screen returns the same bytes without scaling. A masked window's area is black after
  shrinking, and none of its colour is left anywhere in the picture. That test runs the recorder's own mask,
  convert and shrink step. Only taking the picture is left out, which needs a live screen and permission.
- Failed writes: the real capture pipeline with a real database, encoder and recovery files. A full disk is
  imitated by limiting how large a file may grow. Each of the seven faults has a test that failed
  before its fix.
- A one-digit change is still kept by the duplicate check after shrinking, at 13 and 22 points.
- One 3840 by 2160 test picture, mostly flat colour: 33.2 MB raw, 0.2 MB stored, 5 ms to write and 7 ms to
  read. Real screens compress less.
- Breaking the size rule, the "don't shrink again" check, the edge of the blacked-out area and the order (shrink
  before blacking out) on purpose made the matching tests fail.

## A side effect: one-character edits in small text

Between full passes, the text reader only re-reads areas where at least 2% of a 64-dot square changed. That
square is fixed in dots, so on a shrunk picture it covers more of the screen and a small edit fills less of
it. Measured with drawn text at the old scale (2 dots per point) and the new one (1.2), 40 edits each:

| Edit | Text size | Missed before | Missed now |
|---|---|---|---|
| One digit | 11 pt | 10 | 40 |
| One digit | 13 pt | 4 | 37 |
| One digit | 15 pt | 1 | 27 |
| One digit | 22 pt | 0 | 9 |
| A word or number | 11 to 15 pt | 0 of 120 | 1 of 120 |

The picture itself is kept and shows the new digit. The searchable text can keep the old one until more of
that area changes or the whole picture is read again. Screens drawn at one dot per point already had this
(40 of 40 at 13 pt).

The reader also treats text within 20 dots as one row when it orders re-read lines. On a shrunk picture, lines
14 to 18 points apart and indented differently can come out in the wrong order. The words are all there.

Neither rule was changed here. Both should follow the picture's scale rather than a fixed number of dots.

## Going back to an earlier build

Earlier builds can't read compressed records. Their recovery scan refuses the session and keeps it, so
nothing is deleted. But their reader for a single waiting frame doesn't check the size: it can hand on the
compressed bytes as if they were a picture, which can give a garbled frame, no text, or a crash.

Quit this build fully first (not "run in background"), which closes the videos and removes the waiting
files. After a crash, open this build once and let recovery finish. Go back only when no
`wal/active_segment_*` folder is left.

## Not fixed

- **Deleting history doesn't reach recovery folders.** Fix this first in the next build. It needs a folder that is
  waiting for the next launch (set aside, or cut off by a crash) and a deletion before that launch. Then:
  - a deleted picture that had an entry makes recovery refuse its whole folder: `commitRecoveredFrames` finds the
    entry gone. The other pictures stay unpublished and the deleted pixels stay in the scratch folder;
  - a picture the encoder refused has no entry, so deleting that period (`deleteRecentData`) misses it, and the
    next launch publishes it.

  The build before this one does the same, for every picture after a refusal. The fix: keep the deleted periods, look
  missing entries up in `screen_deleted` (which already records deletions), have recovery skip both kinds, and let
  `RecoveryManager` accept the smaller count. Deleting history also leaves the pixels in a finished video; only the
  retention clean-up removes whole videos.
- An encoder that refuses every picture leaves one recovery folder for each until the next launch. That keeps
  the pictures and takes no more disk than before.
- One picture is lost when the encoder times out and its video then closes, or when recording stops while the encoder
  is making a picture wait: it is only in the recovery folder, which closing deletes. The fix is to keep the folder
  when `recoverableFrameCount` is higher than `frameCount`.
- A picture whose database entry could not be added stays in the video but can't be found in the timeline.

## Not proven

- How much disk writing and processor time this saves in a real working day.
- Reading very small text on a real shrunk screen.
- LZ4 has no checksum. A changed byte that still unpacks to the right size isn't noticed, as with raw pixels.
