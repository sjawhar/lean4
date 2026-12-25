"""GetActionResult over plaintext gRPC, with the status code read directly.

`remotetool --operation=show_action` reads the Action blob after its action-cache lookup, so it errors for an action
whose blob never reached the CAS (a local result reclient did not upload), and that error hides the lookup's answer.
This asks the ActionCache alone. It uses the pure-Python h2, hpack and hyperframe wheels that sit beside it (or are
installed), since the worker VM host has python3 and no gRPC library.
"""

import glob
import os
import socket
import sys

_here = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = sorted(glob.glob(os.path.join(_here, 'wheels', '*.whl')))

import h2.config  # noqa: E402
import h2.connection  # noqa: E402
import h2.events  # noqa: E402

PATH = '/build.bazel.remote.execution.v2.ActionCache/GetActionResult'


def _varint(n):
    out = b''
    while True:
        b, n = n & 0x7F, n >> 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


def _field(number, payload):
    return _varint(number << 3 | 2) + _varint(len(payload)) + payload


def request_bytes(instance, digest):
    """GetActionResultRequest {instance_name = 1, action_digest = 2 {hash = 1, size_bytes = 2}}."""
    hash_, size = digest.split('/')
    d = _field(1, hash_.encode()) + _varint(2 << 3) + _varint(int(size))
    return _field(1, instance.encode()) + _field(2, d)


def get_action_result(host, port, instance, digest, timeout=30):
    """Returns (grpc status code, ActionResult bytes or None, grpc message)."""
    conn = h2.connection.H2Connection(config=h2.config.H2Configuration(client_side=True, header_encoding='utf-8'))
    conn.initiate_connection()
    message = request_bytes(instance, digest)
    sock = socket.create_connection((host, port), timeout=timeout)
    try:
        sock.sendall(conn.data_to_send())
        stream = conn.get_next_available_stream_id()
        conn.send_headers(stream, [(':method', 'POST'), (':scheme', 'http'), (':path', PATH),
                                   (':authority', '%s:%d' % (host, port)), ('content-type', 'application/grpc'),
                                   ('te', 'trailers')])
        conn.send_data(stream, b'\0' + len(message).to_bytes(4, 'big') + message, end_stream=True)
        sock.sendall(conn.data_to_send())
        headers, body, done = {}, b'', False
        while not done:
            data = sock.recv(65536)
            if not data:
                break
            for event in conn.receive_data(data):
                if isinstance(event, (h2.events.ResponseReceived, h2.events.TrailersReceived)):
                    headers.update(dict(event.headers))
                elif isinstance(event, h2.events.DataReceived):
                    body += event.data
                    conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                elif isinstance(event, (h2.events.StreamEnded, h2.events.StreamReset, h2.events.ConnectionTerminated)):
                    done = True
            sock.sendall(conn.data_to_send())
    finally:
        sock.close()
    if 'grpc-status' not in headers:
        return None, None, 'no grpc-status in the answer (headers %s)' % headers
    code = int(headers['grpc-status'])
    payload = body[5:5 + int.from_bytes(body[1:5], 'big')] if len(body) >= 5 else None
    return code, payload if code == 0 else None, headers.get('grpc-message', '')


def exit_code_of(action_result):
    """ActionResult.exit_code (field 4) from its bytes; 0 when absent, as proto3 omits zero."""
    pos = 0
    while pos < len(action_result):
        tag, pos = _read_varint(action_result, pos)
        number, kind = tag >> 3, tag & 7
        if kind == 0:
            value, pos = _read_varint(action_result, pos)
            if number == 4:
                return value - (1 << 32) if value >= 1 << 31 else value
        elif kind == 2:
            size, pos = _read_varint(action_result, pos)
            pos += size
        elif kind == 1:
            pos += 8
        elif kind == 5:
            pos += 4
        else:
            raise ValueError('unexpected wire type %d' % kind)
    return 0


def _read_varint(data, pos):
    value = shift = 0
    while True:
        b = data[pos]
        pos += 1
        value |= (b & 0x7F) << shift
        if b < 0x80:
            return value, pos
        shift += 7
