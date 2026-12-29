"""Bounded third-pass policy; original quality result is always retained."""

import math
import re
import unicodedata

from audio_worker.speaker_continuity import MIN_CLEAN, RATE


_CRITICAL = re.compile(
    r"[$£€¥%]|\d+(?:[.,]\d+)*|\b(?:no|not|never|neither|nor|without|cannot|\w+n't|"
    r"(?:dis)?approv(?:e[ds]?|ing|al)|zero|oh|nought|one|two|three|four|five|six|seven|eight|nine|ten|"
    r"eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|"
    r"forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion|trillion|"
    r"half|quarter|minus|plus|point|per\s+cent|percent|dollars?|cents?|pounds?|euros?|AUD|USD|GBP|EUR)\b",
    re.I,
)


def critical_tokens(text):
    canonical = unicodedata.normalize("NFKC", text).casefold().replace("’", "'").replace("ʼ", "'")
    return _CRITICAL.findall(canonical)


def overlaps(turns):
    last = {}
    for turn in sorted(turns, key=lambda item: item["start"]):
        if any(
            end - turn["start"] >= 0.08
            for cluster, end in last.items()
            if cluster != turn["cluster"]
        ):
            return True
        last[turn["cluster"]] = max(last.get(turn["cluster"], 0), turn["end"])
    return False


def preview_disagrees(preview, quality):
    if not preview or not quality:
        return False
    if critical_tokens(preview) != critical_tokens(quality):
        return True
    # Compare words only when preview and quality cover exactly the same recording.
    pattern = r"[\w’']+"
    return re.findall(pattern, preview.casefold()) != re.findall(pattern, quality.casefold())


def _lexical(text):
    return re.findall(r"\w+(?:['’]\w+)*", unicodedata.normalize("NFKC", text).replace("’", "'"))


def _finite(value):
    return type(value) in (int, float) and math.isfinite(value)


def missing_tail(result, duration):
    """One clearly separated final voice interval with no timed recognition at all."""
    words = result.get("words")
    turns = result.get("turns")
    if (not words or not turns or not 2 <= len(turns) <= 4096 or not _finite(duration)
            or not 0 < duration <= 60 or result.get("language") != "en"
            or result.get("unplacedWords") != 0 or not result.get("text", "").strip()):
        return None
    ordered = sorted(turns, key=lambda t: t["start"])
    tail = ordered[-1]
    start, end = tail["start"], tail["end"]
    if not (0 <= start < end <= duration and 1.25 <= end - start <= 8):
        return None
    if (ordered[-2]["end"] > start - 0.25 or words[-1]["end"] > start - 0.25
            or any(a["end"] > b["start"] for a, b in zip(ordered, ordered[1:]))):
        return None
    # Require speech and words to agree everywhere else. Never guess a gap from
    # punctuation, trailing silence, a long word, or a second overlapping voice.
    i = 0
    for turn in ordered[:-1]:
        while i < len(words) and words[i]["end"] <= turn["start"]:
            i += 1
        if i == len(words) or words[i]["start"] >= turn["end"]:
            return None
    if any(w["end"] > start - 0.25 for w in words):
        return None
    return start, end


def _supported_tail(reading, span, duration):
    words = reading.get("words") or []
    text = reading.get("text") or ""
    if (reading.get("unplacedWords") != 0 or reading.get("language") != "en"
            or not 3 <= len(words) <= 32 or len(text) > 512 or critical_tokens(text)):
        return False
    tokens = _lexical(text)
    if (len(tokens) != len(words) or len(set(t.casefold() for t in tokens)) < 3
            or any(c in text for c in "[](){}*<>\n")):
        return False
    start, end = span
    last = max(0, start - 0.251)
    total = 0
    for token, word in zip(tokens, words):
        lo, hi, score = (word.get(k) for k in ("start", "end", "asrProbability"))
        spelling = word.get("text", "")
        if (not all(map(_finite, (lo, hi, score))) or not 0.55 <= score <= 1
                or not last <= lo < hi <= min(duration, end + 0.251)
                or hi <= start or lo >= end or critical_tokens(spelling)
                or any(c in spelling for c in "[](){}*<>\n\r")
                or _lexical(spelling) != [token]):
            return False
        total += score
        last = hi
    return total >= 0.75 * len(words)


def restore_tail(original, duration, readings):
    """Append only corroborated words. Never rewrite earlier audio, words, turns or names."""
    span = missing_tail(original, duration)
    if (not span or len(readings) != 2
            or not all(_supported_tail(r, span, duration) for r in readings)):
        return original
    near, wide = readings
    text = near["text"].strip()
    if _lexical(text) != _lexical(wide["text"]):
        return original
    before, after = _lexical(original["text"].casefold()), _lexical(text.casefold())
    if (not before or before != _lexical(" ".join(w["text"] for w in original["words"]).casefold())
            or any(before[-n:] == after[:n] for n in range(2, min(len(before), len(after)) + 1))):
        return original
    for a, b in zip(near["words"], wide["words"]):
        if (max(a["asrProbability"], b["asrProbability"]) < 0.65
                or abs(a["start"] - b["start"]) > 0.25 or abs(a["end"] - b["end"]) > 0.25
                or max(a["start"], b["start"]) >= min(a["end"], b["end"])):
            return original
    turns = original["turns"]
    if math.floor(span[1] * RATE) - math.ceil(span[0] * RATE) < MIN_CLEAN:
        # A clipped response was attributed to the preceding speaker. There
        # isn't enough clean audio here to support that link. Withhold only
        # this previously wordless interval from the speaker map. align_words
        # then keeps the new words untitled, including on a later repair.
        turns = [t for t in turns if (t["start"], t["end"]) != span]
    return dict(original, text=original["text"].rstrip() + " " + text,
                words=original["words"] + near["words"], turns=turns)


def review_reasons(result, average_logprob=None, *, preview=None, faint=False):
    reasons = []
    if not result.get("text", "").strip():
        reasons.append("blank")
    if faint:
        reasons.append("faint")
    if result.get("unplacedWords", 0) > 0:
        reasons.append("unplaced")
    turns = result.get("turns", [])
    if overlaps(turns):
        reasons.append("overlap")
    if preview_disagrees(preview, result.get("text", "")):
        reasons.append("disagreement")
    poor_score = isinstance(average_logprob, (float, int)) and math.isfinite(average_logprob) and average_logprob < -1.0
    if poor_score or any(word.get("asrProbability", 1) < 0.5 for word in result.get("words", [])):
        reasons.append("lowConfidence")
    if any(turn.get("candidateName") for turn in turns):
        reasons.append("uncertainName")
    return reasons


def needs_repair(result, average_logprob=None, **kwargs):
    return bool(review_reasons(result, average_logprob, **kwargs))


def _preserves_coverage(original, candidate):
    before = _lexical(original["text"].casefold())
    after = _lexical(candidate["text"].casefold())
    if not before or len(after) < len(before):
        return False
    # Replacing the end of a conversation with extra words earlier in the
    # file can leave both word count and mean confidence looking healthy.
    if not original.get("words"):
        return after[-min(len(before), 3):] == before[-3:]
    pos = 0
    proposed = candidate.get("words") or []
    for saved in original["words"]:
        while pos < len(proposed) and proposed[pos]["end"] <= saved["start"]:
            pos += 1
        if pos == len(proposed) or proposed[pos]["start"] >= saved["end"]:
            return False
        pos += 1
    return True


def accept_repair(original, candidate, original_score=None, candidate_score=None):
    before, after = original.get("text", ""), candidate.get("text", "")
    if (before.strip() == after.strip() and candidate.get("unplacedWords", 0) == original.get("unplacedWords", 0)):
        return False
    if not after.strip() or candidate.get("unplacedWords", 0) > original.get(
        "unplacedWords", 0
    ):
        return False
    if not before.strip():
        return bool(
            candidate.get("words")
            and original.get("turns")
            and isinstance(candidate_score, (float, int))
            and math.isfinite(candidate_score)
            and candidate_score > -1
        )
    # Model confidence is not evidence that a changed number/negation is correct.
    if critical_tokens(before) != critical_tokens(after):
        return False
    # A higher average is easy to achieve by dropping a difficult reply.
    # Count words, so extra punctuation cannot replace omitted speech.
    if not _preserves_coverage(original, candidate):
        return False
    if not all(type(score) in (float, int) and math.isfinite(score) for score in (original_score, candidate_score)):
        return False
    if candidate.get("unplacedWords", 0) < original.get("unplacedWords", 0):
        return candidate_score >= original_score
    return candidate_score > original_score + 0.1
