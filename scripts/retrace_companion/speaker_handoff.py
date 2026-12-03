"""Bounded anonymous socket between the lease owner and its one inference child."""

from contextlib import contextmanager
import json
import socket
import struct
import threading
from audio_worker.contract import JobError

LIMIT = 256 * 1024


def exchange(client, observations):
    _write(client, observations)
    return _read(client)


def _write(channel, value):
    raw = json.dumps(value, separators=(",", ":"), allow_nan=False).encode()
    if len(raw) > LIMIT:
        raise JobError("speaker_handoff_limit")
    channel.sendall(struct.pack("!I", len(raw)) + raw)


def _exact(channel, count):
    pieces = bytearray()
    while len(pieces) < count:
        chunk = channel.recv(count - len(pieces))
        if not chunk:
            raise EOFError()
        pieces.extend(chunk)
    return pieces


def _read(channel):
    length = struct.unpack("!I", _exact(channel, 4))[0]
    if not 0 < length <= LIMIT:
        raise JobError("speaker_handoff_limit")
    return json.loads(_exact(channel, length))


@contextmanager
def link(cache, scope, start, end):
    owner, child = socket.socketpair()

    def serve():
        try:
            observations = _read(owner)
            _write(owner, cache.resolve(scope, start, end, observations))
        except (EOFError, OSError, ValueError, TypeError):
            pass  # No public output; the child sees a closed connection.
        finally:
            owner.close()

    reader = threading.Thread(target=serve, name="retrace-speaker-handoff")
    reader.start()
    try:
        yield child.fileno()
    finally:
        child.close()
        try:
            owner.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        reader.join()
