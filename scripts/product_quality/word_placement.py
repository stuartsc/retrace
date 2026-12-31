"""Place an MLX reading on the original 16 kHz PCM sample clock."""

from dataclasses import dataclass
from numbers import Real

from audio_worker.contract import RATE, JobError

_MAX_WORDS = 4096
_MAX_TEXT_BYTES = 128 * 1024
_MAX_WORD_BYTES = 4096
_ERROR = "unproven_word_placement"


@dataclass(frozen=True)
class PlacedWord:
    text: str
    start: int
    end: int
    probability: float | None


@dataclass(frozen=True)
class PlacedReading:
    words: tuple[PlacedWord, ...]
    discarded_prefix: int
    discarded_suffix: int


def _text_size(value: object, limit: int) -> int:
    if not isinstance(value, str) or len(value) > limit:
        raise JobError(_ERROR)
    try:
        size = len(value.encode("utf-8"))
    except UnicodeEncodeError:
        raise JobError(_ERROR) from None
    if size > limit:
        raise JobError(_ERROR)
    return size


def _bounded_number(value: object, maximum: float) -> Real:
    if (
        not isinstance(value, Real)
        or isinstance(value, bool)
        or not 0 <= value <= maximum
    ):
        raise JobError(_ERROR)
    return value


def place_reading(
    value: object, *, start: int, end: int, keep_start: int, keep_end: int
) -> PlacedReading:
    """Keep exact timed words and prove any zero-duration discards using adjacent words.

    The input clock starts at the first real sample of the crop. The bounds and
    result use absolute samples, with exclusive end bounds. Positive words from
    the whole crop are returned so that the caller can compare seam context.
    """
    if (
        any(type(point) is not int for point in (start, end, keep_start, keep_end))
        or not 0 <= start <= keep_start < keep_end <= end <= 2**63 - 1
        or end - start > RATE * 60
        or not isinstance(value, dict)
    ):
        raise JobError(_ERROR)
    transcript = value.get("text")
    _text_size(transcript, _MAX_TEXT_BYTES)
    segments = value.get("segments")
    if not isinstance(segments, list) or len(segments) > _MAX_WORDS:
        raise JobError(_ERROR)

    duration = (end - start) / RATE
    words: list[PlacedWord] = []
    labels: list[str] = []
    label_bytes = 0
    previous = 0
    discarded_prefix = discarded_suffix = 0
    for segment in segments:
        raw_words = segment.get("words") if isinstance(segment, dict) else None
        if not isinstance(raw_words, list) or len(raw_words) > _MAX_WORDS - len(labels):
            raise JobError(_ERROR)
        for raw_word in raw_words:
            if not isinstance(raw_word, dict):
                raise JobError(_ERROR)
            label = raw_word.get("word")
            label_bytes += _text_size(label, _MAX_WORD_BYTES)
            if label_bytes > _MAX_TEXT_BYTES or not label.strip():
                raise JobError(_ERROR)
            labels.append(label)

            lo = _bounded_number(raw_word.get("start"), duration)
            hi = _bounded_number(raw_word.get("end"), duration)
            if not previous <= lo <= hi:
                raise JobError(_ERROR)
            previous = hi
            probability = raw_word.get("probability")
            if probability is not None:
                probability = float(_bounded_number(probability, 1.0))

            if lo == hi:
                if not any(character.isalnum() for character in label):
                    raise JobError(_ERROR)
                if words:
                    discarded_suffix += 1
                else:
                    discarded_prefix += 1
                continue

            first_sample = start + round(float(lo) * RATE)
            last_sample = start + round(float(hi) * RATE)
            if first_sample >= last_sample or discarded_suffix:
                raise JobError(_ERROR)
            if not words and discarded_prefix and last_sample > keep_start:
                raise JobError(_ERROR)
            words.append(PlacedWord(label, first_sample, last_sample, probability))

    if discarded_prefix and not words:
        raise JobError(_ERROR)
    if discarded_suffix and words[-1].start < keep_end:
        raise JobError(_ERROR)
    if transcript.split() != "".join(labels).split():
        raise JobError(_ERROR)
    return PlacedReading(tuple(words), discarded_prefix, discarded_suffix)
