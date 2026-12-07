"""Regression checks for archive bounds and the published word-count denominators."""

from io import BytesIO
from unittest import TestCase, mock

from speech_accuracy.public_audio_eval import ARCHIVE_BYTES, public_bytes, scores
from speech_accuracy.public_audio_mlx import available, opening_words


class PublicAudioTests(TestCase):
    def test_opening_diagnostics_keep_digits_omissions_and_insertions_distinct(self):
        clips = [("x", "speaker", phrase, None) for phrase in ("two", "please call", "please call", "hello", "hello")]
        result = opening_words(clips, ["2", "well please call", "call", "", "hello"])
        self.assertEqual(result, {"strict_match": 1, "digit_format_only": 1, "extra_leading_words": 1,
                                  "number_of_extra_leading_tokens": 1, "opening_unmatched": 1, "empty": 1})

    def test_mlx_run_requires_space_before_download_and_before_inference(self):
        with mock.patch("speech_accuracy.public_audio_mlx.shutil.disk_usage") as usage:
            usage.return_value.free = 20 * 1024**3 - 1
            with self.assertRaisesRegex(ValueError, "20 GiB"):
                available(".")
            usage.return_value.free += 1
            self.assertEqual(available("."), 20 * 1024**3)

    def test_whole_archive_response_is_rejected_before_read(self):
        with mock.patch("speech_accuracy.public_audio_eval.urlopen") as opened:
            response = opened.return_value.__enter__.return_value
            response.status, response.headers = 200, {}
            with self.assertRaisesRegex(ValueError, "bounded archive"):
                public_bytes("https://example.org/archive", 7, start=100)
            response.read.assert_not_called()

    def test_exact_range_and_length_are_required(self):
        for content_range, data, expected in (
            (f"bytes 100-106/{ARCHIVE_BYTES}", b"1234567", True),
            (f"bytes 99-105/{ARCHIVE_BYTES}", b"1234567", False),
            (f"bytes 100-106/{ARCHIVE_BYTES}", b"12345678", False),
        ):
            with self.subTest(content_range=content_range, data=data):
                response = BytesIO(data)
                response.status = 206
                response.headers = {"Content-Range": content_range}
                with mock.patch("speech_accuracy.public_audio_eval.urlopen", return_value=response):
                    if expected:
                        self.assertEqual(public_bytes("https://example.org/archive", 7, start=100), data)
                    else:
                        with self.assertRaises(ValueError):
                            public_bytes("https://example.org/archive", 7, start=100)

    def test_empty_output_and_written_digits_remain_in_denominators(self):
        clips = [("sentences", "a", "one Bob not", None), ("sentences", "b", "no", None)]
        result = scores(clips, ["1 Bob not", ""])
        self.assertEqual((result["edit_errors"], result["reference_words"]), (2, 4))
        self.assertEqual((result["numbers_correct"], result["numbers_in_reference"]), (1, 1))
        self.assertEqual((result["negations_correct"], result["negations_in_reference"]), (1, 2))
        self.assertEqual((result["exact_first_word"], result["empty_outputs"], result["clips"]), (0, 1, 2))
        with self.assertRaisesRegex(ValueError, "Missing inference"):
            scores(clips, ["1 Bob not"])
