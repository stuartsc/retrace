"""Verify offline preparation and publication of the pinned saved-sentence replay."""

import json
from pathlib import Path
import stat
import struct
from tempfile import TemporaryDirectory
from unittest import TestCase, mock

from speech_accuracy import prepare_sentences as prepare
from speech_accuracy import saved_sentences as saved


class PrepareSentencesTests(TestCase):
    def setUp(self):
        directory = self.enterContext(TemporaryDirectory())
        self.folder = Path(directory)
        self.inventory = self.folder / "holdout.json"
        self.output = self.folder / "holdout.bin"
        self.raw = struct.pack("<f", 0.5)
        self.record = struct.pack("<Ih", 1, 16383)
        self.reference = self.folder / "decoded-case.txt"
        self.source = self.folder / "decoded-case_mic1.flac"
        self.reference.write_bytes(b"No.")
        self.source.write_bytes(b"authored test audio")
        row = [
            "txt/case.txt", "audio/case_mic1.flac", prepare.digest(self.reference.read_bytes()),
            prepare.digest(self.source.read_bytes()), 1, 1, prepare.digest(self.record),
        ]
        data = json.dumps([row]).encode()
        self.inventory.write_bytes(data)
        self.enterContext(mock.patch.multiple(saved, INVENTORY_SHA256=prepare.digest(data), CLIPS=1))
        self.enterContext(mock.patch.multiple(
            prepare, INVENTORY_SHA256=prepare.digest(data), CLIPS=1, PCM_SIZE=len(self.record),
            PCM_SHA256=prepare.digest(self.record),
        ))
        self.decoder = self.enterContext(mock.patch.object(prepare, "decode_flac", return_value=self.raw))

    def test_writes_private_complete_replay_and_refuses_existing_output(self):
        prepare.prepare(self.inventory, self.output)
        self.decoder.assert_called_once_with(self.source.read_bytes())
        self.assertEqual(self.output.read_bytes(), self.record)
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o600)

        self.output.write_bytes(b"keep existing input")
        with self.assertRaises(FileExistsError):
            prepare.prepare(self.inventory, self.output)
        self.assertEqual(self.output.read_bytes(), b"keep existing input")

    def test_rejects_source_mismatch_before_decoding(self):
        self.source.write_bytes(b"unexpected audio")
        with self.assertRaisesRegex(saved.InputError, "audio_digest"):
            prepare.prepare(self.inventory, self.output)
        self.decoder.assert_not_called()
        self.assertFalse(self.output.exists())

    def test_rejects_wrong_sample_count_record_and_final_digest(self):
        self.decoder.return_value = b""
        with self.assertRaisesRegex(saved.InputError, "sample_count"):
            prepare.prepare(self.inventory, self.output)
        self.decoder.return_value = struct.pack("<f", -0.5)
        with self.assertRaisesRegex(saved.InputError, "record_digest"):
            prepare.prepare(self.inventory, self.output)
        self.decoder.return_value = self.raw
        with mock.patch.object(prepare, "PCM_SHA256", "0" * 64):
            with self.assertRaisesRegex(saved.InputError, "pcm_digest"):
                prepare.prepare(self.inventory, self.output)
        self.assertFalse(self.output.exists())


class BundledManifestTests(TestCase):
    def test_bundled_manifest_matches_reference_pin(self):
        manifest = Path(prepare.__file__).with_name("saved_sentence_sources.json")
        self.assertEqual(prepare.digest(manifest.read_bytes()), saved.INVENTORY_SHA256)
