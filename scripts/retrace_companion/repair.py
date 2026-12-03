"""Bounded third-pass policy; original quality result is always retained."""

import math
import re


_CRITICAL = re.compile(
    r"[$£€]?\d+(?:[.,]\d+)*|\b(?:no|not|never|without|cannot|can't|don't|didn't|(?:dis)?approv(?:e[ds]?|ing|al))\b",
    re.I,
)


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


def needs_repair(result, average_logprob=None, *, preview=None, faint=False):
    return (
        result.get("unplacedWords", 0) > 0
        or not result.get("text", "").strip()
        or faint
        or overlaps(result.get("turns", []))
        or (
            preview
            and _CRITICAL.findall(preview.lower())
            != _CRITICAL.findall(result.get("text", "").lower())
        )
        or (
            isinstance(average_logprob, (float, int))
            and math.isfinite(average_logprob)
            and average_logprob < -1.0
        )
    )


def accept_repair(original, candidate, original_score=None, candidate_score=None):
    before, after = original.get("text", ""), candidate.get("text", "")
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
    if _CRITICAL.findall(before.lower()) != _CRITICAL.findall(after.lower()):
        return False
    if len(after.split()) < 0.8 * len(before.split()):
        return False
    if candidate.get("unplacedWords", 0) < original.get("unplacedWords", 0):
        return True
    return (
        isinstance(original_score, (float, int))
        and isinstance(candidate_score, (float, int))
        and math.isfinite(candidate_score)
        and candidate_score > original_score + 0.1
    )
