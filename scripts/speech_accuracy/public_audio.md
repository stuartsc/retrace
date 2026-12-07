# Australian English whole-clip recognition check

Run this on a Mac from the repository root with Python 3.11+, Xcode Command Line Tools, FFmpeg and an existing whisper.cpp model. The script requests just **4,927,892 bytes** of pinned audio, reference text and speaker metadata. It compares the vendored whisper.cpp CPU and Metal backends, one after the other, at two threads and lowered process priority. The scratch directory is private and is removed on exit. Results go to standard output.

```sh
python3 scripts/speech_accuracy/public_audio_eval.py \
  --model "$HOME/Library/Application Support/Retrace/models/ggml-small.bin"
```

Use `--backend cpu` or `--backend metal` to select a single backend. Python must trust the publishers' HTTPS certificates. The downloader refuses a whole-archive response. Source versions, byte ranges, file hashes, licence and permanent attribution links are in [the source manifest](public_audio_sources.json).

## Samples and references

* **Studio sentences.** Both participants labelled Australian in the publisher's VCTK 0.92 speaker table read independently supplied prompts. We chose microphone 1 and prompt numbers 001–007, 025 and 035 for each. Before recognising the additional clips, we inspected all 823 written prompts from these two participants and added 010 and 019 for each for negations, plus 102 for p374 for a quantity. This yields 23 clips from two male speakers. They share some prompts. VCTK uses silence-trimmed audio. Dataset credit goes to Junichi Yamagishi, Christophe Veaux and Kirsten MacDonald, University of Edinburgh. [Publisher and DOI](https://doi.org/10.7488/ds/2645), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)
* **Isolated words.** Seven Australian English pronunciation recordings have the spoken word identified on the creator's Commons file description. Three contributor accounts provide four number words, two place names and a greeting. Contributor counts do not establish anyone's acoustic identity. The file descriptions supply creator credits and licences. Six are shared under CC BY-SA 4.0 and one has a public-domain dedication. [Permanent attribution links and hashes](public_audio_sources.json), [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/)
* **Quiet probes.** The evaluator lowers four studio clips to measured whole-file RMS levels of −45 and −55 dBFS. The same audio and reference are used at each level. The source, words, timing and speech-to-noise ratio stay fixed. Naturally whispered speech and distant microphones have different acoustics.

## Reading the results

The strict word error rate uses the repository's case-folded word tokens and minimum-edit alignment. The numerator includes substitutions, insertions and deletions. Empty recognition counts all reference words as deleted. The opening-word count compares the first recognised word in a completed clip to its first expected word. It measures lexical disagreement at the start of the clip. It cannot locate clipping in a capture buffer or time live preview.

Critical-word recall counts aligned occurrences of the specified person/place/day names, number words and negations. For this metric a written digit can match its single spoken digit and punctuation is ignored. The compound quantity is scored as its individual spoken tokens. Corpus participants and contributor accounts do not supply enrolled voice labels.

Treat each cohort separately. Conditions include ordinary read speech, isolated vocabulary and synthetic attenuation of the same reference. The check supplies no evidence about model-training overlap, app streaming latency, open-speaker leakage, live input routes, double-talk, personal names in Stuart's conversations or automatic speaker-naming precision and recall. The two studio participants' scripts contain neither “approve” nor “disapprove”.

The [7 December 2026 M1 Max measurement](../../docs/fixtures/release-validation/public-au-asr-20261207.json) includes both backend checks, model and corpus hashes, strict word errors, opening words and aligned critical-word counts.

## Quality worker comparison

The MLX run uses the quality worker's pinned multilingual large-v3 snapshot, automatic language detection, timed words and its normal decoding settings. It scores the same references, decodes the same verified files and checks each cohort's sample count against the earlier measurement. The model must already exist in the local cache. Temporary audio needs at least 20 GiB free on the scratch volume to proceed.

```sh
worker_python=$(PYTHONPATH=scripts python3 -c "from audio_worker.readiness import locked_runtime; print(locked_runtime()[0] / 'bin/python')")
nice -n 15 "$worker_python" scripts/speech_accuracy/public_audio_mlx.py
```

The opening-word breakdown counts exact matches, digit-only formatting changes, inserted words preceding the aligned opening, and clips where the expected opening was unmatched or the recogniser returned nothing. These recordings all contain speech. False activations during silence and onset-to-screen latency require different inputs. The [quality recognition measurement](../../docs/fixtures/release-validation/public-au-mlx-20261207.json) reports denominators and language detection for each cohort.
