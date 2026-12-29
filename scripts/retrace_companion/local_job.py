"""One App-governed local job; no listener, daemon or history scan.

The native owner must hold refinement admission and terminate/join this process
on cancellation. --remote retains the ordinary primary-host preflight.
"""

import argparse
from contextlib import contextmanager, nullcontext
import fcntl
import hashlib
import os
from pathlib import Path
import select
import subprocess
import sys

from .contract import CompanionError, MAX_JOB, REPAIR_DEFERRAL_EXITS, decode, digest, encode, validate_job
from .queue import publish_file, read_private
from .worker import Processor


@contextmanager
def remote_monitor(root: Path, job: str):
    """Own the independent watchdog until inference and result publication finish."""
    native_lock = os.open(
        root / ("." + job + ".native.lock"),
        os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW,
        0o600,
    )
    monitor = None
    read_fd = write_fd = None
    try:
        fcntl.flock(native_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        read_fd, write_fd = os.pipe()
        monitor = subprocess.Popen(
            [
                sys.executable,
                "-m",
                "retrace_companion.lease_watchdog",
                "--supervisor-pipe",
                "--database",
                str(root / "delivery.sqlite"),
                "--job",
                job,
                "--owner",
                str(os.getpid()),
                "--ready",
                str(write_fd),
            ],
            pass_fds=(write_fd,),
            stdin=0,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        os.close(write_fd)
        write_fd = None
        if not select.select([read_fd], [], [], 3)[0] or os.read(read_fd, 1) != b"1":
            raise RuntimeError("lease_monitor_unavailable")
        os.close(read_fd)
        read_fd = None
        yield monitor
    finally:
        # Abrupt owner exit leaves this independent process alive to kill the
        # entire inference group. Orderly return joins it before releasing the
        # per-job lock; the outer supervisor then drains the inference group.
        if monitor is not None:
            monitor.terminate()
            try:
                monitor.wait(timeout=1)
            except subprocess.TimeoutExpired:
                monitor.kill()
                monitor.wait()
        for descriptor in (read_fd, write_fd):
            if descriptor is not None:
                os.close(descriptor)
        os.close(native_lock)


def await_remote_owner():
    # A crashed supervisor closes the pipe without a grant. Do not open
    # the request, a decoder or any model before the durable handoff.
    if not select.select([0], [], [], 3)[0] or os.read(0, 1) != b"G":
        raise SystemExit(2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--job", required=True)
    parser.add_argument("--outlook", type=Path, required=True)
    parser.add_argument("--threads", type=int, choices=range(1, 5), default=1)
    parser.add_argument("--remote", action="store_true")
    parser.add_argument("--speaker-fd", type=int)
    parser.add_argument("--wait-for-claim", action="store_true")
    args = parser.parse_args()
    if not args.remote:
        os.setsid()
    digest(args.job)
    if args.wait_for_claim and args.remote:
        parser.error("the local readiness handshake cannot be used for a remote lease")
    if args.remote:
        await_remote_owner()
    from audio_worker.readiness import EXIT_CODES, WorkerFault, load_backend, probe

    ready_backend = None
    if args.wait_for_claim or not args.remote:
        # Reserve the original stdout pipe for one byte. Native model libraries
        # may print progress or diagnostics; keep these off the control channel.
        signal_fd = os.dup(1) if args.wait_for_claim else None
        try:
            if signal_fd is not None:
                os.dup2(2, 1)
            try:
                ready_backend = probe(args.outlook, local=True, threads=args.threads)
            except WorkerFault as error:
                raise SystemExit(EXIT_CODES[error.reason]) from None
            if signal_fd is not None:
                os.write(signal_fd, b"R")
                if os.read(0, 1) != b"G":
                    raise SystemExit(2)
        finally:
            if signal_fd is not None:
                os.close(signal_fd)
    with remote_monitor(args.root, args.job) if args.remote else nullcontext():
        # Only a pre-published request in the private receiver layout is accepted.
        data = read_private(
            args.root / "request-archive" / (args.job + ".json"), MAX_JOB
        )
        if hashlib.sha256(data).hexdigest() != args.job:
            raise ValueError("request_digest")
        job = decode(data, MAX_JOB)
        validate_job(job)
        if job["kind"] != "speaker":
            raise ValueError("local_audio_only")
        processor = Processor(
            args.root,
            args.outlook,
            local_governed=not args.remote,
            threads=args.threads,
        )
        if args.remote:
            try:
                ready_backend, _ = load_backend(
                    args.outlook, threads=args.threads,
                    repair_only=job.get("processingStage") == "repair",
                )
            except WorkerFault as error:
                raise SystemExit(EXIT_CODES[error.reason]) from None
        processor.audio = ready_backend
        if args.speaker_fd is not None:
            import socket
            from .speaker_handoff import exchange

            if not args.remote:
                parser.error("speaker descriptor requires a supervised child")
            with socket.socket(fileno=args.speaker_fd) as channel:
                processor.speaker_link = lambda observations: exchange(
                    channel, observations
                )
                result = processor.process(args.job, job)
        else:
            result = processor.process(args.job, job)
        destination = args.root / "execution-results"
        destination.mkdir(mode=0o700, exist_ok=True)
        publish_file(destination / (args.job + ".json"), encode(result))


def run():
    try:
        main()
    except CompanionError as error:
        code = REPAIR_DEFERRAL_EXITS.get(str(error))
        if code is None:
            raise
        raise SystemExit(code) from None


if __name__ == "__main__":
    run()
