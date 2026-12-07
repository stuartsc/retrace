# Local Live conversation update

Build `2612.7.3` from `dcf51c8` is prepared for this laptop. Its signed package passed installation and rollback on private APFS history. Held and erased intervals kept the privacy-aware app in place. Cancelling the hold permitted the original November app to return. All 13 updater tests passed, including rejecting a signing receipt relabelled for a different build. The prepared recovery directory uses 146.6 MiB. The final status check found build `2611.13.2` still installed. [Signing receipt](fixtures/release-validation/integrated-live-2612.7.3-signing.json) · [Rehearsal and preparation](fixtures/release-validation/integrated-live-2612.7.3-rehearsal.json)

The integrated candidate `2612.7.2` from `1b4343f` passed a signed APFS install and rollback rehearsal on 7 December. The installer refused to return to November while a fixture privacy hold or confirmed erasure was present. Cancelling the hold permitted rollback to the original signed bundle. The prepared recovery directory used 72.3 MiB. Its status check found the November build still installed. [Integrated rehearsal and preparation](fixtures/release-validation/integrated-live-2612.7.2-rehearsal.json)

On 7 December 2026, the signed Live reader from source `5b2083c` was prepared as local build `2612.7.1` alongside the running November build `2611.13.2`. Preparation took about 69 MiB of disk and completed while recording remained open. The installer keeps both complete signed applications on the same volume. Developer ID, hardened runtime, entitlements and the designated signing requirement matched the installed app. This clean optimised build took 560 seconds. Its executable hash is recorded separately from the previous build of the same source. [Signing receipt](fixtures/release-validation/local-reader-2612.7.1-signing.json)

A private APFS rehearsal installed the actual signed pair, retried installation, restored the previous app and retried rollback. An authored SQLite recording retained its inode, timestamps, bytes and readable text. The old companion catalogue identity query and its V1 schema continued working with the added search tables. All six installer checks passed. A separate HFS+ rehearsal found that filesystem refused directory exchange. Preparation now detects that before a recorder is asked to quit. Installed speech latency, screen permissions and capture continuity still require observations after the live update. [Rehearsal receipt](fixtures/release-validation/local-reader-2612.7.1-rehearsal.json)

## Operating the prepared update

Use the repair checkout and a Python 3.11 or later interpreter. The paths below apply to this laptop.

```sh
cd /Users/stuartbond/backintime-audio-delivery-20261113
recovery="$HOME/Library/Application Support/Retrace Candidates/2026-12-07-integrated-live-2612.7.3-recovery"
python3 -B scripts/release_validation/install_live_reader.py status --recovery "$recovery"
```

During an agreed recording restart, quit Retrace normally. Run the install command, then reopen the application in the background. The helper checks the retired process, writers, signatures, exact previous build and recording database metadata. Record the last committed timestamp for each source before quitting and the first persisted timestamp after relaunch. Check both Live and the timeline, including an actual known spoken phrase and its saved audio.

```sh
python3 -B scripts/release_validation/install_live_reader.py install --recovery "$recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```

If the candidate fails after launch, quit it normally and run the rollback check before reopening the previous application. The November app cannot honour a saved privacy hold, a confirmed erasure, or an in-flight audio publication or companion job that uses the newer format. If any is present, the installer keeps the December app in place. Cancelling an unconfirmed hold through Retrace restores rollback eligibility once the other checks pass. An encrypted or unreadable store requires a privacy-aware reader to establish eligibility.

```sh
python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```

The inspector reads only the SQLite metadata needed for this check. A hold can exist solely in a committed write-ahead log. The installer reads that log using its existing shared-memory index and defers rollback when the index is missing. Rollback exchanges the two signed app bundles with the recording database in place.

The updater also supports a signed rehearsal. Supply a retained candidate and its signing receipt to the `rehearse` command. It uses authored SQLite history and temporary copies of the signed apps on APFS. Recording can continue throughout rehearsal and preparation.
