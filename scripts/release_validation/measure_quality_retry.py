"""Replay an authored AAC through the real quality worker and an independently reopened repair worker."""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

from audio_worker.readiness import HERE
from retrace_companion.contract import encode
from retrace_companion.queue import CompanionQueue
from retrace_companion.worker import Processor


def digest(data):
    return hashlib.sha256(data).hexdigest()


def once(processor, request):
    started = time.monotonic()
    result = processor.process(digest(encode(request)), request)
    return result["speakerEnrichment"], round(time.monotonic() - started, 3)


def measure(outlook):
    library = outlook / "data/central_repository.db"
    if any(Path(str(library) + suffix).exists() for suffix in ("", "-wal", "-shm")):
        raise ValueError("Use a code-only Outlook fixture with an empty data directory")
    lock = json.loads((HERE / "runtime-lock.json").read_bytes())
    fixture = lock["fixture"]
    clip = HERE / fixture["file"]
    if digest(clip.read_bytes()) != fixture["sha256"]:
        raise ValueError("Unexpected readiness fixture")
    with tempfile.TemporaryDirectory(prefix="retrace-authored-quality-") as work:
        root = Path(work)
        queue = CompanionQueue(root)
        try:
            encoder = shutil.which("ffmpeg")
            if not encoder:
                raise ValueError("The native AAC fixture requires ffmpeg")
            media = root / "authored.m4a"
            subprocess.run([encoder, "-nostdin", "-loglevel", "error", "-i", str(clip), "-c:a", "aac",
                            "-b:a", "64k", str(media)], check=True)
            content = media.read_bytes()
            queue.publish_object(digest(content), content)
            store = "47afe551-20a4-470c-bc40-3003587a11cd"
            origin = 1_800_000_000_000
            frames = fixture["frames"]
            identity = dict(recordingGeneration="b62be657-3bb8-4412-a2b1-ecc8629aa802",
                            continuityID="c4481fe5-e435-4669-9564-522fc65d210c",
                            approximateOrigin=origin, startSample=0, sampleCount=frames, sampleRate=16000)
            first = dict(version=1, kind="speaker", sourceStoreID=store, observedAt=origin, speaker=dict(
                sourceIdentity=identity, firstPassText="Authored differing preview",
                firstPassReferences=[dict(version=1, nativeStoreID=store, source="microphone", rowID=1,
                                          snapshotSHA256=digest(b"authored recording reference"))],
                media=[dict(sha256=digest(content), byteCount=len(content), mediaID=digest(b"authored AAC"),
                            offsetSamples=0, countSamples=frames, sourceStartSample=0)]))
            quality_worker = Processor(root, outlook, local_governed=True, threads=2)
            quality, quality_seconds = once(quality_worker, first)
            if "disagreement" not in quality["reviewReasons"] or not quality["turns"]:
                raise ValueError("Expected a source-bound disagreement with timed speaker turns")
            words = re.findall(r"[a-z]+", quality["enhancedText"].lower())
            position = -1
            for expected in fixture["requiredWords"]:
                position = words.index(expected, position + 1)
            proof = quality["qualityEvidenceSHA256"]
            retry = dict(first, processingStage="repair", repairBaselineSHA256=digest(quality["enhancedText"].encode()),
                         repairQualityEvidenceSHA256=proof)
            del quality_worker
            repair_worker = Processor(root, outlook, local_governed=True, threads=2)
            result, repair_seconds = once(repair_worker, retry)
            if result.get("qualityEvidenceSHA256") != proof or result.get("repairDisposition") not in ("accepted", "retained"):
                raise ValueError("Repair lost its immutable quality baseline")
            if "pipeline" in vars(repair_worker.audio):
                raise ValueError("Repair reloaded the speaker pipeline")
            return dict(fixtureSHA256=fixture["sha256"], encodedSHA256=digest(content), samples=frames,
                        qualitySeconds=quality_seconds, repairSeconds=repair_seconds, requiredWords=len(fixture["requiredWords"]),
                        knownWordsFound=len(fixture["requiredWords"]), timedSpeakerTurns=len(quality["turns"]),
                        timedWords=sum(len(turn.get("words", [])) for turn in quality["turns"]),
                        sameQualityEvidence=True, secondSpeakerModelLoaded=False,
                        disposition=result["repairDisposition"], syntheticAudio=True)
        finally:
            queue.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--outlook", type=Path, required=True, help="Isolated pinned Outlook adapters with an empty test voice library")
    args = parser.parse_args()
    print(json.dumps(measure(args.outlook.resolve(strict=True)), sort_keys=True))
