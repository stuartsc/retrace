# Live conversation delivery

3 December 2026

The first release must show words from the microphone and permitted Mac audio
while recording continues. A broken quality worker or a long transcription
queue must not delay either preview. Speaker-labelled history follows as a
separate release. Privacy erasure and storage reclamation have a third switch.
Floating captions, vocabulary hints and alternate room-tone codecs can follow.

The current target supersedes the November five-second target below. Measure
speech onset to the first visible words for each source at p95 under two
seconds with 500 pending recordings and a failed quality worker. Report missing
previews and cold, warm, rollover and fallback cases separately. Check eligible
saved drafts become searchable within two seconds of recording commit.

Baseline on branch `repair/audio-delivery-20261113` at `c19fbbd`, with build
`2611.13.2` installed:

- The microphone already feeds Apple's in-memory recogniser with partials
  enabled. The Live view waits for an actor's cached queue status before
  publishing the draft, and its initial visibility waits for history validation.
- Production audio-session wiring uses the default refusal for Mac audio.
  Both sides of a conversation need independently observable capture, durable
  save and text state, including an explicit privacy-blocked outcome.
- The paced, authored microphone test was run headlessly against the existing
  debug test bundle on 3 December. XCTest reported `supported` for the required
  assets and skipped the test. It produced no latency or accuracy measurement.
  The November interpreter trial measured about four seconds to first words
  and misheard “approve”. It did not measure first paint under Retrace's identity.
- Track onset, recogniser append, first partial and visible presentation on a
  common continuous clock. Measure recognition errors, durable backlog and
  worker readiness independently. Source checks, signed installation and Mac
  acceptance each need their own result.

## Source and headless verification

The repair branch now sends microphone and permitted Mac-audio samples to separate
on-device preview sessions. Native presentation times, capture callback times,
recogniser appends and partials remain distinct. The Live conversation subscribes
to partials without waiting for saved recordings or screen history. An onscreen
text draw acknowledges presentation. Native Mac-audio capture requires its
permission and exclusion checks to succeed. Each original recording is written
before the secondary echo-analysis queue receives the packet.

The quality worker has a separate readiness endpoint and an isolated, offline
runtime. It checks package versions, model and embedding identity and an authored
inference fixture before taking work. A 500-recording private queue exercised
fault reporting, recent speech priority and a reserved turn for older work.
The fixture for the readiness endpoint used an authenticated loopback connection.
Neither managed machine has been provisioned by this change.

At `a569bc5` the clean debug run executed 1,840 tests, skipped 22 and found two
failures. The UI fixture let screen history return while asserting all history
was blocked. The marker fixture needed a private storage directory. Once fixed,
it exposed a real failure when the user's acknowledgement sound was enabled.
The provisional chime opened the playback gate before the utterance endpoint could
settle the marker. The marker now updates visually on the partial, then chimes on
confirmation. At `d1d0392` the focused run executed 56 tests, skipped one and
recorded zero failures. The clean optimised build at `1e8e4aa` passed.

The signed headless preview identity found Australian English in the locale
catalogue. The exact timed module returned `supported`. It admitted zero
utterances and the harness has no onscreen drawing surface. A physical latency
percentile, speaker-naming calibration, open-speaker/route checks and matched
M1 Max energy measurements remain outstanding. The installed application is
still build `2611.13.2`.
