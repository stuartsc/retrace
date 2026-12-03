"""Generate synthetic stereo test input without opening any capture or playback device."""
import argparse
import array
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

RATE = 16_000
SCRIPT = {
    "microphone": ["Approve the payment.", "Purple banana, remember the courier."],
    "system": ["Disapprove the invoice.", "Seven dollars for Keira."],
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    output = parser.parse_args().output
    output.mkdir(parents=True, exist_ok=True)
    for name in ("conversation.wav", "oracle.json"):
        if (output / name).exists():
            raise FileExistsError(output / name)
    tracks = []
    oracle = []
    with tempfile.TemporaryDirectory(prefix="retrace-authored-voices-") as tmp:
        for source, lines in SCRIPT.items():
            samples = array.array("h", [0]) * (RATE // 2)
            for index, line in enumerate(lines):
                path = Path(tmp) / f"{source}-{index}.wav"
                subprocess.run(["/usr/bin/say", "-v", "Karen", "-r", "155", "-o", str(path),
                                "--file-format=WAVE", "--data-format=LEI16@16000", line], check=True)
                with wave.open(str(path), "rb") as reader:
                    if (reader.getnchannels(), reader.getsampwidth(), reader.getframerate()) != (1, 2, RATE):
                        raise ValueError("The synthesised source has an unexpected PCM format")
                    raw = reader.readframes(reader.getnframes())
                clip = array.array("h")
                clip.frombytes(raw)
                if sys.byteorder != "little":
                    clip.byteswap()
                # The source is isolated synthesis with no microphone, dither overlay or room tone.
                # Keep every nonzero sample. Record the actual splice offset before any recognition.
                first = next(i for i, value in enumerate(clip) if value)
                last = len(clip) - next(i for i, value in enumerate(reversed(clip)) if value)
                start = len(samples)
                samples.extend(clip[first:last])
                oracle.append({"source": source, "ordinal": index, "text": line, "onsetFrame": start,
                               "endFrame": len(samples), "renderedPCMBytesSHA256": hashlib.sha256(raw).hexdigest(),
                               "removedLeadingZeroFrames": first})
                samples.extend([0] * (2 * RATE))
            tracks.append(samples)
    length = max(map(len, tracks))
    stereo = array.array("h", [0]) * (2 * length)
    for channel, track in enumerate(tracks):
        stereo[channel:2 * len(track):2] = track
    if sys.byteorder != "little":
        stereo.byteswap()
    destination = output / "conversation.wav"
    with wave.open(str(destination), "wb") as writer:
        writer.setparams((2, 2, RATE, length, "NONE", "not compressed"))
        writer.writeframes(stereo.tobytes())
    manifest = {"version": 1, "sampleRate": RATE, "frames": length, "file": destination.name,
                "fileSHA256": hashlib.sha256(destination.read_bytes()).hexdigest(), "utterances": oracle,
                "oracle": "Sample-exact splice of the first nonzero frame of each separately synthesised clean utterance into digital silence. One synthetic voice, independent of recognition. Channels 0 and 1 represent microphone and permitted Mac audio."}
    (output / "oracle.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    main()
