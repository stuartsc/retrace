"""Build the pinned public saved-sentence replay from local VCTK 0.92 files."""

from __future__ import annotations

import argparse
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from speech_accuracy.public_passes import digest, pcm_clip, write_private
from speech_accuracy.saved_sentences import (
    CLIPS,
    INVENTORY_SHA256,
    decode_json,
    load_references,
    read_bounded,
)
from speech_accuracy.score import InputError, require


PCM_SIZE = 3235934
PCM_SHA256 = "eeb03b89b2e9cf708135d98e12d0f0295005ea644403a86670ca74bfca0774eb"


def decode_flac(source):
    result = subprocess.run(
        [
            "ffmpeg", "-nostdin", "-v", "error", "-threads", "1", "-filter_threads", "1",
            "-f", "flac", "-i", "pipe:0", "-ac", "1", "-ar", "16000", "-f", "f32le", "pipe:1",
        ],
        input=source, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True,
    )
    return result.stdout


def build_pcm(inventory):
    load_references(inventory)
    data = read_bounded(inventory, 64 * 1024)
    require(digest(data) == INVENTORY_SHA256, "inventory_digest")
    rows = decode_json(data)
    require(len(rows) == CLIPS, "inventory_count")

    records = []
    for _, audio, _, source_sha, sample_count, _, record_sha in rows:
        source = read_bounded(inventory.parent / ("decoded-" + Path(audio).name), 1024 * 1024)
        require(digest(source) == source_sha, "audio_digest")
        raw = decode_flac(source)
        require(len(raw) == sample_count * 4, "sample_count")
        record = pcm_clip(raw, sample_count)
        require(digest(record) == record_sha, "record_digest")
        records.append(record)

    pcm = b"".join(records)
    require(len(pcm) == PCM_SIZE, "pcm_size")
    require(digest(pcm) == PCM_SHA256, "pcm_digest")
    return pcm


def prepare(inventory, output):
    pcm = build_pcm(inventory)
    # Publish a complete private file without replacing a destination created during preparation.
    with TemporaryDirectory(dir=output.parent) as directory:
        staged = Path(directory) / "replay.bin"
        write_private(staged, pcm)
        output.hardlink_to(staged)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--inventory", type=Path, required=True,
        help="copy of saved_sentence_sources.json beside the decoded-*.txt and decoded-*_mic1.flac files",
    )
    parser.add_argument("--output", type=Path, required=True, help="new path for the verified replay")
    args = parser.parse_args()
    try:
        prepare(args.inventory, args.output)
    except InputError as error:
        parser.exit(2, f"Saved-sentence preparation rejected ({error}).\n")
    except FileExistsError:
        parser.exit(2, "Saved-sentence preparation rejected (output_exists).\n")
    except subprocess.CalledProcessError:
        parser.exit(2, "Saved-sentence preparation rejected (decode_failed).\n")
    except (OSError, ValueError, RecursionError):
        parser.exit(2, "Saved-sentence preparation rejected (unreadable_input_or_output).\n")
    print(f"Prepared {CLIPS} clips ({PCM_SIZE} bytes, SHA-256 {PCM_SHA256}).")


if __name__ == "__main__":
    main()
