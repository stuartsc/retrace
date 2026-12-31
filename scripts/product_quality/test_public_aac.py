"""Verify the public-only receipt, production AAC crop and private scratch directory."""

import copy
import hashlib
import json
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from audio_worker import contract
from product_quality import public_aac
from product_quality import public_windows as windows
from speech_accuracy.score import InputError


GEOMETRY = {"adjacent": ((0, 9216), (4999, 14_215), (9999, 19_215))}


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def write_wav(path, samples, channels=1):
    with wave.open(str(path), "wb") as writer:
        writer.setparams((channels, 2, 16_000, 0, "NONE", "not compressed"))
        writer.writeframes(samples)


class PublicAAC(unittest.TestCase):
    def setUp(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.source = directory / "source"
        self.source.mkdir(mode=0o700)
        self.work = directory / "work"
        self.work.mkdir(mode=0o700)
        self.enterContext(patch.object(windows, "WINDOWS", GEOMETRY))
        self.receipt = {
            "version": 1, "packSHA256": windows.PCM_SHA256, "sampleRate": 16_000,
            "channels": 1, "pcmFormat": "s16le", "windows": [],
        }
        self.samples = []
        for index, (start, end) in enumerate(GEOMETRY["adjacent"]):
            signal = struct.pack(f"<{end - start}h", *(index * 1800 + n % 1300 for n in range(end - start)))
            self.samples.append(signal)
            stem = f"adjacent-{index:02}"
            self.receipt["windows"].append({
                "cohort": "adjacent", "index": index, "startFrame": start, "endFrame": end,
                "pcm": self.artifact(stem + ".pcm", signal),
                "media": self.artifact(stem + ".m4a", signal),
            })

    def artifact(self, name, content):
        (self.source / name).write_bytes(content)
        return {"file": name, "bytes": len(content), "sha256": sha256(content)}

    def pin(self, receipt=None):
        data = json.dumps(self.receipt if receipt is None else receipt).encode("ascii")
        (self.source / "receipt.json").write_bytes(data)
        return sha256(data)

    def staged_bytes(self, root, item):
        self.assertEqual(root.parent, self.work)
        self.assertEqual(stat.S_IMODE(root.stat().st_mode), 0o700)
        path = root / (item.sha256 + ".m4a")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        raw = path.read_bytes()
        self.assertEqual(sha256(raw), item.sha256)
        self.assertEqual(len(raw), item.byte_count)
        return raw

    def fake_original(self, item, root, temporary, ffmpeg):
        self.assertEqual(temporary, root)
        self.assertEqual(ffmpeg, "unused-ffmpeg")
        self.assertEqual(item.offset, 0)
        output = temporary / (item.sha256 + ".wav")
        write_wav(output, self.staged_bytes(root, item))
        return output

    def fake_decode(self, job, root, output, *, ffmpeg):
        self.assertIsInstance(job, contract.Job)
        self.assertEqual(job.result_identity["version"], 2)
        self.assertEqual(output.parent, root)
        self.assertEqual(ffmpeg, "unused-ffmpeg")
        pcm = bytearray()
        for item in job.media:
            raw = self.staged_bytes(root, item)
            pcm.extend(raw[2 * item.offset:2 * (item.offset + item.count)])
        write_wav(output, pcm)

    def test_two_members_and_final_singleton_keep_the_absolute_sample_bounds(self):
        self.receipt["windows"].reverse()
        pin = self.pin()
        snapshot = {path.name: path.read_bytes() for path in self.source.iterdir()}
        guard = Mock()
        with (patch.object(contract, "_decode_media", side_effect=self.fake_original) as original,
              patch.object(contract, "decode_window", side_effect=self.fake_decode) as decode):
            first, last = public_aac.load_aac(self.source, pin, "unused-ffmpeg", self.work, guard)["adjacent"]
        self.assertEqual(original.call_count, 3)
        self.assertEqual(decode.call_count, 2)
        self.assertEqual(guard.call_count, 9)
        self.assertEqual([(item.offset, item.count) for item in first.job.media], [(0, 7107), (2108, 7108)])
        self.assertEqual((first.job.start_sample, first.keep_start, first.keep_end), (0, 0, 12_107))
        self.assertEqual(first.pcm, self.samples[0][:14_214] + self.samples[1][4216:])
        self.assertEqual((last.job.start_sample, last.keep_start, last.keep_end), (9999, 12_107, 19_215))
        self.assertEqual(last.pcm, self.samples[2])
        self.assertEqual(snapshot, {path.name: path.read_bytes() for path in self.source.iterdir()})
        self.assertEqual(list(self.work.iterdir()), [])

    def test_incomplete_duplicate_or_wrong_receipt_never_reaches_the_decoder(self):
        mutations = (
            lambda receipt: receipt.update(packSHA256="a" * 64),
            lambda receipt: receipt.update(channels=True),
            lambda receipt: receipt["windows"].pop(),
            lambda receipt: receipt["windows"][0].update(index=1),
            lambda receipt: receipt["windows"][0].update(startFrame=1),
            lambda receipt: receipt["windows"][0]["pcm"].update(bytes=17_999),
            lambda receipt: receipt["windows"][0]["media"].update(file="../other.m4a"),
        )
        with patch.object(contract, "_decode_media") as decode:
            for mutate in mutations:
                receipt = copy.deepcopy(self.receipt)
                mutate(receipt)
                with self.subTest(receipt=receipt), self.assertRaises(InputError):
                    public_aac.load_aac(self.source, self.pin(receipt), "unused-ffmpeg", self.work, lambda: None)
            with self.assertRaisesRegex(InputError, "aac_receipt_digest"):
                public_aac.load_aac(self.source, "a" * 64, "unused-ffmpeg", self.work, lambda: None)
            decode.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [])

    def test_mismatched_or_linked_member_fails_before_any_decode(self):
        pin = self.pin()
        media = self.source / "adjacent-02.m4a"
        content = media.read_bytes()
        with patch.object(contract, "_decode_media") as decode:
            media.write_bytes(bytes([content[0] ^ 1]) + content[1:])
            with self.assertRaisesRegex(InputError, "aac_artifact_digest"):
                public_aac.load_aac(self.source, pin, "unused-ffmpeg", self.work, lambda: None)
            media.unlink()
            media.symlink_to("adjacent-02.pcm")
            with self.assertRaisesRegex(InputError, "aac_artifact_digest"):
                public_aac.load_aac(self.source, pin, "unused-ffmpeg", self.work, lambda: None)
            decode.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [])

    def test_worker_track_and_pair_crop_must_match(self):
        pin = self.pin()

        def stereo(job, root, output, **_):
            write_wav(output, bytes(4 * job.sample_count), channels=2)

        def off_by_one(job, root, output, **kwargs):
            self.fake_decode(job, root, output, **kwargs)
            if len(job.media) == 2:
                with wave.open(str(output), "rb") as reader:
                    pcm = reader.readframes(job.sample_count)
                write_wav(output, pcm[2:] + pcm[-2:])

        for decoder, category in ((stereo, "aac_decoded_geometry"), (off_by_one, "aac_pair_crop")):
            with (self.subTest(category=category), patch.object(contract, "_decode_media", side_effect=self.fake_original),
                  patch.object(contract, "decode_window", side_effect=decoder),
                  self.assertRaisesRegex(InputError, category)):
                public_aac.load_aac(self.source, pin, "unused-ffmpeg", self.work, lambda: None)
            self.assertEqual(list(self.work.iterdir()), [])

    def test_original_common_offset_or_wrong_frame_count_fails_before_pairing(self):
        pin = self.pin()
        cases = (
            (lambda pcm: pcm[2:] + pcm[-2:], "aac_native_clock"),
            (lambda pcm: pcm[:-2], "aac_uncropped_geometry"),
            (lambda pcm: pcm + bytes(2), "aac_uncropped_geometry"),
        )
        for transform, category in cases:
            def wrong_original(item, root, temporary, ffmpeg):
                path = self.fake_original(item, root, temporary, ffmpeg)
                write_wav(path, transform(self.staged_bytes(root, item)))
                return path

            with (self.subTest(category=category), patch.object(contract, "_decode_media", side_effect=wrong_original),
                  patch.object(contract, "decode_window") as pair, self.assertRaisesRegex(InputError, category)):
                public_aac.load_aac(self.source, pin, "unused-ffmpeg", self.work, lambda: None)
            pair.assert_not_called()
            self.assertEqual(list(self.work.iterdir()), [])

    def test_native_clock_requires_a_distinguishable_signal_and_tolerates_one_point(self):
        compare = public_aac._verify_native_clock
        compare(struct.pack("<4h", -32768, -1, 32767, 0), struct.pack("<4h", -32767, 0, 32766, -1))
        with self.assertRaisesRegex(InputError, "aac_native_clock$"):
            compare(struct.pack("<2h", -32768, -1), struct.pack("<2h", 32767, -1))
        for native, actual in (((0, 0, 0, 0), (0, 0, 0, 0)), ((-1, 0, -1, 0), (0, -1, 0, -1))):
            with self.subTest(native=native), self.assertRaisesRegex(InputError, "aac_native_clock_ambiguous"):
                compare(struct.pack("<4h", *native), struct.pack("<4h", *actual))

    def test_caller_workdir_must_be_private_and_direct(self):
        pin = self.pin()
        self.work.chmod(0o755)
        with self.assertRaisesRegex(InputError, "aac_private_workdir"):
            public_aac.load_aac(self.source, pin, "unused-ffmpeg", self.work, lambda: None)
        self.work.chmod(0o700)
        linked = self.work.with_name("linked")
        linked.symlink_to(self.work, target_is_directory=True)
        with self.assertRaisesRegex(InputError, "aac_private_workdir"):
            public_aac.load_aac(self.source, pin, "unused-ffmpeg", linked, lambda: None)

    @unittest.skipUnless(shutil.which("ffmpeg"), "AAC crop acceptance needs ffmpeg")
    def test_real_worker_ffmpeg_crop_across_two_distinct_aac_members(self):
        ffmpeg = shutil.which("ffmpeg")
        for row, samples in zip(self.receipt["windows"], self.samples, strict=True):
            wav = self.work / "encode.wav"
            encoded = self.work / "encode.m4a"
            write_wav(wav, samples)
            subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-y", "-i", str(wav), "-c:a", "aac", str(encoded)],
                           check=True, timeout=10)
            row["media"] = self.artifact(row["media"]["file"], encoded.read_bytes())
            decoded = subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-i", str(encoded),
                                      "-map", "0:a:0", "-c:a", "pcm_s16le", "-f", "s16le", "-"],
                                     stdout=subprocess.PIPE, check=True, timeout=10).stdout
            row["pcm"] = self.artifact(row["pcm"]["file"], decoded)
            wav.unlink()
            encoded.unlink()
        first, last = public_aac.load_aac(self.source, self.pin(), ffmpeg, self.work, lambda: None)["adjacent"]
        self.assertEqual(len(first.pcm), 2 * 14_215)
        self.assertEqual(len(last.pcm), 2 * 9216)
        self.assertNotEqual(first.job.media[0].sha256, first.job.media[1].sha256)
        self.assertEqual(list(self.work.iterdir()), [])
