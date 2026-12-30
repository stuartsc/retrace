# Conversation under continuous speech

Source e89c72a, harness ba4d99b, 31 December Brisbane. The recorder branch
uses the same production changes in fad3d2b. These are development
measurements. The recording Mac's installed app was left closed.

The M1 Max replayed the same public 24 Australian English utterances
(218 words, VCTK) in 30 ms packets. The laptop ran the local preview
model on CPU and used private recording, indexing and display stores.
The normal AAC encoder was unavailable in this process. Recovery PCM was
verified and indexed in 11 of 11 recordings for the spaced test and
10 of 10 for the adjacent test. The deliberately unavailable quality
worker did not prevent the replay. No personal content was used.

| Spacing | Live updates | Live errors | Raw saved errors | Main text errors | Correct Live words missing in history |
| --- | ---: | ---: | ---: | ---: | ---: |
| 400 ms | 109 | 23 | 52 | 23 | 0 |
| No added pause | 101 | 36 | 63 | 45 | 0 |

The raw saved rows carry the five-second overlap. The main text is what
the dashboard projects in reading order, ignoring inspectable alternatives.
Each replay showed one disputed earlier ending. No detected endings were
hidden. With no added pause a changed sentence in one overlapping window
still repeated text and cost nine extra errors overall. Zero lost matches
on this set does not establish a general guarantee.

The [scoring notes](../../../../scripts/product_quality/PACED.md) describe
the checks. Both reports passed the linked receipt checks. No raw replay logs
or clips are included. These runs do not measure UI paint latency, loaded
system performance, hardware AAC, later passes or speaker identification.
The material has been used to diagnose errors. Reserve independent speech
for release acceptance.
