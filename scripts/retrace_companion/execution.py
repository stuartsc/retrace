"""Expiring per-attempt execution grants, enforced outside native inference.

The sender grants 120 seconds at most. Grants more than five seconds away from
receiver UTC are refused. Expiry is converted once to the receiver's monotonic
clock, so a later wall-clock change cannot extend inference. A restarted worker
revokes old grants. Retain the attempt until the immutable job is acknowledged,
so delayed publication cannot turn leased work into a legacy remote-only job.
"""

from __future__ import annotations

import math
import os
import signal
import subprocess
import sys
import time

from audio_worker.readiness import EXIT_CODES, REASONS, WorkerFault, locked_runtime

from . import privacy
from .contract import CompanionError, REPAIR_DEFERRAL_EXITS, digest, shape

MAX_LEASE = 120
MAX_ACTIVE_GRANTS = 256
CLOCK_ALLOWANCE = 5
JOIN_ALLOWANCE = 5


def lease_clock():
    # Darwin's time.monotonic() wraps mach_absolute_time (excludes sleep).
    # Both the watchdog and the receiver must expire a grant across sleep.
    if sys.platform == "darwin":
        return time.clock_gettime(time.CLOCK_MONOTONIC_RAW)
    if hasattr(time, "CLOCK_BOOTTIME"):
        return time.clock_gettime(time.CLOCK_BOOTTIME)
    return time.monotonic()


def initialize(db):
    privacy.initialise(db)
    db.execute("""CREATE TABLE IF NOT EXISTS execution_grants(
        job_id TEXT PRIMARY KEY, attempt TEXT NOT NULL, deadline REAL NOT NULL,
        revoked INTEGER NOT NULL DEFAULT 0)""")
    db.execute("""CREATE INDEX IF NOT EXISTS execution_grants_live_deadlines
        ON execution_grants(deadline) WHERE revoked=0""")
    db.execute(
        "CREATE TABLE IF NOT EXISTS execution_worker(singleton INTEGER PRIMARY KEY, heartbeat REAL NOT NULL)"
    )
    # The sole worker records its new process group before that process may
    # read the request. An interrupted release must survive a worker restart.
    db.execute("""CREATE TABLE IF NOT EXISTS execution_owner(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), job_id TEXT NOT NULL,
        pgid INTEGER NOT NULL CHECK(pgid BETWEEN 2 AND 2147483647))""")

    db.execute("""CREATE TABLE IF NOT EXISTS audio_worker_state(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), state TEXT NOT NULL, reason TEXT)""")
    db.execute("""CREATE TABLE IF NOT EXISTS audio_queue_fairness(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), recent INTEGER NOT NULL)""")
    db.execute("""CREATE TABLE IF NOT EXISTS audio_deferred_fairness(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), old_quality INTEGER NOT NULL)""")


def report_worker_state(db, state, reason=None):
    if (
        state not in ("ready", "checking", "unavailable")
        or (state == "unavailable") != (reason in REASONS)
        or (state != "unavailable" and reason is not None)
    ):
        raise ValueError("invalid_worker_state")
    db.execute(
        """INSERT INTO audio_worker_state VALUES(1,?,?) ON CONFLICT(singleton)
        DO UPDATE SET state=excluded.state,reason=excluded.reason""",
        (state, reason),
    )


def worker_status(db):
    row = db.execute("""SELECT s.state,s.reason,w.heartbeat FROM audio_worker_state s
        JOIN execution_worker w USING(singleton) WHERE s.singleton=1""").fetchone()
    if not row or not 0 <= lease_clock() - row[2] <= 5:
        return {"version": 1, "state": "unavailable", "reason": "worker_offline"}
    return {"version": 1, "state": row[0], "reason": row[1]}


def heartbeat(db):
    db.execute(
        "INSERT INTO execution_worker VALUES(1,?) ON CONFLICT(singleton) DO UPDATE SET heartbeat=excluded.heartbeat",
        (lease_clock(),),
    )


def grant(db, job_id, value):
    digest(job_id)
    shape(value, {"attempt", "issuedAt", "seconds"})
    digest(value["attempt"])
    issued, seconds = value["issuedAt"], value["seconds"]
    if (
        type(issued) not in (float, int)
        or type(seconds) is not int
        or not math.isfinite(issued)
        or not 1 <= seconds <= MAX_LEASE
        or abs(time.time() - issued) > CLOCK_ALLOWANCE
    ):
        raise CompanionError("invalid_execution_grant")
    db.execute("BEGIN IMMEDIATE")
    try:
        privacy.checked_job(db, job_id)
        if worker_status(db)["state"] != "ready":
            raise CompanionError("lease_worker_unavailable")
        current = db.execute(
            "SELECT attempt,deadline,revoked FROM execution_grants WHERE job_id=?",
            (job_id,),
        ).fetchone()
        if current and (current[0] != value["attempt"] or current[2] == 1):
            raise CompanionError("execution_fenced")
        now = lease_clock()
        already_active = current and current[2] == 0 and current[1] > now
        if not already_active:
            active_count = db.execute(
                "SELECT count(*) FROM execution_grants WHERE revoked=0 AND deadline>?",
                (now,),
            ).fetchone()[0]
            if active_count >= MAX_ACTIVE_GRANTS:
                raise CompanionError("execution_capacity")
        deadline = now + seconds
        db.execute(
            "INSERT INTO execution_grants VALUES(?,?,?,0) ON CONFLICT(job_id) DO UPDATE SET deadline=excluded.deadline,revoked=0",
            (job_id, value["attempt"], deadline),
        )
        answer = {
            "attempt": value["attempt"],
            "seconds": seconds,
            "joinAllowance": JOIN_ALLOWANCE,
            "clockAllowance": CLOCK_ALLOWANCE,
            "protocol": 1,
        }
        db.execute("COMMIT")
        return answer
    except BaseException:
        db.execute("ROLLBACK")
        raise


def permitted(db, job_id):
    if privacy.unscanned(db,job_id) or db.execute("SELECT 1 FROM privacy_jobs WHERE job_id=?", (job_id,)).fetchone():
        return False
    row = db.execute(
        "SELECT deadline,revoked FROM execution_grants WHERE job_id=?", (job_id,)
    ).fetchone()
    return row is None or (not row[1] and lease_clock() < row[0])


def revoke(db, job_id, attempt):
    digest(attempt)
    db.execute(
        "UPDATE execution_grants SET revoked=1 WHERE job_id=? AND attempt=?",
        (job_id, attempt),
    )
    row = db.execute(
        "SELECT attempt FROM execution_grants WHERE job_id=?", (job_id,)
    ).fetchone()
    if not row or row[0] != attempt:
        raise CompanionError("execution_fenced")
    state = db.execute("SELECT state FROM jobs WHERE id=?", (job_id,)).fetchone()
    # A worker restart resets "running" to "pending" before an old watchdog
    # necessarily drains decoder descendants. Neither pending state nor a free
    # direct-owner lock proves group exit. Completed publication follows the
    # supervisor's joined return; otherwise the sender must use enforced expiry.
    joined = state is None or state[0] in {"complete", "acknowledged"}
    return {"joined": joined, "attempt": attempt}


def _signal_group(group, sig, process=None):
    try:
        os.killpg(group, sig)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        # On Darwin a dying group can briefly return EPERM before ESRCH.
        # Probe only. Never repeat a denied signal or infer exit from EPERM.
        for _ in range(5):
            time.sleep(0.02)
            if process is not None:
                # Darwin can keep reporting EPERM for our own zombie until
                # the leader is reaped, even without any live descendants.
                process.poll()
            try:
                os.killpg(group, 0)
            except ProcessLookupError:
                return False
            except PermissionError:
                continue
            if sig == 0:
                return True
            break
        raise


def group_alive(group):
    return _signal_group(group, 0)


def stop_and_join(process):
    # The direct Python child can exit before an ffmpeg/native descendant.
    # Ownership is released only once the entire group has left.
    group = process.pid
    if _signal_group(group, signal.SIGTERM, process):
        deadline = time.monotonic() + 1
        while _signal_group(group, 0, process):
            if time.monotonic() >= deadline and not _signal_group(group, signal.SIGKILL, process):
                break
            process.poll()  # reap the leader while waiting for descendants
            time.sleep(0.02)
    process.wait()


def worker_environment():
    from pathlib import Path

    env = os.environ.copy()
    env.pop("PYTHONHOME", None)
    env.update(
        PYTHONPATH=str(Path(__file__).resolve().parents[1]),
        PYTHONNOUSERSITE="1",
        HF_HUB_OFFLINE="1",
        TRANSFORMERS_OFFLINE="1",
        PYANNOTE_METRICS_ENABLED="0",
    )
    return env


def supervised(queue, work, outlook, *, speaker_fd=None):
    """Models live in a child so lease expiry can stop even blocked native calls."""
    from .contract import MAX_RESULT, decode
    from .queue import read_private

    job_id = work["jobID"]
    if not permitted(queue.db, job_id):
        raise CompanionError("execution_expired")
    output = queue.root / "execution-results" / (job_id + ".json")
    output.parent.mkdir(mode=0o700, exist_ok=True)
    try:
        process = subprocess.Popen(
            [
                str(locked_runtime()[0] / "bin/python"),
                "-sP",
                "-m",
                "retrace_companion.local_job",
                "--root",
                str(queue.root),
                "--job",
                job_id,
                "--outlook",
                str(outlook),
                "--remote",
                *(["--speaker-fd", str(speaker_fd)] if speaker_fd is not None else []),
            ],
            pass_fds=(() if speaker_fd is None else (speaker_fd,)),
            env=worker_environment(),
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError as error:
        raise WorkerFault("runtime_missing") from error
    registered = False
    try:
        with process.stdin:
            if queue.db.in_transaction:
                raise CompanionError("execution_uncommitted")
            queue.db.execute(
                "INSERT INTO execution_owner(singleton,job_id,pgid) VALUES(1,?,?)",
                (job_id, process.pid),
            )
            registered = True
            if queue.db.in_transaction or not permitted(queue.db, job_id):
                raise CompanionError("execution_expired")
            process.stdin.write(b"G")
            process.stdin.flush()
            # The independent watchdog inherits the read end. EOF means
            # this supervisor disappeared even for an older, unleased job.
            while process.poll() is None:
                if not permitted(queue.db, job_id):
                    raise CompanionError("execution_expired")
                time.sleep(0.1)
        for reason, status in EXIT_CODES.items():
            if process.returncode == status:
                raise WorkerFault(reason)
        for reason, status in REPAIR_DEFERRAL_EXITS.items():
            if process.returncode == status:
                raise CompanionError(reason)
        if process.returncode != 0 or not permitted(queue.db, job_id):
            raise CompanionError("execution_failed")
        return decode(read_private(output, MAX_RESULT), MAX_RESULT)
    finally:
        stop_and_join(process)
        if registered:
            removed = queue.db.execute(
                "DELETE FROM execution_owner WHERE singleton=1 AND job_id=? AND pgid=?",
                (job_id, process.pid),
            )
            if removed.rowcount != 1:
                raise CompanionError("execution_unjoined")
