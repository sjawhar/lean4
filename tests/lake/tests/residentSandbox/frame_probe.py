#!/usr/bin/env python3
"""frame_probe.py MODE PORT WORKSPACE KEY_HASH COOKIE_FILE ENV_FILE: speaks the resident Lake process's protocol to
127.0.0.1:PORT, for `residentSandbox`'s cases `noCookie` and `wrongCookie`.

A frame is a 4-byte big-endian length, a 1-byte type and the payload; the length counts the type byte and the payload.
The types: hello 1, welcome 2, mismatch 3, build 4, out 5, exit 6. Each payload is JSON but `out`'s (its first byte is
the stream, 1 or 2, then the raw bytes). The requests are otherwise valid, so that a process that
skipped only the cookie check would run their build: the `hello` carries `format` 1, the record's `workspace` and
`keyHash` (WORKSPACE, KEY_HASH) and the `cookie`; the `build` carries `args` (`build marker`), `cwd` (WORKSPACE), `env`
(every variable of ENV_FILE, NUL-separated `NAME=VALUE` as `/proc/<pid>/environ` holds them: the environment of a
`lake build` that the test starts), `stdoutTty` and `stderrTty` (false) and `clientPid`.

MODE `none` (noCookie): a hello with no cookie, then a build; a hello whose cookie is empty, then a build; a build with
no hello. MODE `wrong` (wrongCookie): a hello whose cookie is COOKIE_FILE's with every digit changed, with its last digit
changed, one digit short, one digit long, each then a build. Each request goes on a connection of its own, which the
process must close within 10 s without sending a byte; where it answers, the probe reads on (at most 120 s), so that a
build the process accepted ends and writes its marker, and fails. MODE `right` (the probe's control): the hello with
COOKIE_FILE's cookie; then, after a `welcome`, the build, whose frames the probe reads up to the `exit` frame.

Exits 0 where every check holds; else prints each failure and exits 1.
"""
import json
import os
import socket
import struct
import sys
import time

HELLO, WELCOME, MISMATCH, BUILD, OUT, EXIT = 1, 2, 3, 4, 5, 6
NAMES = {HELLO: "hello", WELCOME: "welcome", MISMATCH: "mismatch", BUILD: "build", OUT: "out", EXIT: "exit"}


def frame(kind, payload):
    body = json.dumps(payload).encode()
    return struct.pack(">IB", 1 + len(body), kind) + body


def read_exact(sock, n, deadline):
    buf = b""
    while len(buf) < n:
        sock.settimeout(max(0.01, deadline - time.monotonic()))
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"the connection closed after {len(buf)} of {n} bytes")
        buf += chunk
    return buf


def read_frame(sock, deadline):
    length, kind = struct.unpack(">IB", read_exact(sock, 5, deadline))
    if length < 1:
        raise EOFError(f"a frame of length {length}, which leaves no room for its type byte")
    return kind, read_exact(sock, length - 1, deadline)


def flip(digits):
    return "".join("0123456789abcdef"[(int(c, 16) + 1) % 16] for c in digits)


def rejected(name, data):
    """Sends DATA on a new connection; returns a failure message, or None where the process closed it unanswered."""
    try:
        sock = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    except OSError as e:
        return f"{name}: cannot connect to the process's port {PORT}: {e}"
    try:
        try:
            sock.sendall(data)
        except (BrokenPipeError, ConnectionResetError):
            return None
        deadline = time.monotonic() + 10
        answer = b""
        while True:
            sock.settimeout(max(0.01, deadline - time.monotonic()))
            try:
                chunk = sock.recv(65536)
            except ConnectionResetError:
                chunk = b""
            except socket.timeout:
                return f"{name}: the connection is still open after 10 s" + (
                    f", after {len(answer)} bytes of answer" if answer else "")
            if not chunk:
                return f"{name}: the process answered {len(answer)} bytes: {answer[:200]!r}" if answer else None
            if not answer:
                # Read on, so that a build the process accepted ends and writes its marker
                deadline = time.monotonic() + 120
            answer += chunk
    finally:
        sock.close()


def control(hello, build):
    """The right cookie: a welcome, then the build's frames up to its exit frame."""
    try:
        sock = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    except OSError as e:
        return f"right cookie: cannot connect to the process's port {PORT}: {e}"
    try:
        sock.sendall(frame(HELLO, hello))
        deadline = time.monotonic() + 10
        kind, payload = read_frame(sock, deadline)
        print(f"right cookie: {NAMES.get(kind, kind)} {payload[:200]!r}")
        if kind != WELCOME:
            return f"right cookie: the first answer is {NAMES.get(kind, kind)}, not welcome: {payload[:200]!r}"
        sock.sendall(frame(BUILD, build))
        deadline = time.monotonic() + 120
        while True:
            kind, payload = read_frame(sock, deadline)
            if kind == OUT:
                sys.stdout.write(f"out on {payload[:1]!r}: {payload[1:].decode(errors='replace')}")
                continue
            print(f"right cookie: {NAMES.get(kind, kind)} {payload[:200]!r}")
            if kind == EXIT:
                return None
            return f"right cookie: an unexpected {NAMES.get(kind, kind)} frame during the build"
    except (EOFError, OSError) as e:
        return f"right cookie: {e}"
    finally:
        sock.close()


MODE, PORT, WORKSPACE, KEY_HASH, COOKIE_FILE, ENV_FILE = sys.argv[1:7]
PORT = int(PORT)
with open(COOKIE_FILE) as f:
    COOKIE = f.read().strip()
with open(ENV_FILE, "rb") as f:
    ENV = dict(e.decode(errors="surrogateescape").split("=", 1) for e in f.read().split(b"\0") if b"=" in e)

hello = {"format": 1, "workspace": WORKSPACE, "keyHash": KEY_HASH}
build = {"args": ["build", "marker"], "cwd": WORKSPACE, "env": ENV, "stdoutTty": False, "stderrTty": False,
         "clientPid": os.getpid()}

failures = []
if MODE == "right":
    failure = control(dict(hello, cookie=COOKIE), build)
    if failure:
        failures.append(failure)
else:
    if MODE == "none":
        requests = [
            ("a hello with no cookie, then a build", frame(HELLO, hello) + frame(BUILD, build)),
            ("a hello whose cookie is empty, then a build", frame(HELLO, dict(hello, cookie="")) + frame(BUILD, build)),
            ("a build with no hello", frame(BUILD, build)),
        ]
    elif MODE == "wrong":
        wrongs = {
            "every digit changed": flip(COOKIE),
            "the last digit changed": COOKIE[:-1] + flip(COOKIE[-1]),
            "one digit short": COOKIE[:-1],
            "one digit long": COOKIE + "0",
        }
        requests = [(f"a hello whose cookie has {why}, then a build", frame(HELLO, dict(hello, cookie=c)) + frame(BUILD, build))
                    for why, c in wrongs.items()]
    else:
        sys.exit(f"unknown mode {MODE}")
    for name, data in requests:
        failure = rejected(name, data)
        print(failure or f"{name}: closed with no answer")
        if failure:
            failures.append(failure)

for failure in failures:
    print(f"FAIL: {failure}")
sys.exit(1 if failures else 0)
