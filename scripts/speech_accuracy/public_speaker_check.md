# Held-out public speaker matching

Retrace's quality worker reads public recordings through its normal diarisation, clean-span embedding and Outlook matching code. This experiment measures how often that code can attach the correct pseudonymous label or abstain on an unfamiliar voice. It uses the pinned 256-dimensional WeSpeaker model and Outlook's existing 0.55 and 0.65 cosine cut-offs. The cut-offs were fixed before inference. A cosine score is a similarity measurement. The report gives the fraction of actual correct identities among the claims at each cut-off.

## Recordings

There are two enrolled Australian men and two previously unseen English men from the same studio corpus. The two Australian speakers each contributed three separate enrolment recordings, using prompts 002, 004 and 006. Test recordings never contribute to an enrolment centroid. Other files from the existing Australian sentence benchmark supply 17 held-out Australian recordings. Twelve new studio recordings supply the unfamiliar voices. The two negative controls were selected using the publisher's speaker metadata, microphone, recording size and archive availability before running any recognition. The [split](public_speaker_sources.json) and [Australian source manifest](public_audio_sources.json) pin the source bytes.

Each silence-trimmed file is one independently identified speaker reading a sentence. Its whole decoded duration determines eligibility. Thirteen enrolled recordings are longer than three seconds. Nine of the twelve unknown recordings also exceed three seconds. Natural pauses within the read remain part of its duration. There is no independent annotation for individual syllable boundaries. A separate test temporarily withholds each Australian reader from the library and scores that reader's 17 combined test recordings against the other Australian reader alone.

The production worker provides its timed turns and per-cluster clean embeddings. A clean single-speaker embedding from each usable enrolment file contributes to its speaker's mean. Outlook loads each centroid from a temporary two-person library using its real model-ID, dimension and normalisation checks. The same enrolments serve all three conditions:

- **Studio** uses mono 16 kHz signed PCM decoded from the publisher's first studio microphone.
- **8 kHz telephone simulation** filters to 300–3400 Hz and round-trips G.711 mu-law at 8 kHz.
- **16 kbps VoIP simulation** encodes mono Opus in voice mode and decodes it back to mono PCM.

The three conditions reuse the same speakers and words. Report them separately. Physical headset, Bluetooth, conferencing and room-microphone recordings with consenting enrolled speakers require their own evaluation.

## Reproduce on the Mac

Use the locked arm64 quality-worker Python, FFmpeg and the cached model files. The source argument can point to a code-only Outlook checkout with the pinned `voice_match.py` and `retrace_diarizer.py`. Only those files are copied into the private environment. The input preparation fetches 6,542,614 compressed bytes from the University of Edinburgh archive using bounded requests. An optional `--media-cache` accepts previously fetched FLACs after checking every SHA-256.

```sh
worker_python=$(PYTHONPATH=scripts python3 -c "from audio_worker.readiness import locked_runtime; print(locked_runtime()[0] / 'bin/python')")
"$worker_python" -B scripts/speech_accuracy/public_speaker_eval.py --outlook-code ~/outlook
```

Inference runs at lowered priority with one Torch thread, offline through the production quality worker. During inference macOS denies network access and access to Outlook's real data directory and the default Retrace recording store. The program checks 20 GiB of free space, removes its private audio and enrolments on exit and emits an aggregate JSON report. Only the temporary two-person library receives enrolments.

**How to read the counts.** Open-set precision counts correct identities divided by all claimed identities, including claims on unfamiliar voices. Eligible enrolled recall counts correct identities across every clean enrolled turn over three seconds, including turns on which the worker abstained. Supported recall additionally requires the correct identity alone to cover at least half the turn. One wrong name anywhere on an unknown turn counts as a false claim. The unchanged production scorer computes these figures. [Scoring method](README.md)

The CSTR VCTK 0.92 corpus is credited to Junichi Yamagishi, Christophe Veaux and Kirsten MacDonald, University of Edinburgh, 2019, under CC BY 4.0. This experiment decodes, resamples and applies the two transport simulations. Published material contains only source metadata, test code and aggregate counts. [Corpus and attribution](https://doi.org/10.7488/ds/2645) · [Licence](https://creativecommons.org/licenses/by/4.0/)
