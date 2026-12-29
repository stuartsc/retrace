# Held-out public speaker matching

Retrace's quality worker reads public recordings through its normal diarisation, clean-span embedding and Outlook matching code. This experiment measures how often that code can attach the correct pseudonymous label or abstain on an unfamiliar voice. It uses the pinned 256-dimensional WeSpeaker model and Outlook's existing 0.55 and 0.65 cosine cut-offs. The cut-offs were fixed before inference. A cosine score is a similarity measurement. The report gives the fraction of actual correct identities among the claims at each cut-off.

## Recordings

There are two enrolled Australian men and two previously unseen English men from the same studio corpus. The two Australian speakers each contributed three separate enrolment recordings, using prompts 002, 004 and 006. Test recordings never contribute to an enrolment centroid. Other files from the existing Australian sentence benchmark supply 17 held-out Australian recordings. Twelve new studio recordings supply the unfamiliar voices. The two negative controls were selected using the publisher's speaker metadata, microphone, recording size and archive availability before running any recognition. The [split](public_speaker_sources.json) and [Australian source manifest](public_audio_sources.json) pin the source bytes.

Each silence-trimmed file is one independently identified speaker reading a sentence. Its whole decoded duration determines eligibility. Thirteen enrolled recordings are longer than three seconds. Nine of the twelve unknown recordings also exceed three seconds. Natural pauses within the read remain part of its duration. There is no independent annotation for individual syllable boundaries. A separate test temporarily withholds each Australian reader from the library and scores that reader's 17 combined test recordings against the other Australian reader alone.

The production worker provides its timed speaker turns and a voice embedding for each usable clean span. The experiment scores those turns before Retrace aligns words or suppresses overlapping labels for display. A turn can earn a match even if no labelled words reach the interface. A clean embedding from each usable enrolment file contributes to its speaker's mean. Outlook loads each centroid from a temporary two-person library using its real model-ID, dimension and normalisation checks. The same enrolments serve all three conditions.

- **Studio** uses mono 16 kHz signed PCM decoded from the publisher's first studio microphone.
- **8 kHz telephone simulation** filters to 300–3400 Hz and round-trips G.711 mu-law at 8 kHz.
- **16 kbps VoIP simulation** encodes mono Opus in voice mode and decodes it back to mono PCM.

The three conditions reuse the same speakers and words. Report them separately. Physical headset, Bluetooth, conferencing and room-microphone recordings with consenting enrolled speakers require their own evaluation.

## Reproduce on the Mac

Use the locked arm64 quality-worker Python, FFmpeg and the cached model files. The source argument can point to a code-only Outlook checkout with the pinned `voice_match.py` and `retrace_diarizer.py`. Only those files are copied into the private environment. The input preparation fetches 6,542,614 compressed bytes from the University of Edinburgh archive using bounded requests. An optional `--media-cache` accepts previously fetched FLACs after checking every SHA-256.

```sh
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=scripts python3 -m unittest discover -s scripts/speech_accuracy -p 'public_speaker_tests.py' -v
worker_python=$(PYTHONPATH=scripts python3 -c "from audio_worker.readiness import locked_runtime; print(locked_runtime()[0] / 'bin/python')")
"$worker_python" -B scripts/speech_accuracy/public_speaker_eval.py --outlook-code ~/outlook
```

### Compare enrolment audio at a fixed threshold

Run the same command with `--enrolment-mode studio-plus-phone` to test whether a phone-quality copy of each training utterance improves matches on narrowband calls. Both runs use the original 0.65 match and 0.55 suggestion thresholds. The test recordings and their three transport conditions stay the same. Use the same pinned worker, model, matcher, runtime and corpus manifests for both runs.

The paired test uses only the six designated enrolment recordings. It derives a clean studio vector and a simulated 8 kHz telephone vector for each one. The experiment stops if either is unusable. Each speaker still contributes just three independent utterances, with six equally weighted vectors in the temporary reference library. A phone-quality copy cannot enlarge the independent test set. This switch cannot change a live voice library, enable profiles or authorise automatic names.

Inference runs at lowered priority with one Torch thread, offline through the production quality worker. During inference macOS denies network access and access to Outlook's real data directory and the default Retrace recording store. The program checks 20 GiB of free space, removes its private audio and enrolments on exit and emits an aggregate JSON report. Only the temporary two-person library receives enrolments.

For the matched comparison, use the [original worker and evaluator](https://github.com/stuartsc/retrace/tree/2186abf3051e660de420d2afed4c66fd1bfe74d4) and then the [corrected worker with the same evaluator](https://github.com/stuartsc/retrace/tree/dcf51c81ab0909f9a4324fd7b08d2f5bc26f0a43). A focused checkout also needs `scripts/retrace_companion/runtime-pins.json`. The worker verifies the digest of that file at startup.

**How to read the counts.** Open-set precision divides correct identity claims by all distinct identity claims on enrolled turns longer than three seconds and on unfamiliar voices of any duration. The report counts claims on four shorter enrolled turns separately. Eligible enrolled recall counts correct identities across every clean enrolled turn over three seconds, including turns on which the worker abstained. Supported recall also requires the correct identity alone to cover at least half the turn. One wrong name anywhere on an unknown turn counts as a false claim. [Scoring method](README.md)

## 7 December 2026 investigation

The original worker rejected nine of the 29 test recordings in each of the three conditions. These were the same six enrolled and three unfamiliar utterances across all conditions. On a separate diariser run, the first rejection produced one timed turn and a 1 × 256 aggregate containing a non-finite value. That example also had no clean span long enough to embed. The worker treated the unusable aggregate as a failure of the entire recording, including its recognised words. The repaired worker keeps the timed turn and independently checks the voice embedding from any eligible clean audio. [Worker correction](https://github.com/stuartsc/retrace/commit/dcf51c81ab0909f9a4324fd7b08d2f5bc26f0a43)

A separate fresh-process replay of another rejected public clip returned eight timed words, one speaker turn and one valid clean voice embedding. The empty reference library left the turn anonymous. [Single-recording evidence](../../docs/fixtures/release-validation/quality-missing-speaker-20261207.json)

The repaired worker completed all 29 recordings in each condition. Five of the nine previously rejected files provided a usable clean voice embedding on each route. Every eligible enrolled clip and every unfamiliar clip returned a timed speaker turn. A separate replay from the frozen original source reproduced its first-run counts at both thresholds on every route. The table shows how many of the 13 eligible enrolled clips received the correct identity. Each correct result also covered at least half the clip. [Measured counts and source fingerprints](../../docs/fixtures/release-validation/public-speaker-matching-20261207.json)

| Public audio condition | Original at 0.65 | Repaired at 0.65 | Repaired suggestions at 0.55 |
|---|---:|---:|---:|
| Studio | 11/13 | 13/13 | 13/13 |
| Simulated 8 kHz telephone | 3/13 | 3/13 | 12/13 |
| Simulated 16 kbps VoIP | 11/13 | 12/13 | 13/13 |

On the repaired worker, precision at 0.65 was 13/13 for studio, 3/3 for telephone and 12/12 for VoIP. Neither threshold produced a false identity on the 12 unfamiliar clips in any condition. The separate Australian leave-one-speaker-out check produced zero false matches in 17 clips per condition. Among scores from 0.55 to below 0.65, nine telephone suggestions and one VoIP suggestion were correct. Studio produced no claims in that band. Of the four short enrolled clips outside the gate, one per condition had a suggestion at 0.55. At 0.65, one short clip had a claim in studio and VoIP and zero did on telephone.

Automatic naming remains disabled. With the high cut-off, ten of 13 eligible telephone clips lacked a correct identity. Two enrolled and two unseen speakers from one studio cannot establish the required 98% precision and 75% recall on real calls. Meeting the gate still requires a broader held-out population, physical input routes and a check of which names reach the saved words.

## 30 December 2026 paired comparison

The current worker reproduced the 7 December results on the companion Mac. The control used the original three studio samples for each person. A second experiment added a telephone simulation of each **reference** recording to that person's average. Each speaker still contributed only three independent readings. The two runs used the same model, matcher, thresholds and held-out audio. No personal voice samples or active profiles were used. [Aggregate results and fingerprints](../../docs/fixtures/release-validation/public-speaker-matching-20261230.json)

| Held-out condition | Correct at 0.65 with studio references | Correct at 0.65 with paired references | Correct at 0.55 with paired references |
|---|---:|---:|---:|
| Studio | 13/13 | 12/13 | 13/13 |
| Simulated 8 kHz telephone | 3/13 | 12/13 | 13/13 |
| Simulated 16 kbps VoIP | 12/13 | 12/13 | 13/13 |

With paired references, 12 of 12 claims at 0.65 were correct for each condition. At both thresholds there were zero false claims across 12 unfamiliar recordings and zero in the 17-recording leave-one-reader-out check per condition. For both reference sets the worker detected nine unusable aggregate vectors per condition. It recovered five through independent clean samples. Every eligible and unknown recording returned a timed turn, which can still be unnamed.

The gain on telephone speech cost one studio match. Keep automatic naming disabled. Two enrolled voices and two unseen voices are too few to validate new profiles or the required 98% naming precision and 75% recall on real routes. Labels reaching the reader, Bluetooth calls and simultaneous speakers remain untested by this experiment.

To reproduce, use the [paired evaluator](https://github.com/stuartsc/retrace/commit/30a9d21599a9e63c68e93ecb753bd82f05c85973) in the isolated worker runtime with the same verified media cache. Run once with `--enrolment-mode studio-plus-phone` and once with `--enrolment-mode studio`. Compare the enrolment counts and the held-out, model, worker and matcher fingerprints before comparing rates.

The CSTR VCTK 0.92 corpus is credited to Junichi Yamagishi, Christophe Veaux and Kirsten MacDonald, University of Edinburgh, 2019, under CC BY 4.0. This experiment decodes, resamples and applies the two transport simulations. Published material contains only source metadata, test code and aggregate counts. [Corpus and attribution](https://doi.org/10.7488/ds/2645) · [Licence](https://creativecommons.org/licenses/by/4.0/)
