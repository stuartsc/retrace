"""Confirmed five-minute intervals for this companion's authenticated delivery store."""

from __future__ import annotations

import hashlib
import math
import os
import stat
from fractions import Fraction

from .contract import (
    CompanionError,
    MAX_JOB,
    MAX_RESULT,
    decode,
    digest,
    encode,
    identifier,
    integer,
    shape,
    validate_job,
    validate_result,
)


def initialise(db):
    for sql in (
        """CREATE TABLE IF NOT EXISTS privacy_intervals(
            id TEXT PRIMARY KEY, store TEXT NOT NULL, lower_ms INTEGER NOT NULL,
            upper_ms INTEGER NOT NULL, scan_cursor INTEGER NOT NULL DEFAULT 0,
            scanned INTEGER NOT NULL DEFAULT 0)""",
        """CREATE TABLE IF NOT EXISTS privacy_retire_cursor(interval_id TEXT PRIMARY KEY,job_id TEXT NOT NULL) WITHOUT ROWID""",
        "CREATE INDEX IF NOT EXISTS privacy_store_time ON privacy_intervals(store,lower_ms,upper_ms)",
        """CREATE TABLE IF NOT EXISTS privacy_source_cuts(interval_id TEXT NOT NULL,track TEXT NOT NULL,
            generation TEXT NOT NULL,continuity TEXT NOT NULL,lo INTEGER NOT NULL,hi INTEGER NOT NULL,
            PRIMARY KEY(interval_id,track,generation,continuity,lo,hi)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_jobs(
            job_id TEXT PRIMARY KEY, kind TEXT NOT NULL, retired INTEGER NOT NULL DEFAULT 0)""",
        """CREATE TABLE IF NOT EXISTS privacy_interval_jobs(
            interval_id TEXT NOT NULL,job_id TEXT NOT NULL, PRIMARY KEY(interval_id,job_id)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_object_intents(
            job_id TEXT NOT NULL,object_id TEXT NOT NULL,store TEXT NOT NULL,
            lower_ms INTEGER NOT NULL,upper_ms INTEGER NOT NULL,
            PRIMARY KEY(job_id,object_id)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_retire_plan(
            job_id TEXT PRIMARY KEY, native_id TEXT, ready INTEGER NOT NULL DEFAULT 0)""",
        """CREATE TABLE IF NOT EXISTS privacy_retire_files(
            job_id TEXT NOT NULL, folder TEXT NOT NULL, name TEXT NOT NULL, hash TEXT NOT NULL,
            PRIMARY KEY(job_id,folder,name)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_execution_joined(job_id TEXT PRIMARY KEY) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_intent_samples(job_id TEXT NOT NULL,track TEXT NOT NULL,generation TEXT NOT NULL,
           continuity TEXT NOT NULL,lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(job_id,track,generation,continuity,lo,hi)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_whole_objects(interval_id TEXT NOT NULL,object_id TEXT NOT NULL,
           PRIMARY KEY(interval_id,object_id)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_object_reclaims(interval_id TEXT NOT NULL,object_id TEXT NOT NULL,
           PRIMARY KEY(interval_id,object_id)) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_retired_uploads(job_id TEXT PRIMARY KEY) WITHOUT ROWID""",
        """CREATE TABLE IF NOT EXISTS privacy_classification(job_id TEXT PRIMARY KEY,spans BLOB NOT NULL) WITHOUT ROWID""",
        "CREATE INDEX IF NOT EXISTS privacy_intent_object ON privacy_object_intents(object_id)",
    ):
        db.execute(sql)


def source_ranges(job):
    """Native source time and every included piece of evidence; the upload time alone is insufficient."""
    if job["kind"] == "context":
        observed = Fraction(job["observedAt"])
        yield observed, observed  # An observed instant is in [start,end) at its start.
        for item in job["context"]["evidence"]:
            yield Fraction(item["start"]), Fraction(item["end"])
        return
    speaker = job["speaker"]
    for key in ("sourceIdentity", "firstPassSourceIdentity"):
        clock = speaker.get(key)
        if clock is not None:
            start = Fraction(clock["approximateOrigin"]) + Fraction(
                clock["startSample"] * 1000, clock["sampleRate"]
            )
            yield (
                start,
                start + Fraction(clock["sampleCount"] * 1000, clock["sampleRate"]),
            )


def intersects(left, right, lower, upper):
    return left < upper and (right > lower if left != right else left >= lower)


def matching(db, job):
    ranges = list(source_ranges(job))
    lower = math.floor(min(item[0] for item in ranges))
    upper = math.floor(max(item[1] for item in ranges)) + 1
    rows = db.execute(
        "SELECT id,lower_ms,upper_ms FROM privacy_intervals WHERE store=? AND lower_ms<? AND upper_ms>?",
        (identifier(job["sourceStoreID"]), upper, lower),
    )
    hits = {
        row[0]
        for row in rows
        if any(intersects(a, b, row[1], row[2]) for a, b in ranges)
    }
    if job["kind"] == "speaker":
        speaker = job["speaker"]
        for field in ("sourceIdentity", "firstPassSourceIdentity"):
            sample = speaker.get(field)
            if sample:
                first = sample["startSample"]
                hits.update(
                    r[0]
                    for r in db.execute(
                        """SELECT c.interval_id FROM privacy_source_cuts c
                    JOIN privacy_intervals i ON i.id=c.interval_id WHERE i.store=? AND c.track=? AND c.generation=?
                    AND c.continuity=? AND c.lo<? AND c.hi>?""",
                        (
                            identifier(job["sourceStoreID"]),
                            speaker.get("source", "microphone"),
                            identifier(sample["recordingGeneration"]),
                            identifier(sample["continuityID"]),
                            first + sample["sampleCount"],
                            first,
                        ),
                    )
                )
    return hits


def has_intervals(db):
    return db.execute("SELECT 1 FROM privacy_intervals LIMIT 1").fetchone() is not None


def unscanned(db, job_id):
    return bool(
        db.execute(
            """SELECT EXISTS(SELECT 1 FROM privacy_intervals i JOIN jobs j ON j.id=?
        WHERE i.scanned=0 AND j.rowid>i.scan_cursor)""",
            (job_id,),
        ).fetchone()[0]
    )


def checked_job(db, job_id, job=None):
    if job is None and unscanned(db, job_id):
        raise CompanionError("privacy_inventory_pending")
    if db.execute(
        "SELECT 1 FROM privacy_jobs WHERE job_id=? UNION SELECT 1 FROM privacy_retired_uploads WHERE job_id=?",
        (job_id, job_id),
    ).fetchone() or (job is not None and has_intervals(db) and matching(db, job)):
        raise CompanionError("deleted_interval")


def register(queue, job_id, data):
    """Bind an upcoming object upload to a validated capture span without retaining text while it is in transit."""
    digest(job_id)
    if hashlib.sha256(data).hexdigest() != job_id:
        raise CompanionError("request_digest")
    job = decode(data, MAX_JOB)
    validate_job(job)
    if job["kind"] != "speaker":
        raise CompanionError("invalid_kind")
    # One range enclosing every recognition window is conservative for an intent;
    # publication of the final request independently checks each actual evidence span.
    spans = list(source_ranges(job))
    lower, upper = (
        math.floor(min(s for s, _ in spans)),
        math.ceil(max(e for _, e in spans)),
    )
    db = queue.db
    db.execute("BEGIN IMMEDIATE")
    try:
        checked_job(db, job_id, job)
        existing = db.execute(
            "SELECT 1 FROM privacy_object_intents WHERE job_id=? LIMIT 1", (job_id,)
        ).fetchone()
        if (
            not existing
            and db.execute(
                "SELECT count(DISTINCT job_id) FROM privacy_object_intents"
            ).fetchone()[0]
            >= queue.max_jobs
        ):
            raise CompanionError("queue_capacity")
        for field in ("sourceIdentity", "firstPassSourceIdentity"):
            clock = job["speaker"].get(field)
            if clock:
                db.execute(
                    "INSERT OR IGNORE INTO privacy_intent_samples VALUES(?,?,?,?,?,?)",
                    (
                        job_id,
                        job["speaker"].get("source", "microphone"),
                        identifier(clock["recordingGeneration"]),
                        identifier(clock["continuityID"]),
                        clock["startSample"],
                        clock["startSample"] + clock["sampleCount"],
                    ),
                )
        db.executemany(
            "INSERT OR IGNORE INTO privacy_object_intents VALUES(?,?,?,?,?)",
            (
                (
                    job_id,
                    media["sha256"],
                    identifier(job["sourceStoreID"]),
                    lower,
                    upper,
                )
                for media in job["speaker"]["media"]
            ),
        )
        db.commit()
    except BaseException:
        db.rollback()
        raise


# Every matching store needs trustworthy source provenance. A legacy intent with
# missing clocks must neither admit replay nor disappear from the receipt.
INTENT_INTERSECTS = """(p.store=i.store AND (
    (p.lower_ms<i.upper_ms AND p.upper_ms>i.lower_ms)
    OR NOT EXISTS(SELECT 1 FROM privacy_intent_samples s WHERE s.job_id=p.job_id)
    OR EXISTS(SELECT 1 FROM privacy_intent_samples s JOIN privacy_source_cuts c ON c.interval_id=i.id
        AND c.track=s.track AND c.generation=s.generation AND c.continuity=s.continuity
        AND s.lo<c.hi AND s.hi>c.lo WHERE s.job_id=p.job_id)))"""


def admit_object(db, object_id, job_id):
    if job_id is None and not has_intervals(db):
        return  # Compatibility for a peer that has never accepted an erasure.
    if job_id is None:
        raise CompanionError("source_intent_required")
    digest(job_id)
    checked_job(db, job_id)
    valid = db.execute(
        f"""SELECT 1 FROM privacy_object_intents p WHERE job_id=? AND object_id=?
        AND NOT EXISTS(SELECT 1 FROM privacy_intervals i WHERE {INTENT_INTERSECTS})
        AND NOT EXISTS(SELECT 1 FROM privacy_whole_objects w WHERE w.object_id=p.object_id
            AND EXISTS(SELECT 1 FROM privacy_object_reclaims x WHERE x.object_id=w.object_id))
        """,
        (job_id, object_id),
    ).fetchone()
    if not valid:
        raise CompanionError("source_intent_required")


def mark(db, interval_id, job_id, job):
    kind = job["kind"]
    classification = {"kind": kind, "sourceStoreID": job["sourceStoreID"]}
    if kind == "speaker":
        classification["speaker"] = {
            k: v
            for k, v in job["speaker"].items()
            if k in ("source", "sourceIdentity", "firstPassSourceIdentity")
        }
    else:
        classification["observedAt"] = job["observedAt"]
        classification["context"] = {
            "evidence": [
                {k: e[k] for k in ("start", "end")} for e in job["context"]["evidence"]
            ]
        }
    db.execute(
        "INSERT OR IGNORE INTO privacy_classification VALUES(?,?)",
        (job_id, encode(classification)),
    )

    db.execute(
        "INSERT OR IGNORE INTO privacy_interval_jobs VALUES(?,?)", (interval_id, job_id)
    )
    db.execute(
        "INSERT OR IGNORE INTO privacy_jobs(job_id,kind) VALUES(?,?)", (job_id, kind)
    )
    db.execute(
        "UPDATE execution_grants SET revoked=1 WHERE job_id=? AND revoked=0", (job_id,)
    )


def content(queue, folder, name, limit):
    from .queue import read_private

    path = queue.root / folder / name
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or info.st_uid != os.geteuid()
        or stat.S_IMODE(info.st_mode) != 0o600
    ):
        raise CompanionError("unsafe_publication")
    return read_private(path, limit)


def plan_retirement(queue, interval, job_id, kind):
    """Persist object identities before unlink. A crash can then resume even with no request file."""
    db = queue.db
    if db.execute(
        "SELECT 1 FROM privacy_retire_plan WHERE job_id=?", (job_id,)
    ).fetchone():
        return
    row = db.execute(
        "SELECT state,payload,result_digest FROM jobs WHERE id=?", (job_id,)
    ).fetchone()
    if row is None:
        raise CompanionError("privacy_cleanup_pending")
    if (
        row[0] == "running"
        and db.execute(
            "SELECT 1 FROM privacy_execution_joined WHERE job_id=?", (job_id,)
        ).fetchone()
        is None
    ):
        return
    job = decode(queue._request_data(job_id, row[1]), MAX_JOB)
    validate_job(job)
    if interval not in matching(db, job):
        raise CompanionError("privacy_cleanup_pending")
    native_id = None
    files = []

    def target(folder, name, data, limit, check=None):
        existing = content(queue, folder, name, limit)
        if existing is None:
            return
        if data is not None and existing != data:
            raise CompanionError("publication_conflict")
        if check is not None:
            check(existing)
        files.append((job_id, folder, name, hashlib.sha256(existing).hexdigest()))

    lo, hi = db.execute(
        "SELECT lower_ms,upper_ms FROM privacy_intervals WHERE id=?", (interval,)
    ).fetchone()
    inner_lo, inner_hi = (lo, hi) if hi - lo == 300_000 else (lo + 1, hi - 1)
    if kind == "context" and not any(
        intersects(a, b, inner_lo, inner_hi) for a, b in source_ranges(job)
    ):
        return  # One ambiguous civil-clock tick cannot authorise physical removal.
    if kind == "speaker":
        # The originating Mac proves the cut in *original sample coordinates*. Approximate civil-clock
        # values are read fences only. A partial/unknown generation needs a verified replacement first.
        speaker = job["speaker"]
        track = speaker.get("source", "microphone")
        for field in ("sourceIdentity", "firstPassSourceIdentity"):
            clock = speaker.get(field)
            if clock is None:
                continue
            cursor = clock["startSample"]
            end = cursor + clock["sampleCount"]
            for lower, upper in db.execute(
                """SELECT lo,hi FROM privacy_source_cuts WHERE interval_id=? AND track=?
                AND generation=? AND continuity=? AND lo<? AND hi>? ORDER BY lo""",
                (
                    interval,
                    track,
                    identifier(clock["recordingGeneration"]),
                    identifier(clock["continuityID"]),
                    end,
                    cursor,
                ),
            ):
                if lower > cursor:
                    break
                cursor = max(cursor, upper)
            if cursor < end:
                return
        if any(
            os.path.lexists(queue.root / "objects" / (medium["sha256"] + ".m4a"))
            for medium in job["speaker"]["media"]
        ):
            return
        from .worker import audio_request
        from audio_worker.contract import Job, load_result

        request = audio_request(job)
        metadata = encode(request)
        native_id = hashlib.sha256(metadata).hexdigest()
        target("audio-jobs", native_id + ".job.json", metadata, MAX_JOB)
        parsed = Job.parse(request, native_id)
        recipes = list((queue.root / "audio-results").iterdir())
        if len(recipes) > 128:
            raise CompanionError("privacy_cleanup_pending")
        for folder in recipes:
            recipe = digest(folder.name)
            if (
                folder.is_symlink()
                or not folder.is_dir()
                or folder.stat().st_uid != os.geteuid()
                or folder.stat().st_mode & 0o077
            ):
                raise CompanionError("unsafe_directory")
            name = native_id + ".json"
            target(
                "audio-results/" + recipe,
                name,
                None,
                MAX_RESULT,
                lambda _: load_result(folder / name, parsed),
            )
            repair = hashlib.sha256(
                encode(
                    {
                        "stage": "repair",
                        "recipe": "normalised-pcm-v1",
                        "audio": native_id,
                        "qualityRecipe": recipe,
                    }
                )
            ).hexdigest()

            def check_candidate(data):
                shape(decode(data, MAX_RESULT), {"original", "candidate"})

            target(
                "audio-jobs",
                repair + ".candidate.json",
                None,
                MAX_RESULT,
                check_candidate,
            )
    name = job_id + ".json"
    target("request-archive", name, queue._request_data(job_id, row[1]), MAX_JOB)

    def check_result(data):
        validate_result(decode(data, MAX_RESULT), job, job_id)
        if row[2] and hashlib.sha256(data).hexdigest() != row[2]:
            raise CompanionError("result_digest")

    target("results", name, None, MAX_RESULT, check_result)
    target("execution-results", name, None, MAX_RESULT, check_result)
    db.executemany("INSERT INTO privacy_retire_files VALUES(?,?,?,?)", files)
    db.execute("INSERT INTO privacy_retire_plan VALUES(?,?,1)", (job_id, native_id))


def retire(queue, job_id):
    db = queue.db
    # All derived names were obtained from validated, content-addressed parent
    # requests. Verify the path inode again under the same private directory.
    for folder, name, expected in db.execute(
        "SELECT folder,name,hash FROM privacy_retire_files WHERE job_id=?", (job_id,)
    ).fetchall():
        directory = os.open(
            queue.root / folder, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
        )
        try:
            info = os.fstat(directory)
            if info.st_uid != os.geteuid() or info.st_mode & 0o077:
                raise CompanionError("unsafe_directory")
            data = content(queue, folder, name, max(MAX_JOB, MAX_RESULT))
            if data is not None:
                if hashlib.sha256(data).hexdigest() != expected:
                    raise CompanionError("publication_conflict")
                os.unlink(name, dir_fd=directory)
            os.fsync(directory)
        finally:
            os.close(directory)
    for table, field in [
        ("job_objects", "job_id"),
        ("execution_grants", "job_id"),
        ("privacy_object_intents", "job_id"),
        ("privacy_retire_files", "job_id"),
        ("privacy_retire_plan", "job_id"),
        ("privacy_execution_joined", "job_id"),
        ("jobs", "id"),
    ]:
        db.execute(f"DELETE FROM {table} WHERE {field}=?", (job_id,))
    db.execute("UPDATE privacy_jobs SET retired=1 WHERE job_id=?", (job_id,))


def confirm(queue, receipt_id, raw):
    """Commit the denial before inventory or unlink; callers retry the same content-addressed command."""
    digest(receipt_id)
    if hashlib.sha256(raw).hexdigest() != receipt_id:
        raise CompanionError("request_digest")
    command = decode(raw, 128 * 1024)
    shape(
        command,
        {
            "version",
            "intervalID",
            "sourceStoreID",
            "startMilliseconds",
            "endMilliseconds",
        },
        {"verifiedSamples", "verifiedWholeObjects", "sourceCoverageComplete"},
    )
    integer(command["version"], 1, 1)
    store, key = identifier(command["sourceStoreID"]), identifier(command["intervalID"])
    lo = integer(command["startMilliseconds"], 0, 253_402_300_000_000)
    hi = integer(command["endMilliseconds"], lo + 300_000, lo + 300_001)
    db = queue.db
    db.execute("BEGIN IMMEDIATE")
    try:
        current = db.execute(
            "SELECT store,lower_ms,upper_ms FROM privacy_intervals WHERE id=?", (key,)
        ).fetchone()
        if current and tuple(current) != (store, lo, hi):
            raise CompanionError("privacy_command_conflict")
        if not current:
            db.execute(
                "INSERT INTO privacy_intervals(id,store,lower_ms,upper_ms) VALUES(?,?,?,?)",
                (key, store, lo, hi),
            )
            # A pre-feature process must not reopen this same queue and bypass the fence.
            db.execute("PRAGMA user_version=3")
        # The tombstone must survive even if the first archive read fails. Worker admission fences
        # existing, unscanned rows until the bounded inventory has identified which grants to revoke.
        complete = command.get("sourceCoverageComplete", True)
        if type(complete) is not bool:
            raise CompanionError("invalid_source_cuts")
        cuts = command.get("verifiedSamples", [])
        before_cuts = db.total_changes
        if not isinstance(cuts, list) or len(cuts) > 512:
            raise CompanionError("invalid_source_cuts")
        for cut in cuts:
            shape(cut, {"track", "generation", "continuity", "lo", "hi"})
            if cut["track"] not in ("microphone", "system"):
                raise CompanionError("invalid_source_cuts")
            lo_sample = integer(cut["lo"], 0, 2**63 - 2)
            hi_sample = integer(cut["hi"], lo_sample + 1, 2**63 - 1)
            db.execute(
                "INSERT OR IGNORE INTO privacy_source_cuts VALUES(?,?,?,?,?,?)",
                (
                    key,
                    cut["track"],
                    identifier(cut["generation"]),
                    identifier(cut["continuity"]),
                    lo_sample,
                    hi_sample,
                ),
            )
        whole = command.get("verifiedWholeObjects", [])
        if not isinstance(whole, list) or len(whole) > 512:
            raise CompanionError("invalid_source_cuts")
        for hashed in whole:
            db.execute(
                "INSERT OR IGNORE INTO privacy_whole_objects VALUES(?,?)",
                (key, digest(hashed)),
            )
        if db.total_changes > before_cuts:
            db.execute(
                "UPDATE privacy_intervals SET scan_cursor=0,scanned=0 WHERE id=?",
                (key,),
            )
        db.commit()
    except BaseException:
        db.rollback()
        raise
    receipt = advance(queue, key)
    if not complete:
        receipt["state"] = "cleanupPending"
    receipt["commandSHA256"] = receipt_id
    return receipt


def advance(queue, key):
    db = queue.db
    db.execute("PRAGMA secure_delete=ON")
    if db.execute("PRAGMA secure_delete").fetchone()[0] != 1:
        raise CompanionError("privacy_cleanup_pending")
    # Inventory is durable before retiring any archived request that the inventory needs.
    db.execute("BEGIN IMMEDIATE")
    try:
        store, cursor, scanned = db.execute(
            "SELECT store,scan_cursor,scanned FROM privacy_intervals WHERE id=?", (key,)
        ).fetchone()
        if not scanned:
            rows = db.execute(
                "SELECT rowid,id,payload FROM jobs WHERE rowid>? ORDER BY rowid LIMIT 33",
                (cursor,),
            ).fetchall()
            for rowid, job_id, payload in rows[:32]:
                # A previous interval can be partway through an independently
                # journalled unlink of this same job. Its permanent ID denial
                # survives and receipts wait for the physical join.
                known = db.execute(
                    "SELECT spans FROM privacy_classification WHERE job_id=?", (job_id,)
                ).fetchone()
                if known:
                    job = decode(known[0], MAX_JOB)
                else:
                    job = decode(queue._request_data(job_id, payload), MAX_JOB)
                    validate_job(job)
                if key in matching(db, job):
                    mark(db, key, job_id, job)
                cursor = rowid
            scanned = len(rows) <= 32
            db.execute(
                "UPDATE privacy_intervals SET scan_cursor=?,scanned=? WHERE id=?",
                (cursor, scanned, key),
            )
        db.commit()
    except BaseException:
        db.rollback()
        raise
    retire_empty_intents(queue, key)
    retire_whole_objects(queue, key)
    db.execute("BEGIN IMMEDIATE")
    try:
        jobs = db.execute(
            """SELECT p.job_id,p.kind FROM privacy_jobs p JOIN privacy_interval_jobs i USING(job_id)
            WHERE i.interval_id=? AND p.retired=0
            AND NOT EXISTS(SELECT 1 FROM privacy_retire_plan r WHERE r.job_id=p.job_id)
            ORDER BY (p.job_id > coalesce((SELECT job_id FROM privacy_retire_cursor WHERE interval_id=?),'')) DESC,p.job_id
            LIMIT 32""",
            (key, key),
        ).fetchall()
        for job_id, kind in jobs:
            plan_retirement(queue, key, job_id, kind)
        if jobs:
            db.execute(
                "INSERT OR REPLACE INTO privacy_retire_cursor VALUES(?,?)",
                (key, jobs[-1][0]),
            )
        db.commit()
    except BaseException:
        db.rollback()
        raise
    db.execute("BEGIN IMMEDIATE")
    try:
        for (job_id,) in db.execute(
            """SELECT r.job_id FROM privacy_retire_plan r
            JOIN privacy_interval_jobs i USING(job_id) WHERE i.interval_id=? LIMIT 16""",
            (key,),
        ).fetchall():
            retire(queue, job_id)
        db.commit()
    except BaseException:
        db.rollback()
        raise
    pending = db.execute(
        """SELECT count(*) FROM privacy_interval_jobs i JOIN privacy_jobs p USING(job_id)
        WHERE i.interval_id=? AND p.retired=0""",
        (key,),
    ).fetchone()[0]
    # A legacy staged object may not yet be associated with any request. Its timestamp
    # is unknowable. Neither deletion of that file nor a success receipt is justified.
    unknown = db.execute("""SELECT EXISTS(SELECT 1 FROM staged_objects o
        WHERE NOT EXISTS(SELECT 1 FROM job_objects j WHERE j.object_id=o.id)
        AND NOT EXISTS(SELECT 1 FROM privacy_object_intents p WHERE p.object_id=o.id))""").fetchone()[
        0
    ]
    intersecting_intent = db.execute(
        f"""SELECT EXISTS(SELECT 1 FROM privacy_object_intents p JOIN privacy_intervals i ON i.id=?
        WHERE {INTENT_INTERSECTS})""",
        (key,),
    ).fetchone()[0]
    checkpoint = None
    complete = False
    if (
        scanned
        and not pending
        and not unknown
        and not intersecting_intent
        and accounted_files(queue, key)
    ):
        busy, log, checkpointed = db.execute(
            "PRAGMA wal_checkpoint(TRUNCATE)"
        ).fetchone()
        wal = queue.root / "delivery.sqlite-wal"
        try:
            size = wal.stat().st_size
            checkpoint = {
                "busy": busy,
                "log": log,
                "checkpointed": checkpointed,
                "walBytes": size,
            }
            complete = busy == 0 and log == checkpointed and size == 0
        except FileNotFoundError:
            pass
    return {
        "version": 1,
        "intervalID": key,
        "sourceStoreID": store,
        "state": "erased" if complete else "cleanupPending",
        "checkpoint": checkpoint,
    }


def accounted_files(queue, interval):
    """A private filename alone does not prove ownership. Unknown/older layouts remain pending."""
    db = queue.db
    store, lower, upper = db.execute(
        "SELECT store,lower_ms,upper_ms FROM privacy_intervals WHERE id=?", (interval,)
    ).fetchone()
    names = 0
    native = {}

    def entries(path):
        nonlocal names
        if path.is_symlink():
            raise CompanionError("unsafe_directory")
        if not path.exists():
            return
        with os.scandir(path) as listing:
            for entry in listing:
                names += 1
                if names > 8192 or entry.is_symlink() or entry.name.startswith("."):
                    raise CompanionError("privacy_inventory_pending")
                yield entry

    try:
        for folder in (
            "objects",
            "results",
            "request-archive",
            "execution-results",
            "audio-jobs",
        ):
            for file in entries(queue.root / folder):
                if not file.is_file(follow_symlinks=False):
                    return False
                if folder == "objects":
                    if not file.name.endswith(".m4a"):
                        return False
                    source = digest(file.name[:-4])
                    if not db.execute(
                        "SELECT 1 FROM staged_objects WHERE id=? UNION SELECT 1 FROM job_objects WHERE object_id=?",
                        (source, source),
                    ).fetchone():
                        return False
                elif folder == "audio-jobs":
                    # A native request identifies exact source clock and an approximate civil interval.
                    # Historical repair candidates have no independent source inside their payload.
                    if not file.name.endswith(".job.json"):
                        return False
                    from audio_worker.contract import Job

                    raw = content(queue, folder, file.name, MAX_JOB)
                    name = digest(file.name[:-9])
                    if raw is None or hashlib.sha256(raw).hexdigest() != name:
                        return False
                    value = Job.parse(decode(raw, MAX_JOB), name)
                    start = value.start_ms
                    if identifier(value.store_id) == store:
                        if intersects(
                            start,
                            start + Fraction(value.sample_count * 1000, 16000),
                            lower,
                            upper,
                        ):
                            return False
                        if (
                            value.recording_generation is None
                            or value.continuity_id is None
                            or value.start_sample is None
                        ):
                            return False  # Older native jobs carry no source-safe clock-step proof.
                        if db.execute(
                            """SELECT 1 FROM privacy_source_cuts WHERE interval_id=? AND track=?
                            AND generation=? AND continuity=? AND lo<? AND hi>? LIMIT 1""",
                            (
                                interval,
                                value.source,
                                identifier(value.recording_generation),
                                identifier(value.continuity_id),
                                value.start_sample + value.sample_count,
                                value.start_sample,
                            ),
                        ).fetchone():
                            return False
                    native[name] = value
                else:
                    if (
                        not file.name.endswith(".json")
                        or not db.execute(
                            "SELECT 1 FROM jobs WHERE id=?", (digest(file.name[:-5]),)
                        ).fetchone()
                    ):
                        return False
        for recipe in entries(queue.root / "audio-results"):
            if not recipe.is_dir(follow_symlinks=False):
                return False
            digest(recipe.name)
            for file in entries(queue.root / "audio-results" / recipe.name):
                if (
                    not file.is_file(follow_symlinks=False)
                    or not file.name.endswith(".json")
                    or file.name[:-5] not in native
                ):
                    return False
    except (OSError, ValueError, CompanionError):
        return False
    return True


def retire_whole_objects(queue, key):
    """Only the canonical Mac can attest the entire immutable AAC was inside the cut.
    A read owner, unclassified intent, other surviving consumer or absent proof keeps it.
    Journal before unlink so a crash can resume after either the file or database step."""
    db = queue.db
    db.execute("BEGIN IMMEDIATE")
    try:
        # A binary can be present before its job exists. Matching is against its *registered exact
        # source* as well as civil time; an older unbound pre-job object cannot qualify for unlink.
        db.execute(
            f"""INSERT OR IGNORE INTO privacy_object_reclaims(interval_id,object_id)
           SELECT w.interval_id,w.object_id FROM privacy_whole_objects w JOIN staged_objects o ON o.id=w.object_id
           WHERE w.interval_id=? AND (EXISTS(SELECT 1 FROM privacy_object_intents p JOIN privacy_intervals i ON i.id=w.interval_id
               WHERE p.object_id=o.id AND {INTENT_INTERSECTS})
             OR EXISTS(SELECT 1 FROM job_objects j JOIN privacy_interval_jobs i ON i.job_id=j.job_id
               WHERE i.interval_id=w.interval_id AND j.object_id=o.id))""",
            (key,),
        )
        db.commit()
    except BaseException:
        db.rollback()
        raise
    db.execute("BEGIN IMMEDIATE")
    try:
        for (object_id,) in db.execute(
            "SELECT object_id FROM privacy_object_reclaims WHERE interval_id=? LIMIT 32",
            (key,),
        ).fetchall():
            owners = db.execute(
                """SELECT job_id FROM privacy_object_intents WHERE object_id=?
                UNION SELECT job_id FROM job_objects WHERE object_id=?""",
                (object_id, object_id),
            ).fetchall()
            if not owners:
                continue
            available = True
            for (job_id,) in owners:
                registered = db.execute(
                    f"""SELECT EXISTS(SELECT 1 FROM privacy_object_intents p JOIN privacy_intervals i ON i.id=?
                    WHERE p.object_id=? AND p.job_id=? AND EXISTS(SELECT 1 FROM privacy_intent_samples s WHERE s.job_id=p.job_id)
                    AND {INTENT_INTERSECTS})""",
                    (key, object_id, job_id),
                ).fetchone()[0]
                known = db.execute(
                    "SELECT EXISTS(SELECT 1 FROM privacy_interval_jobs WHERE interval_id=? AND job_id=?)",
                    (key, job_id),
                ).fetchone()[0]
                running = db.execute(
                    """SELECT EXISTS(SELECT 1 FROM jobs WHERE id=? AND state='running'
                    AND NOT EXISTS(SELECT 1 FROM privacy_execution_joined WHERE job_id=?))""",
                    (job_id, job_id),
                ).fetchone()[0]
                if running or not (registered or known):
                    available = False
                    break
            if not available:
                continue
            row = db.execute(
                "SELECT byte_count FROM staged_objects WHERE id=?", (object_id,)
            ).fetchone()
            if row is None:
                continue
            folder = os.open(
                queue.root / "objects", os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
            )
            name = object_id + ".m4a"
            try:
                try:
                    fd = os.open(
                        name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder
                    )
                except FileNotFoundError:
                    fd = None
                if fd is not None:
                    with os.fdopen(fd, "rb") as stream:
                        before = os.fstat(fd)
                        if (
                            not stat.S_ISREG(before.st_mode)
                            or before.st_uid != os.geteuid()
                            or before.st_nlink != 1
                            or before.st_mode & 0o077
                            or before.st_size != row[0]
                            or not 0 < before.st_size <= 16 * 1024 * 1024
                            or hashlib.sha256(
                                stream.read(before.st_size + 1)
                            ).hexdigest()
                            != object_id
                        ):
                            raise CompanionError("unsafe_publication")
                        named = os.stat(name, dir_fd=folder, follow_symlinks=False)
                        if (before.st_dev, before.st_ino, before.st_ctime_ns) != (
                            named.st_dev,
                            named.st_ino,
                            named.st_ctime_ns,
                        ):
                            raise CompanionError("unsafe_publication")
                        os.unlink(name, dir_fd=folder)
                os.fsync(folder)
            finally:
                os.close(folder)
            db.executemany(
                "INSERT OR IGNORE INTO privacy_retired_uploads VALUES(?)", owners
            )
            db.execute("DELETE FROM staged_objects WHERE id=?", (object_id,))
            db.execute(
                "DELETE FROM privacy_object_intents WHERE object_id=?", (object_id,)
            )
            db.execute(
                "DELETE FROM privacy_object_reclaims WHERE object_id=?", (object_id,)
            )
        db.commit()
    except BaseException:
        db.rollback()
        raise


def retire_empty_intents(queue, key):
    """A staged registration without a published file still gets a permanent replay denial."""
    db = queue.db
    db.execute("BEGIN IMMEDIATE")
    try:
        candidates = db.execute(
            f"""SELECT p.job_id,p.object_id FROM privacy_object_intents p JOIN privacy_intervals i ON i.id=?
            WHERE {INTENT_INTERSECTS} AND EXISTS(SELECT 1 FROM privacy_intent_samples s WHERE s.job_id=p.job_id)
              AND NOT EXISTS(SELECT 1 FROM staged_objects o WHERE o.id=p.object_id)
              AND NOT EXISTS(SELECT 1 FROM jobs j WHERE j.id=p.job_id) LIMIT 64""",
            (key,),
        ).fetchall()
        for job_id, object_id in candidates:
            if os.path.lexists(queue.root / "objects" / (object_id + ".m4a")):
                continue
            db.execute(
                "INSERT OR IGNORE INTO privacy_retired_uploads VALUES(?)", (job_id,)
            )
            db.execute(
                "DELETE FROM privacy_object_intents WHERE job_id=? AND object_id=?",
                (job_id, object_id),
            )
        db.commit()
    except BaseException:
        db.rollback()
        raise
