"""Owned inference self-test and liveness for the primary quality worker."""

from contextlib import contextmanager
import os
import signal
import sqlite3
import subprocess
import threading
import time

from audio_worker.readiness import EXIT_CODES, locked_runtime
from .execution import heartbeat, report_worker_state, stop_and_join, worker_environment


@contextmanager
def liveness(queue):
    # Account for slow native context inference and model hashing without
    # sharing the worker connection or renewing somebody else's execution lease.
    stopped = threading.Event()
    heartbeat(queue.db)

    def maintain():
        db = sqlite3.connect(
            queue.root / "delivery.sqlite", timeout=0.5, isolation_level=None
        )
        try:
            while not stopped.wait(1):
                try:
                    heartbeat(db)
                except sqlite3.OperationalError:
                    # Consumers naturally stop trusting a heartbeat after 5s.
                    continue
        finally:
            db.close()

    thread = threading.Thread(target=maintain, name="retrace-worker-heartbeat")
    thread.start()
    try:
        yield
    finally:
        stopped.set()
        thread.join()
        report_worker_state(queue.db, "unavailable", "worker_offline")


def check_primary(db, outlook, *, timeout=180):
    # Probe outside the long-running process. It frees model memory before the
    # leased child loads its models and is joined if the worker shuts down.
    report_worker_state(db, "checking")
    runtime, _ = locked_runtime()
    python = runtime / "bin/python"
    if not (runtime / ".retrace-ready").is_file() or not os.access(python, os.X_OK):
        report_worker_state(db, "unavailable", "runtime_missing")
        return False
    # A service SIGTERM may arrive while Popen is creating the child. Latch
    # it until we own the process group so every graceful exit can reap it.
    with _probe_shutdown() as stopping:
        try:
            process = subprocess.Popen(
                [str(python), "-sP", "-m", "audio_worker.readiness", "--outlook", str(outlook)],
                env=worker_environment(),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError:
            report_worker_state(db, "unavailable", "runtime_missing")
            return False
        deadline = time.monotonic() + timeout
        try:
            while not stopping.is_set():
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    status = EXIT_CODES["fixture_failed"]
                    break
                try:
                    status = process.wait(timeout=min(remaining, 0.2))
                    break
                except subprocess.TimeoutExpired:
                    continue
        finally:
            stop_and_join(process)
    if status == 0:
        report_worker_state(db, "ready")
        return True
    reason = next(
        (name for name, code in EXIT_CODES.items() if code == status), "fixture_failed"
    )
    report_worker_state(db, "unavailable", reason)
    return False


@contextmanager
def _probe_shutdown():
    stopping = threading.Event()
    if threading.current_thread() is not threading.main_thread():
        yield stopping
        return
    previous = signal.signal(signal.SIGTERM, lambda *_: stopping.set())
    try:
        yield stopping
    finally:
        signal.signal(signal.SIGTERM, previous)
        if stopping.is_set():
            raise SystemExit(128 + signal.SIGTERM)
