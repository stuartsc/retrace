# Companion worker upgrade

The recording laptop and the companion each own a separate Retrace Python installation. The existing receiver and worker on the primary Mac still use the October release. A read-only inventory on 7 December found eight acknowledged jobs, an approximately 1.18 MB transfer store and its original two LaunchAgents. All five pinned model assets, totalling 3,116,072,012 bytes, matched their content hashes on both Macs. The primary already has the required arm64 CPython 3.11.16 at `/opt/homebrew/opt/python@3.11/bin/python3.11`.

The first clean installation of 99 locked distributions successfully loaded the speech models, then failed when the pinned Outlook WAV reader imported SoundFile. The primary’s versions of SoundFile, CFFI and pycparser add 1,400,106 bytes of wheels. The corrected wheelhouse has 102 SHA-256-verified distributions and occupies 307,960,138 bytes before installation. The runtime's directory name is the SHA-256 of `scripts/audio_worker/runtime-lock.json`. The backup and staging tools handle Retrace service code and launch settings. The existing receiver launcher continues to own its bearer credential.

On the laptop, the corrected runtime loaded the actual offline MLX and diarisation models and recognised “blue proposal draft” with a clean speaker embedding. The first corrected full probe took 119.29 seconds. The stock command repeated the check in 35.87 seconds from independently frozen source. Both runs used synthetic input with access to Outlook and the network denied. The remote worker still needs its own fixture run after preparation. [Worker receipt](fixtures/release-validation/locked-worker-real-fixture-20261207.json)

## Build and verify the release

From the repair checkout, run the following with Python 3.11 or later. Supply an owned, mode-0700 output directory. The build reads the specified commit directly through Git. A provisional capsule made with `--working-fixture` can be used for private loopback testing. The primary preparation command rejects that capsule.

```sh
python3 -B scripts/release_validation/stage_companion.py build \
  --commit "$source_commit" --output "$capsules_dir"
python3 -B scripts/release_validation/stage_worker_wheels.py \
  --store "$wheelhouses_dir" --plan
python3 -B scripts/release_validation/stage_worker_wheels.py \
  --store "$wheelhouses_dir"
```

The wheel planner selects SHA-pinned distributions compatible with CPython 3.11 and macOS 15 Apple Silicon. It checks the byte budget before downloading. The fetcher verifies the reported length and SHA-256 before publishing each file.

After release selection, transfer the printed capsule directory, its respective wheelhouse and the two validation scripts `stage_companion.py` and `verify_signed_bundle.py` to a new private directory under the primary’s existing `~/retrace-services/companion/staging/`. Retain both digest directory names. Use the existing SSH host key for the fully qualified tailnet host. This transfer contains program files and public wheels. Set the following shell variables on that host to the staged paths.

```sh
PYTHONPATH="$capsule/scripts" /opt/homebrew/opt/python@3.11/bin/python3.11 \
  -BsP -m audio_worker.prepare_runtime \
  --python /opt/homebrew/opt/python@3.11/bin/python3.11 --wheelhouse "$wheelhouse"
PYTHONPATH="$capsule/scripts" HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 \
  "$locked_python" -BsP -m audio_worker.readiness --outlook "$HOME/outlook"
"$locked_python" -B "$staging_tools/stage_companion.py" prepare \
  --capsule "$capsule" --expect "$capsule_sha"
```

Readiness runs the three-second authored clip under the actual worker. It must return zero. The final command revalidates the capsule bytes, the two existing plist hashes, and the known deployed launcher. It copies that same launcher into a new release and writes original and proposed launch settings under `~/retrace-services/companion/receipts/upgrade-<capsule-sha>/`. Preparation preserves the current handlers, gateway routes, data and credentials.

## Restart and rollback

1. Check the worker is idle, that the companion reports no running jobs and the staging preflight still has at least 20 GiB free. Record the eight acknowledged rows or the newer aggregate and hashes of the installed launch settings. Check the new worker's fixture completed on this particular Mac. The private laptop rehearsal is separate.
2. In the agreed service window, unload the receiver first to close admission and then the worker using `launchctl bootout` with their existing `gui/<uid>/com.retrace.companion-receiver` and `com.retrace.companion-worker` services. Wait for the worker process group to exit and for the inference lock to be free. Keep the transfer database and archived jobs in place.
3. With both agents stopped, replace each original LaunchAgent plist with the matching proposed plist by a same-directory atomic rename. Bootstrap the receiver and worker via `launchctl bootstrap gui/<uid> <plist>`. Their previous release and two verified original plists supply rollback. These backups contain service configuration only. The existing credential remains in its original location.
4. Verify the existing authenticated `/v1/audio-worker` route returns `ready`, the worker heartbeat is fresh, both LaunchAgents are running the frozen release, and the prior acknowledged records remain readable. An authored, approved remote job must receive a lease and a valid result before counting hosted inference as working. Production voice naming still requires the held-out precision and recall evaluation.
5. If startup fails, stop both new agents as above and inspect the retained ledger read-only. Restore the verified original plists only when the prior V2 database contract still applies, no newer work is active and no erasure has been accepted. The first confirmed erasure durably raises the receiver ledger to V3. Restoring an October receiver or an old transfer database after that point would break privacy guarantees. Keep the service stopped until a compatible receiver is available. No recording or transfer database is copied back during rollback.
