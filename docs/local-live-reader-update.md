# Local Live conversation update

On 7 December 2026, the signed Live reader from source `5b2083c` was prepared as local build `2612.7.1` alongside the running November build `2611.13.2`. Preparation took about 69 MiB of disk and completed while recording remained open. The installer keeps both complete signed applications on the same volume. Developer ID, hardened runtime, entitlements and the designated signing requirement matched the installed app. This clean optimised build took 560 seconds. Its executable hash is recorded separately from the previous build of the same source. [Signing receipt](fixtures/release-validation/local-reader-2612.7.1-signing.json)

A private APFS rehearsal installed the actual signed pair, retried installation, restored the previous app and retried rollback. An authored SQLite recording retained its inode, timestamps, bytes and readable text. The old companion catalogue identity query and its V1 schema continued working with the added search tables. All six installer checks passed. A separate HFS+ rehearsal found that filesystem refused directory exchange. Preparation now detects that before a recorder is asked to quit. Installed speech latency, screen permissions and capture continuity still require observations after the live update. [Rehearsal receipt](fixtures/release-validation/local-reader-2612.7.1-rehearsal.json)

## Operating the prepared update

Use the repair checkout and a Python 3.11 or later interpreter. The paths below apply to this laptop.

```sh
cd /Users/stuartbond/backintime-audio-delivery-20261113
recovery="$HOME/Library/Application Support/Retrace Candidates/2026-12-07-live-reader"
python3 -B scripts/release_validation/install_live_reader.py status --recovery "$recovery"
```

During an agreed recording restart, quit Retrace normally. Run the install command, then reopen the application in the background. The helper checks the retired process, writers, signatures, exact previous build and recording database metadata. Record the last committed timestamp for each source before quitting and the first persisted timestamp after relaunch. Check both Live and the timeline, including an actual known spoken phrase and its saved audio.

```sh
python3 -B scripts/release_validation/install_live_reader.py install --recovery "$recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```

If the candidate fails after launch, quit it normally, run the rollback and reopen the previous application. Repeating either operation verifies which of the two signed apps is already installed.

```sh
python3 -B scripts/release_validation/install_live_reader.py rollback --recovery "$recovery" &&
  /usr/bin/open -g /Applications/Retrace.app
```

The allow-list covers this specific native V23 build pair. A future update needs its own schema, media and historical read checks.
