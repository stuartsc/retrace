# Live context acceptance measurements

This tool prepares **observations, not installed acceptance**. It does not start
Retrace, activate rules, change settings, open a microphone, request permissions,
run models, or communicate over a network. Collection is explicit and local.
The collector has not been run against the candidate as part of its unit tests.

`cpu.py` requires Python 3.10+ and macOS for collection. Tests and reports use only
the Python standard library and the system `/bin/ps` fallback described below.
No `sudo`, process argument or environment dumps,
recorded text, database contents or audio are collected.

## CPU collection

Use the **installed, signed candidate**, after its capture and playback checks.
Keep that exact executable unchanged across all four arms. Record a private
protocol document with the build hash, capture/audio settings, rules/aliases,
resource mode, power/thermal conditions, input device, workload, backlog,
companion state and evidence that other speech clients are quiet. Freeze the
common configuration; the intended difference is listener disabled/enabled.
Use separate SHA-256 hashes for the common configuration and environment.
These hashes identify operator-supplied records; the tool cannot verify them.

Run **A–B–B–A**, where A has the phrase listener disabled and B has the same
configured rule enabled through its visible Settings control. Give each arm
one minute to settle, then measure at least five minutes. Perform the same
authored speech and foreground actions in each arm. Finish all builds and
other heavy development work before starting. Do not combine sleep/wake,
input switching, offline recovery or cold model setup with the steady-state
comparison; give those separate receipts.

Example for A1 (replace the literal placeholders with recorded SHA-256 values):

```sh
python3 scripts/live_context_acceptance/cpu.py collect \
  --arm baseline --sequence 1 --seconds 300 --interval 1 \
  --protocol-id live-context-acceptance-01 \
  --build-sha256 BUILD_SHA256 \
  --matched-config-sha256 COMMON_CONFIGURATION_SHA256 \
  --environment-sha256 ENVIRONMENT_SHA256 \
  --output /private/tmp/retrace-cpu-A1
```

Repeat with `enabled/2`, `enabled/3`, `baseline/4` and fresh output paths. The
output directory must not exist. It is created as 0700, with complete 0600 JSON
files published atomically without overwriting any existing file. Parent
directories must already exist. Interrupted collection retains available raw
samples and marks the run incomplete; it cannot pass comparison.

Each run is bounded to 1–600 requested seconds, 1–5 second sample intervals,
65,536 enumerated PIDs and 256 retained processes per sample. Sampling reads
native `libproc` cumulative user/system CPU counters and process start identity.
Schema 3 records the original Mach ticks and the host's timebase. It converts
ticks to nanoseconds as `ticks × numerator ÷ denominator` and checks that
conversion when reading the report. The separate `ps` path already measures
centiseconds. Older native samples lack the timebase, so their native CPU
percentages are unknown and a comparison involving those runs is inconclusive.
The kernel boot-session UUID and the monotonic clock identify the observation.
Collection requires a readable boot identity.
The original and final executable hashes, Mach-O UUID and each running Retrace
image UUID prevent a replaced bundle from being mistaken for the loaded build.
CPU is **100 × CPU seconds / elapsed monotonic seconds**, as a percentage of one
core. It is not divided by the Mac's number of cores.

Some root-owned audio/ANE helpers deny native resource and task-info reads.
For already-classified helpers only, the collector may make **one** `/bin/ps`
call per sample, with at most 32 numeric PIDs and only `pid`, `lstart` and `time`
fields. It uses no shell, a fixed C locale/UTC timezone, an 8 KiB output bound
and the remaining portion of a 500 ms sample deadline. Paths are rechecked
through the native API after the call. Retrace itself and unidentified processes
never use this fallback. Denied, changed, missing or timed-out processes remain
explicit failures; no elevated permissions are requested.

Fallback records retain the UTC birth second as identity and label CPU as
`ps_time_centiseconds`: **10 ms CPU display resolution and one-second birth
resolution**. A same-PID restart within one second cannot be ruled out from
these fields. Therefore any fallback observations make acceptance inconclusive,
even when all attestations are supplied. They improve observed helper coverage,
not precision or proof of attribution. Quantized CPU is an estimate rather than
a strict lower bound; the report discloses display resolution by category.

Only the exact Retrace executable and named helpers beneath Apple's system
paths are retained. Categories are Retrace, local speech helpers, shared speech
services, shared audio (`coreaudiod`), and shared ANE services. The collector's
own CPU and its `ps` child CPU are reported separately. Process names, PID/start identities and numeric
counters are retained; unrelated executable paths are discarded immediately.
Load average supplies context, **not whole-host CPU or ANE utilization**.

The helper inventory is explicit in `SPEECH_NAMES` and `SHARED_NAMES`. Verify it
against the actual macOS SpeechAnalyzer run before acceptance. A newly introduced
helper can be absent from the inventory. Process lifetimes wholly between two
samples cannot be measured; checking or attesting this requires independent
process-lifecycle evidence. Do not simply set an attestation to true because a
run looks quiet. A process appearing/disappearing, PID reuse, denied reads,
unclassified processes, counter resets, long scans, sampling gaps and missing
Retrace all make coverage incomplete. Partial totals omit unknown CPU, including
when a helper exits before its final CPU counter can be read; quantized fallback
observations can also differ from true CPU by their display rounding.
If a cumulative counter decreases, the process's entire PID/start-identity series
is excluded from CPU totals and listed in `excluded_cpu_series` with unknown CPU.
This also applies across missing samples. A later rebound cannot count old CPU
twice; other valid processes remain measured.

## Comparison and attribution

Create a private `attestation.json` after reviewing the four runs and the
protocol. Leave a field false or unknown unless supporting evidence exists:

```json
{
  "matched_configuration_verified": false,
  "environment_matched": false,
  "other_speech_clients_quiet": false,
  "helper_inventory_verified": false,
  "no_sampling_invisible_helper_lifetimes": false,
  "no_unrelated_heavy_work": false,
  "measurement_protocol_verified": false,
  "shared_services_attribution": "unknown"
}
```

```sh
python3 scripts/live_context_acceptance/cpu.py compare \
  /private/tmp/retrace-cpu-A1/run.json /private/tmp/retrace-cpu-B1/run.json \
  /private/tmp/retrace-cpu-B2/run.json /private/tmp/retrace-cpu-A2/run.json \
  --attestation /PRIVATE/PATH/attestation.json \
  --output /private/tmp/retrace-cpu-comparison
```

Comparison weights each arm by observed duration. It reports both the
comparison's shared kernel boot session and the observation windows. Runs must
occur strictly in sequence order without overlapping scans; sequence labels
alone cannot establish A–B–B–A. Cross-boot runs, different monotonic clock
implementations, reordered observations and even matching sample midpoints
with overlapping scan edges make the result inconclusive.

The report includes both the
Retrace-plus-speech change and the change including all measured shared services;
the larger is checked against **five additional percentage points**. Decreased
unrelated shared activity cannot conceal an app/helper regression. Shared
services remain separately visible: ambiguous attribution, missing coverage,
unverified conditions, mismatched builds/configuration/environment, an incorrect
sequence or a short run makes the CPU result **inconclusive**, regardless of the
number. `shared_services_attribution: "unambiguous"` is an explicit operator
attestation, not a conclusion computed from process names. Keep the supporting
evidence with the protocol. If attribution cannot be established, retain the
inconclusive result; never subtract a guessed share of `coreaudiod` or ANE CPU.

`within_target` covers only the CPU comparison. Physical acknowledgement and
foreground latency remain `not_measured`, and overall acceptance remains
`not_established`. The broader 20% CPU goal requires its own measurement.

## Physical acknowledgement timing

Use at least 60 **physical microphone utterances**, including ordinary speech,
quiet speech, chunk-crossing phrases, two genuinely repeated utterances and
near misses. File-fed recognition is a separate functional fixture.

For every utterance retain: run/trial ID, rule revision, native source-store and
recording-generation identity, original PCM sample range/sample rate, independent
phrase start/end annotation, resulting marker ID/revision/status, durable-save
receipt and first visible acknowledgement receipt. Preserve misses, duplicate
markers, withdrawn provisional matches and unavailable timestamps in the result.

The measured interval is **physical phrase completion to the first presented
visual acknowledgement of its already-durable marker**. Choose one auditable
timebase:

1. Instrument the existing microphone session's original sample timing and
   calibrated host-clock conversion, durable save completion and actual visible
   presentation on the same monotonic clock. Preserve calibration uncertainty,
   clock discontinuities and the original AAC used to independently locate the
   phrase end. Do not infer an exact phrase end from an entire sentence time.
2. Alternatively use a continuous external audio/video recording that includes
   both the physical utterance and the display. Establish and document the
   recorder's audio/video synchronization error, independently annotate the
   audible phrase end and first display frame, and join the visible marker to
   its durable save receipt. Frame interval plus synchronization uncertainty
   belongs in the result. An uncalibrated phone video is insufficient for a
   tight pass near the threshold.

Do not use approximate wall-clock recording origins, transcript save time,
tool-call duration, polling time or computer-control round trips as substitutes.
Keep durable-save latency separate from visible acknowledgement latency.
Report nearest-rank p95 (`ceil(0.95 × N)`, one-based), sample count, timing
uncertainty, and all failure counts. Require the upper uncertainty bound of the
physical visible p95 to be **at most three seconds**. An unacknowledged utterance
does not disappear from the denominator: treat it as an unbounded latency and
report the failure separately. Delayed recovered markers may pass correctness
while failing quick acknowledgement. Near misses must not create markers.

## Foreground responsiveness

For each matched A/B arm collect at least 40 completed examples of each agreed
action: timeline navigation, interval search, exact screenshot/OCR selection
and speaker-turn selection. Keep the same material and warm/cold policy.
Start at actual native input dispatch and stop at the frame presenting the
requested result or a truthful terminal state. Use an in-app monotonic tracing
boundary or calibrated external high-frame-rate observation. Do not measure
the automation command round trip. Keep cancelled, failed and timed-out
actions visible; do not discard them to improve p95.

Report per-action nearest-rank p95 with uncertainty and trial counts. Enabled
p95 must be no more than **1.10 × matched baseline p95**. Baseline zero or
unresolved timing uncertainty cannot establish a pass. This script does not
manufacture these receipts; add them to the private protocol once measured.

## Offline validation

```sh
python3 -m unittest discover -s scripts/live_context_acceptance -p 'test_*.py' -v
```

Tests use authored counters and private temporary files. They cover PID reuse,
process exits, unreadable counters, sampling gaps, build changes, mixed arms,
cross-boot and overlapping/reordered runs, counter resets and rebounds,
fixed-field fallback parsing, PID/path checks, timeouts and precision disclosure,
shared-service contamination, one-core aggregation and atomic no-overwrite
artifacts. Passing them verifies the tool's logic, not candidate performance.

## Three one-hour dual-source comparisons

Use `dual_source.py` for the always-on transcription release. It records whatever the Mac actually does during each arm. The earlier `cpu.py` listener experiment uses its own four shorter runs.

1. Freeze the matched work and environment in a local protocol file before collection. Include the spoken and playback programme, input/output routes, microphone and Mac-audio settings, screen workload, power mode, companion state and foreground task. Keep other speech clients and heavy jobs consistent. Use a functioning baseline and the exact candidate on the same M1 Max. Compute the file’s SHA-256 for `--protocol-sha256`. For two settings of one binary, also give each arm’s separate settings fingerprint with `--configuration-sha256`.
2. Run each pair with both tracks already recording. Start the normal Retrace process with zero Timeline opens since launch. During each measured hour, perform the same number and pattern of genuine Timeline opens. Twenty opens, spaced about three minutes apart, qualifies. The check accepts 20 through 200 in multiples of five and verifies that the native percentile covers precisely those events. No interaction is generated by the collector.
3. Supply the path of the active recorder’s context database to verify capture. A missing or unreadable catalogue produces an incomplete observation. The reader selects only new audio sample ranges and host-clock anchors committed during this run. It allows 20 seconds for the final AAC windows to commit. The report contains counts for each source. It does not contain speech, recordings, file paths or sample identities.
4. Collect each arm in a new private output directory. Alternate run order between pairs to distribute warm-up effects. After the six hours, compare the six `run.json` files.

```sh
python3 scripts/live_context_acceptance/dual_source.py collect --pair 1 --arm baseline \
  --protocol-sha256 "$PROTOCOL_HASH" --context-db "$CONTEXT_DATABASE" --output "$RUNS/baseline-1"
python3 scripts/live_context_acceptance/dual_source.py collect --pair 1 --arm candidate \
  --protocol-sha256 "$PROTOCOL_HASH" --context-db "$CONTEXT_DATABASE" --output "$RUNS/candidate-1"
# Repeat with --pair 2 and --pair 3 and new output directories.
python3 scripts/live_context_acceptance/dual_source.py compare \
  "$RUNS"/baseline-{1,2,3}/run.json "$RUNS"/candidate-{1,2,3}/run.json --output "$RUNS/comparison"
```

**What the measurements cover**

- **CPU and memory.** Five-second samples record cumulative CPU and simultaneous physical footprint from the kernel for Retrace, its descendants, and the identified Apple speech, shared audio and ANE services. The report includes per-group observations, one-core CPU percentages and the highest simultaneous sum of footprints. That sum is an estimate of combined physical memory with possible shared-page accounting. Peaks between samples can go unseen. Missing native counters, an unclassified process, an image mismatch or inventory churn leave the comparison inconclusive. The result retains the individual process groups it could measure. Known shared services include work from other clients on the same host.
- **Energy.** The Apple Silicon laptop’s battery controller supplies accumulated whole-system load and sample count. Their deltas give the average reported milliwatts over each sensor interval. The collector measures the elapsed time of each refresh and reports average system watts over the covered period, including the display and other applications. It discards the first refresh interval, requires at least two more updates and requires coverage of at least 97% of each hour. Plug, battery, display and background workload belong in the matched conditions. The collector uses the `SystemLoad` counter. It does not use charger capacity or attribute whole-system energy to Retrace. [Apple Silicon telemetry fields](https://github.com/ytomasch/macwatt)
- **Foreground latency.** Retrace measures time to showing the Timeline window on the main thread. A read-only, process-filtered macOS log stream observes the genuine visible-window events and Retrace’s matching percentile report. It measures application window presentation. It does not establish physical display scanout or speech-to-caption latency. A pre-existing, truncated or incomplete rolling sample window supplies no p95.
- **Continuous recording.** Each track must span the entire measured interval within a single native recording continuity. Integer sample ranges remove the five-second overlap, and the native clock map binds both ends to the machine’s sleep-aware clock. Unsupported builds or sources without clocks cannot confirm continuous recording. A source switch or a dropped range requires another matched run.
- **Decision.** Each of the three pairs must independently meet the 10% allowance on both CPU totals, peak sampled physical memory, system load and foreground p95, with both tracks continuous. No ratio can hide a worse pair through averaging. A shorter smoke run, missing evidence or mismatched protocol gives `inconclusive`. Run a brief read-only smoke with `--seconds 3` and omit `--context-db` to avoid opening any recording store.

On 7 December 2026 a three-second observation of the installed app on the M1 Max read real CPU counters and correctly declined a complete helper footprint and foreground p95. No recording store was opened. A separate 75-second passive observation saw the power controller’s cumulative load and count advance. Neither observation establishes candidate performance.
