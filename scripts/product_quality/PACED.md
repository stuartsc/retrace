# Public paced speech report

Run the App public continuous-stream replay with the pinned VCTK pack and
`RETRACE_PACED_EXPORT_PRESENTATION=1`. Keep its full output in a private file.
Pass the single `PACED_PRESENTATION_INPUT` payload to the UI public
conversation presentation test as `RETRACE_PACED_PRESENTATION_INPUT`.
Keep its single `PACED_PRESENTATION` line in a second private file. Save each
direct XCTest stderr stream separately. After each process terminates, append
`PACED_EXIT` and its actual numeric exit status to the corresponding stderr
file as the last line. The test receipts contain text and must stay out of
source control.

From the checkout, run:

```sh
python3 -B scripts/product_quality/paced_report.py \
  --inventory "$PUBLIC_REFERENCE_DIR/holdout.json" \
  --pcm "$PUBLIC_PACK" \
  --replay-log "$REPLAY_LOG" \
  --presentation "$PRESENTATION_RECEIPT" \
  --replay-stderr "$REPLAY_STDERR" \
  --presentation-stderr "$PRESENTATION_STDERR"
```

The inventory and decoded text files must be together. The report checks the
pinned inventory, each original text file and the exact PCM pack, then checks
that the saved excerpts and final Live snapshot agree with the presentation
handoff. Adjacent sentences and sentences with 400 ms gaps are separate runs.
A missing or invalid receipt exits with status 2 and emits a fixed error category.

The report aligns the complete 218-word reference against four readings.
Live keeps earlier spans after they fall entirely before the next snapshot's
first span, then uses the new snapshot for the rest. Raw saved uses database
excerpt text in recording order. History and Live plus History use the
dashboard's primary projected text in spoken order. Alternatives are excluded.
Word error rate divides substitutions, deletions and insertions by 218.
Repeated extra words count as insertions. The loss count identifies reference
word positions that matched in Live and no longer match in a saved reading.
Under History and Live plus History, the report counts visible earlier draft
endings separately from the primary wording used for word error rate.
It checks trimmed text against the original saved words and corroborates
omitted fragments with text from another recording that has the same decoder
input start, grant and recording clock.

For newer diagnostics, `receipt_linkage: verified` means the report checked the
ordered Live snapshot count and digest, matched the dashboard to the exact
replay handoff bytes, and confirmed both named XCTest cases and their selected
suites passed with exit status zero. Each stderr file must be supplied
explicitly. Older receipts without any digest produce
`receipt_linkage: legacy_unlinked` and can be scored without stderr files.
If a legacy projection omitted a conflicting final word from a verified
overlapping input, the report counts the hidden ending separately and
preserves the scoring of the primary displayed words.

This reports what the test diagnostics delivered. It does not exercise the
installed app or measure pixels drawn on screen.
