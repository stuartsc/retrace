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
  enabled. The Live view waits for a database-backed preparation read before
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
