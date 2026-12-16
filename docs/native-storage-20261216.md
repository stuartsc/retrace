# Keeping Retrace history on the M1 Max

16 December 2026 · Brisbane · MacBook Pro, 64 GB, macOS 26.1 · Retrace 2612.15.1 at audit, 2612.16.1 after installation

## What was safe to remove

At the start of this audit the laptop had about 37 GiB free. This is a live volume. A change in available space also reflects recording, snapshots and unrelated writes. There were no changes to retained transcripts, screenshots, playback links, recovery copies, models, FileVault, keys or power settings.

| Item | Measurement | Action |
| --- | ---: | --- |
| Two empty files | 0 bytes allocated | Removed after reference, identity and open-file checks |
| Three abandoned 28-byte headers | 12 KiB allocated | Removed after the same checks and confirmation of no media payload. Free space rose by 8 KiB during this step |
| Rebuildable Swift output in the delivery checkout | 920.8 MiB allocated difference | Cleaned through SwiftPM. Data volume free space rose by 748.3 MiB during that step |
| Main database | 58.75 GiB logical, zero freelist pages | Keep. A vacuum has no demonstrated return here |
| Encoded screen files | 50.83 GiB allocated | Preserve video, timestamps and exact links |
| Audio | 39.16 GiB allocated across 674,416 files at inventory | Preserve all playable files pending proof |
| Raw screen recovery area | 8.34 GiB at one sample, fluctuates | Keep. One old journal covered only 102 of 169 frames and another had an uncommitted output |
| Candidates | 4.85 GiB allocated | Retain rollback options |

The read-only inventory counted paths and allocated blocks. APFS may share those blocks. We checked the two empty paths and 25,473 small, non-empty files older than an hour against recorded and batch paths. Of these small files, 25,468 had a direct reference. Two more were silent in a decode but had playback manifests. The last three were abandoned headers. The final unlink checks covered the media and marker stores, readers, file identity, age and links. No file containing audio was removed. No database was modified for this cleanup.

There were 25,466 files of a common tiny AAC size, 2,863 bytes. Even if every one were disposable, their combined allocation was only **99.5 MiB**. The sampled media payloads matched, but their full files differed. We did not decode every file or assume the sample proved universal silence. An untranscribed passage, a quiet microphone, opposing channels that cancel in mono and a failed recording are four different conditions.

## Audio from here

Enabled the existing preference to share storage for **new, verified digital silence**. It takes effect per recording without restarting. It retains separate playable paths. It requires complete per-channel original-zero evidence, healthy timing, decode checks and a byte-identical compatible file before extent sharing. The preference is verified. Savings require a qualifying pair and a measured receipt. No historical verified-blank register entry was found. See [blank storage and recovery](audio-wording-and-blank-storage.md).

1. Keep separate tracks. Write ten seconds of new samples per source and assemble the current 15-second recognition windows from exact ranges with five seconds of context. For sustained capture, this removes one third of stored **duration**. Bytes saved depend on codec, file overhead and silence. Protect gaps, decoder priming, playback leases, marker links and manual corrections across all passes. Existing AAC stays readable. Gate the change on gapless comparison with the original windows, restart, deletion during playback and route changes.
2. Low energy only changes processing priority. Retain uncertain or faint speech. Before any future blank removal require healthy clock and overlap coverage on that track, exact original zero per channel, complete decode, an audit and clear references, pins and readers. Journal retirement, preserve a timeline receipt and measure block and APFS changes separately. Existing recordings require explicit approval of the audited set.
3. Leave room-tone recompression off. After a seven-day grace period, any future opt-in would still require review of microphone, Bluetooth and remote-call examples, names, negations and real distant whispers. Minimum gate is 20% actual storage reduction with no material accuracy, seek or timing regression. [Opus guidance](https://www.rfc-editor.org/rfc/rfc6716.html#section-2.1.1) makes 16–20 kbps a reasonable wideband speech test. Query supported rates for each input and measure the actual file including container overhead.

## What Rewind did

A [teardown of early Rewind Mac builds](https://kevinchen.co/blog/rewind-ai-app-teardown/) found roughly one screenshot every two seconds, temporary PNGs, approximately five-minute MP4 chunks encoded with software H.264 and separately stored searchable OCR. One recorded 3024 × 1964 stream measured about 496 kbps. The reusable idea is to exploit long stretches of similar pictures, store the text separately and keep time-to-frame mappings for seeking. Later private implementation details remain unknown.

The founder's [3,750× example](https://news.ycombinator.com/item?id=33422444) divided raw input bytes by compressed output for one example. It cannot predict additional savings on HEVC. [The Sweet Setup](https://thesweetsetup.com/a-first-look-at-rewind-ai/) reported about 24 GB in two months. [Numeric Citizen](https://numericcitizen.me/rewinding-30-days-of-my-experience-with-rewind-for-mac/) reported about 6 GB in a month with audio disabled and recording often paused for video. Different display sizes, active hours, audio and screen motion make these poor direct targets.

## What to do on this Mac

The installed app already saves HEVC. A sample of 80 recent completed videos totalled 195,228,150 bytes for 2,345 stored frames, about 81.3 KiB per kept frame. The sample contained 59 files at 6400 × 3600, 19 at 5120 × 2880 and two at 1920 × 1080. A movie's nominal 30 fps time base packs the accepted frames for playback. Use capture timestamps to estimate cost per wall-clock hour.

The current default is two-second sampling plus switch events with adaptive duplicate rejection at 99.85% similarity and a second safeguard for a small high-contrast edit. Build 2612.16.1 removes a redundant similarity calculation and the matching per-frame logs. It retains the capture counters and small-edit safeguard. A static screenshot can still cost a capture and comparison even if the recorder declines to store it.

1. Trial a persistent [ScreenCaptureKit stream](https://developer.apple.com/documentation/screencapturekit/scframestatus) per display. Skip idle notifications before expensive copies. Use [changed rectangles](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/dirtyrects) to narrow checks. Require a complete new base image after sleep, a display or scale change, a dropped sample or an exclusion change. A missing callback never establishes that the screen stayed still.
2. Retain the native pixels until OCR and the matching app, title and window facts are safe. Reuse an existing image for a new observation only after confirming identical permitted pixels and compatible provenance. Each observation keeps its own time, source and access checks. An exclusion invalidates reuse immediately. A changed digit, selection, permission prompt or small coloured label must survive.
3. Benchmark the present HEVC writer against longer independently seekable groups and a lossless changed-tile alternative with periodic full frames. Use identical UI, scrolling, photo and video sequences. Compare allocated bytes per recorded hour, input-to-OCR latency, CPU, energy, exact random navigation, crash recovery, digit recall and tiny coloured text. Keep the current policy until that comparison demonstrates a gain. Longer groups can penalise scrubbing and enlarge the damage from corruption.

## Hardware and encryption

- [Apple's M1 Max specifications](https://support.apple.com/en-us/111901) list hardware HEVC and H.264 with two video encode engines. The [standalone probe](../scripts/audio_storage_audit/mac_media_probe.swift) requires hardware and checks the [actual VideoToolbox session property](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_usinghardwareacceleratedvideoencoder) after encoding a synthetic BGRA frame. All three resolutions passed, with 844, 3,781 and 5,872 output bytes in ascending resolution order. Flat test pixels establish capability only. The two AVAssetWriter routes in 2612.16.1 explicitly prefer hardware and permit software fallback. Automatic selection may already do this. AVAssetWriter exposes no corresponding session measurement, so a speedup or lower power use in Retrace is unproven. [Requiring hardware](https://developer.apple.com/documentation/videotoolbox/kvtvideoencoderspecification_requirehardwareacceleratedvideoencoder) throughout capture could turn a resource conflict into a gap.
- Apple documents [AV1 decoding on M3](https://www.apple.com/newsroom/2023/10/apple-unveils-m3-m3-pro-and-m3-max-the-most-advanced-chips-for-a-personal-computer/). There is no demonstrated AV1 encode path on this M1 Max. [Metal texture compression](https://developer.apple.com/documentation/metal/optimizing-texture-data) targets GPU memory and bandwidth. A texture optimisation alone does not define a seekable on-disk archive.
- For lossless, independently recoverable raw frames compare LZFSE, LZ4 and [LZBitmap](https://developer.apple.com/documentation/compression/compression_lzbitmap) with uncompressed fallback, checksums and strict decoded-size limits. Test [LZMesh](https://developer.apple.com/documentation/compression/compression_lzmesh?changes=l_5&language=objc) first on a newer SDK. Apple describes faster encoding and higher compression than LZFSE and zlib. Its 3.5× decode comparison is against zlib. [LZRaven](https://developer.apple.com/documentation/compression/compression_lzraven) favours ratio at greater compute cost. Neither identifier exists in this Mac's 26.2 SDK compression header. No measured result supports replacing the video or speech codecs with either algorithm. [Apple Archive](https://developer.apple.com/documentation/applearchive) is a candidate for cold raw exports.
- FileVault was on. Retain [volume protection](https://support.apple.com/guide/security/volume-encryption-with-filevault-sec4c6dc1b6e/web). If independent encrypted media is needed, compress first and then authenticate each chunk using [CryptoKit AES-GCM](https://developer.apple.com/documentation/cryptokit/aes/gcm) with a unique nonce per key and authenticated source, generation and range. Protect metadata too. Test tampering, wrong key, rollback, partial write and key recovery before deployment. Encryption adds authentication overhead. Recompressing ciphertext or already compressed HEVC/AAC is a low priority.
- Audit database tables and indexes on a consistent idle copy with [SQLite dbstat](https://sqlite.org/dbstat.html) where available. Measure before altering indexes. Keep the raw screen recovery area distinct from the SQLite journal. Report logical size, allocated blocks and observed free space separately. Reuse the periodic storage scan and avoid polling the media tree while recording.

## Measured compression trade-offs

### Lossless raw screen records on 16 December

A bounded, read-only test took the first, middle and last frames in the first journalled chunk of each of two stable recovery files. One file used 2816 × 1760 frames and the other 5120 × 2880. It skipped metadata and decoded each algorithm's result in memory with an output limit one byte above the known frame size. All **24** round trips reproduced every original byte, including row padding. No pixels, OCR, URLs or window names were exported. CPU time below covers only the Compression buffer calls. These are six frames and one pass per algorithm, not sustained measurements.

| Algorithm | Bytes for six frames | Reduction vs 236,421,120 raw bytes | Encode CPU ms per frame | Decode CPU ms per frame |
| --- | ---: | ---: | ---: | ---: |
| LZ4 | 29,181,662 | 87.7% | 17.7 | 6.5 |
| LZBitmap | 18,284,055 | 92.3% | 87.8 | 7.3 |
| LZFSE | 15,523,959 | 93.4% | 180.7 | 8.0 |
| zlib | 16,193,772 | 93.2% | 255.7 | 20.7 |

Start with **LZ4 for the raw recovery buffer** because it was roughly ten times cheaper to encode than LZFSE here. Measure LZBitmap and LZFSE where space is tight. These savings apply to uncompressed recovery data only. Compressed recovery requires a versioned, length-bounded record format, corruption and interrupted-write tests, compatibility readers for old sessions, exact frame-ID offsets and a raw fallback. No changes were made to the live recovery format.

### Speech and room tone

Apple AudioToolbox enumerated an Apple encoder for AAC, HE-AAC and Opus on this laptop. The inventory provides no proof of dedicated hardware use. The [7 December M1 Max trial](fixtures/release-validation/room-tone-codecs-20261207.json) used the existing AAC writer, a 32-word authored voice scaled to two levels, a retained AAC sample and synthetic room tone. Its human speech coverage is insufficient for a production decision.

| Fixture | AAC bytes | 16 kbps Opus bytes | 16 kbps HE-AAC bytes | CPU Whisper word errors, AAC / Opus / HE-AAC |
| --- | ---: | ---: | ---: | --- |
| Retained AAC | 60,047 | 33,727 | 31,428 | No reference in this run |
| Voice at −45 dBFS | 57,796 | 31,047 | 27,364 | 0 / 1 / 0 |
| Voice at −55 dBFS | 57,545 | 29,317 | 26,221 | 31 / 0 / 0 |
| Synthetic room tone | 69,375 | 45,768 | 35,227 | 0 / 0 / 0 with no expected speech |

Opus preserved decoded length here but introduced a word error at −45 dBFS. HE-AAC added a decoded sample on all three voice clips. The maximum measured seek in these small fixtures was below 2 ms. A large change in recognition after recoding the faint clip needs investigation across actual speakers. It shows how risky a volume-only deletion rule is. A repeat CPU transcription run on 16 December was stopped during the first fixture to avoid an extended competing workload. The audio table is the earlier retained measurement.

## Verification before installation

- Headless clean debug validation passed 49 focused Swift tests. Eight separate historical audio audit tests passed. The private APFS blank pair retired 28,672 allocated bytes and observed an equal increase in volume free space in that test. **This is fixture evidence only.** Temporary validation products were removed. The probe's first version assumed an unavailable iPhone-only manufacturer constant. The corrected version reports inventory and checks actual video output bytes.
- The recording laptop continued running 2612.15.1 during validation and packaging.
- Native AI visit indexing ships in the separate Fuse Intel service. It uses permitted Retrace screen metadata that the installed recorder already supplies. See the [metadata follow-up](metadata-recovery-20261215.md#16-december-follow-up).

## Installed local trial 2612.16.1

At 23:35 Brisbane time the recording laptop moved from 2612.15.1 to 2612.16.1. The companion Mac provided build capacity only. The change preserves existing audio, frame selection thresholds and recovery formats. It does not enable room-tone conversion or recompress history.

- **Build.** I stopped the local compile under heavy laptop load. The M3 Max ran a [clean optimised build](fixtures/release-validation/storage-2612.16.1-build.json) of frozen source `c101480` with the same toolchain and pinned package revisions. The M1 Max [signed and checked](fixtures/release-validation/storage-2612.16.1-signing.json) the executable, identity, entitlements, preview model and 26 worker files. The signing receipt records the pre-install state.
- **Rollback.** All 53 release validation tests passed. A [private APFS rehearsal](fixtures/release-validation/storage-2612.16.1-rehearsal.json) swapped the signed apps in both directions and preserved authored history, privacy holds and erased intervals. The first live quit check returned a string count and stopped before quitting. Converting the count to a number allowed the exact process check to pass. The [live swap](fixtures/release-validation/storage-2612.16.1-installation.json) preserved database file metadata, restored the original quit preference and relaunched in the background. The executable mapped by the running process matched the signed replacement. The previous app remains verified in the recovery folder.
- **Recording.** The [read-only recording check](fixtures/release-validation/storage-2612.16.1-resume.json) found a 14.120-second microphone gap at restart. All 21 subsequent microphone files existed with no additional gap over 10 ms between windows. Three sampled AAC files decoded with signal. Screen timestamps were 16.350 seconds apart across the restart, including any time without a screen change. All 30 new frames had app and window metadata. A whole 6400 × 3600 HEVC file decoded with all 24 frame references in range.
- **Limits.** This check measures capture and decoding. It does not establish speech recognition accuracy, hardware selection inside AVAssetWriter, lower CPU or daily storage savings. The separate hardware probe establishes capability. A matched workload comparison is still needed.

For rollback on this laptop, first quit Retrace normally and allow writers to finish. From the delivery checkout run the following command. It checks the signed pair and refuses a busy library. Retain the recovery folder and its receipt.

```sh
python3 -B scripts/release_validation/install_live_reader.py rollback \
  --recovery "$HOME/Library/Application Support/Retrace Candidates/2026-12-16-storage-2612.16.1-recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```
