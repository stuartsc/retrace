# Historical audio storage audit

Run this with Python 3.11 or later against an existing, consistent offline snapshot. Supply the physical directory containing a plaintext V23 `retrace.db`, its `audio/` tree and, when available, its matching `context/context.db`. SQLite transaction sidecars, linked database paths and incompatible store identities cause the command to stop. With no supplied directory, it prints usage.

```sh
python3 scripts/audio_storage_audit/audit.py --snapshot-root /absolute/path/to/snapshot --limit 128
```

The command reads at most 512 capture rows per page, newest first. Its JSON contains counts and a numeric `nextMaxRowID` for the next page. Pass that number with `--max-row-id`. A path can recur on multiple pages. Adding the byte counts across pages would count such files repeatedly. Media outside the selected rows is outside the report.

- `allocatedBytes` counts filesystem blocks once per unambiguous referenced file within the page. APFS clones may share physical blocks. Conflicting sources and multiple links have a separate allocation total. Missing files and rejected links have no measured allocation.
- `mappedFileFrames` and `uncoveredFileFrames` describe registered manifest metadata. The audit checks the payload hash, native store, source and indexed sample ranges. `overlappingSourceCopyFrames` counts extra copies of indexed source frames across sampled files on the same track and continuity. `sourceGapFramesWithinSample` counts intervals between those ranges. Files without valid manifests have unknown sample coverage.
- New capture manifests can carry a track-specific all-channel digital-zero receipt covering the complete file. The report shows their count and allocated bytes separately. Earlier V23 AAC and manifests lack this observation. Transcript silence labels and decoded zeroes do not establish either condition. A snapshot also cannot establish that every reference has been reconciled or that all readers have drained. The audit therefore reports zero verified-blank eligible bytes on this schema.

For newly captured and verified blanks, the report also reads their native storage receipts. `blankStagingAllocatedBytesRetired` reports the sum of the original staging inodes' allocated blocks after confirmed extent sharing. `latestObservedVolumeFreeChange` reports the actual APFS change around the newest measured retirement on that page and can be zero or negative. APFS snapshots and other writes affect this observation.

File contents stay closed during media accounting. The report omits transcript text, paths, source identifiers and hashes. It offers no mutation operation.

```sh
python3 -B -m unittest discover -s scripts/audio_storage_audit -v
```

### Hardware check

`swift scripts/audio_storage_audit/mac_media_probe.swift` uses synthetic pixels.
Success requires all three HEVC sessions to return encoded samples and to report
hardware use. Audio encoder inventory is informational. A successful exit gives
no assurance about audio acceleration or any other process's video sessions.
