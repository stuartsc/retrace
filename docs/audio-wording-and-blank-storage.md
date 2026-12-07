# Speaker history and digitally blank recordings

7 December 2026 · Repair branch delivery journal

## Transcript and speaker corrections

**Edit words or speaker** in the transcript details saves a wording correction against a native store, microphone or Mac-audio source, recording generation, continuity identity, sample rate and integer sample range. A later quality pass can update the surrounding words. Undo restores the machine wording. New worker results retain the original model's word timings when grouping words into a speaker turn. A word crossing an edited boundary, or a historical sentence without enough timing information, stays available under **Wording awaiting alignment around an edit**. The search index contains the accepted wording, including the correction.

A correction still plays the original audio. A recording-wide text result without timed turns opens its recording. Word editing requires a timed source. The editor also keeps simultaneous voices with ambiguous boundaries out of sentence-level edits.

**Link this voice across recordings** joins two acoustically tracked speaker identities selected by the user. The name then follows either tracked voice across compatible recordings. A name assigned directly to a recording takes precedence. Undo removes the selected link. An unavailable supporting recording withdraws the name derived from it. The underlying turns and their original identifiers remain intact.

The read-only `speakers.read` command returns current references, speaker status, linked-voice identifiers and any provisional wording waiting for alignment. `transcript.correct`, `speaker.merge` and `speaker.unmerge` require evidence-read and annotation-write grants. An existing command receipt makes an exact retry idempotent. Changed commands and stale references require a fresh read. Automatic speaker names have a separate accuracy gate.

## Prospective blank storage

The optional **Share disk space for new digitally blank recordings** switch in Audio settings only admits captures beginning after activation. Each track needs complete continuous source coverage, exact zero across every original hardware channel, and a full native AAC decode to the expected number of zero samples. A missing clock, a mixed-down cancellation, a nonzero quiet voice or a legacy file lacks that proof.

Retrace encodes an eligible recording in a private journal directory. It compares complete encoded bytes and source provenance. APFS can then share extents with a prior eligible recording on the same track. Each observation receives its own independently playable file and a **Verified blank** timeline entry. The native raw row commits before the public file link. Only after the exact manifest and raw row exist can Retrace retire private staging names. The accounting distinguishes allocated blocks retired from the observed volume free-space change. APFS snapshots and neighbouring writes can change the observed figure.

A crash before public linking leaves a private staged file. Recovery checks the persisted source scope and complete decode and reuses the journal ID. After a confirmed five-minute erasure, Retrace reconciles the private AAC against its original track and capture clock. The native cutter preserves samples outside either boundary in a separately verified 24-bit lossless file. The surviving samples keep their original playback anchors and a **Verified blank** timeline entry. A durable mapping precedes removal of private capture, clone and public names. The journal records which public inode its exclusive link created so interrupted retirement can resume even after both private links disappear. Missing clock proof, an unknown hardlink or a reader keeps cleanup pending. Civil dates alone cannot clear an unmapped capture. The existing historical audio audit accepts an explicit offline snapshot and reports zero bytes authorised for deletion. No historical recording is modified by this optimisation. [Offline audit instructions](../scripts/audio_storage_audit/README.md)

## Verification record

- Private SQLCipher fixtures verified matching a manual edit through re-segmentation, reopening, stale editor rejection, lexical replacement, undo and source deletion. An offline App fixture exercised search, exact playback and a deleted source. The new linked-voice restart and timed-word recovery fixtures run in the final integrated suite.
- Real native stereo fixtures covered positive and negative channels that sum to zero, an originally zero track and faint nonzero input. A real AAC decoder fixture refused a −55 dBFS recording and a wrong sample count. The overlap test checked that both retained copies carry the complete source proof.
- In one initial private APFS run, two independently encoded 15-second digitally silent files were byte-identical. They remained separately playable with distinct inodes. The retired staging file occupied 28,672 bytes and the observed volume free-space increase was 28,672 bytes. This is a single synthetic observation. The production baseline, amount of provable silence and effect of snapshots on Stuart’s library are unmeasured.
- A read-only snapshot fixture accepts a negative volume observation alongside a positive staging allocation and rejects mismatched digests. Eight historical-audit tests passed. The Python worker, companion and MCP test suites passed 25, 67 and 31 tests respectively.
- The staged-erasure integration fixture covers 15-second private AAC files crossing both boundaries, five-second overlaps, clone and public aliases, a foreign hardlink, and interruptions before the encoded digest, during ordinary alias retirement and after the native erasure commit. It checks canonical 24-bit samples and original playback anchors. Integrated execution is tracked in the release validation journal.
- Source and fixture acceptance are tracked separately from installed builds, physical speaker naming and historical erasure approvals.
