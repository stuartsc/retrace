# December 8 speaker-timing update for the recording Mac

Build `2612.8.1` repairs the laptop’s fallback transcription worker. A 10.732-second recording exposed the fault. Whisper returned 32 words within the recording and the speaker model placed a separate 34-millisecond turn beyond its end. The old worker dropped the result. The repaired worker keeps recognised words, discards turns wholly outside the recording and clips crossing turns to the recorded sample range.

The installer accepts the specific signed pair `2612.7.3` and `2612.8.1`. The new bundle uses the existing native application and one corrected worker module from source `0e3f676`. Packaging verified that the complete unsigned native executable was byte-identical, 147 other payloads retained their hashes or symlink targets, and the sealed preview model and all 26 worker inputs matched their pins. Re-signing used the installed Developer ID and entitlements. The package [signing receipt](fixtures/release-validation/worker-overlay-2612.8.1-signing.json) records the native provenance and each changed path.

The signed update and rollback ran on a private APFS volume against an authored SQLite database. Reinstallation preserved the original recording, a held audio interval and a confirmed erasure. The installer and packaging checks passed all 17 tests. The sealed module also passed all 11 speaker-timing checks in the laptop’s locked runtime with controlled model outputs. The [rehearsal receipt](fixtures/release-validation/worker-overlay-2612.8.1-rehearsal.json) records preparation separately from operating the installed app.

## App-only install and recovery

The recovery directory was prepared alongside the running original app. The updater requires a normal quit and checks for recording-library writers before exchanging the two signed bundles atomically. The same directory holds the prior bundle after installation. To inspect the pair from this checkout, run

```sh
recovery_dir="$HOME/Library/Application Support/Retrace Candidates/2026-12-08-diarizer-padding-2612.8.1-recovery"
python3 -B scripts/release_validation/install_live_reader.py status --recovery "$recovery_dir"
```

After a normal quit, use `install` for the update or `rollback` to return to the signed December 7 application. Open Retrace normally after the exchange. Both versions implement the same recording and privacy contracts. A separate rollback from December 7 to November retains its existing checks for held or erased history and unfinished work.
