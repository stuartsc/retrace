# Companion worker upgrade

On 8 December the companion installed the speaker-timing repair from `0e3f676`. The quality worker now limits speaker activity to samples present in the recording. Through the installed receiver it completed the previously rejected 10.732-second job and a separate 15-second recording. Each returned all 32 authored words, including “Do not approve the payment”, with exact source identity and one timed speaker turn. The complete quality jobs took 54.7 and 125.9 seconds respectively, including transport and worker startup. Both results were acknowledged. The eight original requests and results retained their content hashes. [Companion repair verification](fixtures/release-validation/companion-install-2612.8.1.json)

Earlier that morning the companion receiver and quality worker were upgraded to the release paired with signed Retrace `2612.7.3`, from source `dcf51c8`. Both services restarted at 11:17 am Brisbane time and reported ready at 11:20 am after checking their models. All eight pre-existing requests and results retained their original content hashes. The new worker processed the three-second authored AAC once through the laptop’s private HTTPS connection, returned timed words with a speaker turn and acknowledged the result. [Installed-service verification](fixtures/release-validation/companion-install-2612.7.3.json)

A second authored recording exposed a speaker-timing error. Whisper placed 32 words within the 10.732-second recording. The speaker model also reported 34 milliseconds of activity wholly beyond the recording’s end. The initial worker rejected the result. Its lease still had 14.95 seconds to run. The same recording padded to a normal 15-second capture window returned all 32 words in a separate private replay. This observation led to the speaker-timing repair above. The companion runs the processing services and has no desktop Retrace recorder.

The recording laptop and the companion each own a separate Retrace Python installation. A read-only inventory on 7 December found the October receiver and worker, eight acknowledged jobs, an approximately 1.18 MB transfer store and its original two LaunchAgents. All five pinned model assets, totalling 3,116,072,012 bytes, matched their content hashes on both Macs. The primary already has the required arm64 CPython 3.11.16 at `/opt/homebrew/opt/python@3.11/bin/python3.11`.

The first clean installation of 99 locked distributions successfully loaded the speech models, then failed when the pinned Outlook WAV reader imported SoundFile. The primary’s versions of SoundFile, CFFI and pycparser add 1,400,106 bytes of wheels. The corrected wheelhouse has 102 SHA-256-verified distributions and occupies 307,960,138 bytes before installation. The runtime's directory name is the SHA-256 of `scripts/audio_worker/runtime-lock.json`. The backup and staging tools handle Retrace service code and launch settings. The existing receiver launcher continues to own its bearer credential.

On the laptop, the corrected runtime loaded the actual offline MLX and diarisation models and recognised the three required words with a clean speaker embedding. The first corrected full probe took 119.29 seconds. The stock command repeated the check in 35.87 seconds from independently frozen source. Both runs used synthetic input with access to Outlook and the network denied. The companion's own pre-install fixture completed in 84.24 seconds on 8 December. [Laptop worker verification](fixtures/release-validation/locked-worker-real-fixture-20261207.json)

During installation the companion’s existing `uv 0.9.8` installed all packages but lacked the lock-verification command. A digest-matched copy of the laptop’s `uv 0.13.9` ran from the private staging directory and verified the offline environment. The companion’s system-wide installation and shared Outlook runtime retained their previous versions. Its two LaunchAgent entries were symlinks to an exact, private October release. The updater now checks the opened file, its size, ownership, permissions and pinned digest, and checks the link and target identities again after reading. Both October configuration files and their versioned directory remain available for rollback.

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
3. With both agents stopped, publish the two verified proposed plists in the new private versioned launch directory. Atomically swap each managed LaunchAgent symlink to its corresponding new file. Preserve the original versioned target and rollback link destination. Bootstrap the receiver and worker via `launchctl bootstrap gui/<uid> <plist>`. Their previous release and two verified original plists supply rollback. These backups contain service configuration only. The existing credential remains in its original location.
4. Verify the existing authenticated `/v1/audio-worker` route returns `ready`, the worker heartbeat is fresh, both LaunchAgents are running the frozen release, and the prior acknowledged records remain readable. An authored, approved remote job must receive a lease and a valid result before counting hosted inference as working. Production voice naming still requires the held-out precision and recall evaluation.
5. If startup fails, stop both new agents as above and inspect the retained ledger read-only. Restore the verified original plists only when the prior V2 database contract still applies, no newer work is active and no erasure has been accepted. The first confirmed erasure durably raises the receiver ledger to V3. Restoring an October receiver or an old transfer database after that point would break privacy guarantees. Keep the service stopped until a compatible receiver is available. No recording or transfer database is copied back during rollback.

## December 30 handoff for the supervised speech worker

The original December 7 inventory above is historical. For a pair already on
`c7414786fe0ab65ed48e49540970bd559e9da14e66d9d5a4dd04cfde0c63ea95`,
pass that exact digest to `prepare --predecessor`. Prepare checks seven
changed modules, the existing launcher, both agent files and the unchanged
runtime. This step creates proposals and rollback material only. Reproduce
both capsule digests and verify the current archive inventory separately.

For both the forward switch and rollback, close the listener and prove the old
process has exited. Confirm the previous job inventory still consists entirely
of acknowledged deliveries, with no outstanding grants, uploads or privacy work.
Stop the worker and verify its PID has exited. Hold the context manager in
`scripts/release_validation/stage_companion.py` around the entire pair of link
changes and verification, after validating the exact starting targets. Use
`with stage_companion.drained_service(service_root):` for the forward change.
This acquires the exclusive inference lock, checks the queue read-only and
refuses an outstanding process group, even if there is no running job.
Exit the context before starting the worker. Confirm full offline readiness
and the new heartbeat before opening admission.

If the new receiver may have opened, first verify no new delivery was
accepted. Keep the new services in place for investigation if admission is
open or inventory changed. With both agents stopped, use
`with stage_companion.drained_service(service_root, rollback=True):` around
a rollback to the verified predecessor. This additionally requires a readable
owner table. If startup failed before admission and before creation of that
table, use the forward drain check with the original unchanged inventory.
Never remove the owner row by hand. The worker may clear it only after it has
confirmed that the old process group has exited. The queue also blocks the
previous worker's bulk reset of running work while an owner is outstanding.
