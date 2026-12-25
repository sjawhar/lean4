#!/usr/bin/env python3
"""Real-reclient checks for remote reuse with no build-service change (LINUX-2693, plan task 4.21).

Drives the pinned reclient (bootstrap, reproxy, rewrapper, remotetool) the way Lake's
`Lake.RemoteExec.Reclient` does, against one REAPI endpoint, and reads back what reached the
service: the Action and Command blobs from the CAS, the action-cache entry, and what the worker's
process saw (`procdump`). Every check also runs a control that must fire, and a check reports
UNKNOWN, never PASS, when it could not read what it compares. README.md says how to run it.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ac_read  # noqa: E402

DIGEST = re.compile(r'^[0-9a-f]{64}/[0-9]+$')
EXEC_ROOT = '@EXEC_ROOT@'
CHECKS = ('identity', 'item8', 'argv', 'env', 'failed', 'local', 'runtime')


# ---------------------------------------------------------------- protobuf (REAPI v2 messages)

def _varint(data, pos):
    value = 0
    for shift in range(0, 70, 7):
        byte = data[pos]
        pos += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, pos
    raise ValueError('invalid protobuf varint')


def proto_fields(data):
    """Yields (field number, value) for each field; length-delimited values stay bytes."""
    pos = 0
    while pos < len(data):
        tag, pos = _varint(data, pos)
        number, kind = tag >> 3, tag & 7
        if kind == 0:
            value, pos = _varint(data, pos)
        elif kind == 2:
            size, pos = _varint(data, pos)
            if pos + size > len(data):
                raise ValueError('truncated protobuf field')
            value, pos = bytes(data[pos:pos + size]), pos + size
        elif kind == 1:
            value, pos = bytes(data[pos:pos + 8]), pos + 8
        elif kind == 5:
            value, pos = bytes(data[pos:pos + 4]), pos + 4
        else:
            raise ValueError('unexpected protobuf wire type %d' % kind)
        yield number, value


def _digest(data):
    fields = dict(proto_fields(data))
    return '%s/%d' % (fields.get(1, b'').decode('ascii'), fields.get(2, 0))


def _platform(data):
    props = []
    for number, value in proto_fields(data):
        if number == 1:
            prop = dict(proto_fields(value))
            props.append([prop.get(1, b'').decode('utf-8'), prop.get(2, b'').decode('utf-8')])
    return props


def decode_action(data):
    """build.bazel.remote.execution.v2.Action."""
    out = {'commandDigest': None, 'inputRootDigest': None, 'doNotCache': False, 'salt': '', 'platform': []}
    for number, value in proto_fields(data):
        if number == 1:
            out['commandDigest'] = _digest(value)
        elif number == 2:
            out['inputRootDigest'] = _digest(value)
        elif number == 7:
            out['doNotCache'] = bool(value)
        elif number == 9:
            out['salt'] = value.hex()
        elif number == 10:
            out['platform'] = _platform(value)
    return out


def decode_command(data):
    """build.bazel.remote.execution.v2.Command; arguments and variables also as the hex of their bytes."""
    out = {'arguments': [], 'argumentsHex': [], 'environment': [], 'environmentHex': [], 'outputFiles': [],
           'outputDirectories': [], 'outputPaths': [], 'platform': [], 'workingDirectory': ''}
    for number, value in proto_fields(data):
        if number == 1:
            out['arguments'].append(value.decode('utf-8', 'surrogateescape'))
            out['argumentsHex'].append(value.hex())
        elif number == 2:
            pair = dict(proto_fields(value))
            name, val = pair.get(1, b''), pair.get(2, b'')
            out['environment'].append([name.decode('utf-8', 'surrogateescape'), val.decode('utf-8', 'surrogateescape')])
            out['environmentHex'].append([name.hex(), val.hex()])
        elif number == 3:
            out['outputFiles'].append(value.decode('utf-8'))
        elif number == 4:
            out['outputDirectories'].append(value.decode('utf-8'))
        elif number == 5:
            out['platform'] = _platform(value)
        elif number == 6:
            out['workingDirectory'] = value.decode('utf-8')
        elif number == 7:
            out['outputPaths'].append(value.decode('utf-8'))
    return out


# ---------------------------------------------------------------- what an action printed

def _nul_list(raw):
    items = raw.split(b'\0')
    if items and items[-1] == b'':
        items.pop()
    return [item.decode('utf-8', 'surrogateescape') for item in items]


def parse_procdump(text):
    """procdump's lines: `argv HEX`, `environ HEX`, `hash HEXPATH SHA|absent|unreadable` (None: not read)."""
    out = {'argv': None, 'environ': None, 'hashes': {}}
    for line in text.splitlines():
        parts = line.split(' ')
        if parts[0] in ('argv', 'environ') and len(parts) == 2 and parts[1] != 'unreadable':
            out[parts[0]] = _nul_list(bytes.fromhex(parts[1]))
        elif parts[0] == 'hash' and len(parts) == 3:
            out['hashes'][bytes.fromhex(parts[1]).decode('utf-8', 'surrogateescape')] = parts[2]
    return out


def env_pairs(entries):
    """NAME=VALUE strings as [name, value]; an entry without `=` gets the value None."""
    pairs = []
    for entry in entries:
        name, sep, value = entry.partition('=')
        pairs.append([name, value if sep else None])
    return pairs


def compare_env(seen, requested):
    """Splits the variables a reader saw into equal, changed, missing and added against the request."""
    seen_map, req_map, duplicates = {}, dict((n, v) for n, v in requested), []
    for name, value in seen:
        if name in seen_map:
            duplicates.append(name)
        seen_map[name] = value
    return {
        'equal': sorted(n for n in req_map if n in seen_map and seen_map[n] == req_map[n]),
        'changed': sorted([n, req_map[n], seen_map[n]] for n in req_map if n in seen_map and seen_map[n] != req_map[n]),
        'missing': sorted(n for n in req_map if n not in seen_map),
        'added': sorted([n, seen_map[n]] for n in seen_map if n not in req_map),
        'duplicates': sorted(duplicates),
    }


def clean(c):
    return not (c['changed'] or c['missing'] or c['added'] or c['duplicates'])


def parse_action_log(text):
    """rewrapper --action_log: top-level blocks of tab-indented `key: value` lines (Lake's ReclientLog reads the same)."""
    out = {'completion_status': None, 'blocks': {}}
    block = None
    for line in text.splitlines():
        m = re.match(r'^completion_status:\s*(\S+)', line)
        if m:
            out['completion_status'] = m.group(1)
            continue
        if line and not line.startswith('\t'):
            block = line.split(':', 1)[0].strip()
            out['blocks'].setdefault(block, {})
            continue
        m = re.match(r'^\t(\w+):\s*(.*)$', line)
        if m and block is not None and not m.group(2).endswith('{'):
            value = m.group(2).strip()
            if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
                try:
                    value = json.loads(value)
                except ValueError:
                    pass
            out['blocks'][block].setdefault(m.group(1), value)
    remote = out['blocks'].get('remote_metadata', {})
    result = out['blocks'].get('result', {})
    local = out['blocks'].get('local_metadata', {})
    out['status'] = result.get('status')
    # The text format omits a zero exit code, as proto3 omits every default value.
    out['exit_code'] = int(result['exit_code']) if re.match(r'^-?\d+$', str(result.get('exit_code', ''))) else \
        (0 if out['status'] in ('SUCCESS', 'CACHE_HIT') else None)
    out['action'] = remote.get('action_digest') if DIGEST.match(str(remote.get('action_digest', ''))) else None
    out['command'] = remote.get('command_digest') if DIGEST.match(str(remote.get('command_digest', ''))) else None
    out['cache_hit'] = out['completion_status'] == 'STATUS_CACHE_HIT'
    out['executed_locally'] = local.get('executed_locally') == 'true' or out['completion_status'] in (
        'STATUS_LOCAL_EXECUTION', 'STATUS_LOCAL_FALLBACK', 'STATUS_RACING_LOCAL')
    out['updated_cache'] = local.get('updated_cache') == 'true'
    return out


# ---------------------------------------------------------------- the reclient session (as Lake.RemoteExec.Reclient)

class Session:
    def __init__(self, args, out, endpoint, label):
        self.tools = Path(args.tools).resolve()
        self.endpoint = endpoint
        self.instance = args.instance
        self.ac_read = args.ac_read
        self.label = label
        self.log_dir = out / 'reclient' / label
        self.log_dir.mkdir(parents=True, exist_ok=True)
        if endpoint.startswith('grpcs://'):
            self.service, insecure = endpoint[len('grpcs://'):], False
        elif endpoint.startswith('grpc://'):
            self.service, insecure = endpoint[len('grpc://'):], True
        else:
            raise SystemExit('the endpoint must start with grpc:// or grpcs://: %s' % endpoint)
        if insecure:
            self.auth = ['--service_no_security']
        elif not args.credentials_helper:
            raise SystemExit('a grpcs:// endpoint needs --credentials-helper')
        else:
            self.auth = ['--credentials_helper=%s' % Path(args.credentials_helper).resolve(),
                         '--use_external_auth_token']
            if args.tls_ca_cert:
                self.auth.append('--tls_ca_cert=%s' % Path(args.tls_ca_cert).resolve())
        self.cas_flags = ['--service=%s' % self.service, '--instance=%s' % self.instance] + self.auth
        # Reclient derives the scanner socket by substituting `reproxy` in the whole address,
        # so the socket stays short and outside the staging directories (as Lake keeps it).
        self.root = Path(tempfile.mkdtemp(prefix='rc-re.', dir='/tmp'))
        self.socket = 'unix://%s' % (self.root / 'r')
        self.started = False

    @staticmethod
    def env():
        return {k: v for k, v in os.environ.items() if k not in ('RBE_cfg', 'FLAG_cfg')}

    def start(self):
        env = self.env()
        env.update({
            'RBE_server_address': self.socket, 'RBE_service': self.service, 'RBE_instance': self.instance,
            'RBE_service_no_security': 'true' if '--service_no_security' in self.auth else 'false',
            'RBE_enable_deps_cache': 'false', 'RBE_remote_disabled': 'false',
            'RBE_proxy_log_dir': str(self.log_dir), 'RBE_log_dir': str(self.log_dir), 'GOMA_TMP_DIR': str(self.root),
        })
        for flag in self.auth:
            name, sep, value = flag[2:].partition('=')
            env['RBE_' + name] = value if sep else 'true'
        proc = subprocess.run(
            [str(self.tools / 'bootstrap'), '--server_address=%s' % self.socket,
             '--re_proxy=%s' % (self.tools / 'reproxy'), '--output_dir=%s' % self.log_dir,
             '--log_dir=%s' % self.log_dir, '--service_no_auth'], env=env, capture_output=True, timeout=180)
        (self.log_dir / 'bootstrap-start.log').write_bytes(proc.stdout + b'\n--- stderr ---\n' + proc.stderr)
        if proc.returncode != 0:
            raise RuntimeError('bootstrap could not start reproxy for %s (exit %d); see %s' %
                               (self.endpoint, proc.returncode, self.log_dir / 'bootstrap-start.log'))
        self.started = True

    def stop(self):
        if self.started:
            proc = subprocess.run(
                [str(self.tools / 'bootstrap'), '--server_address=%s' % self.socket, '--output_dir=%s' % self.root,
                 '--log_dir=%s' % self.log_dir, '--service_no_auth', '--shutdown', '--shutdown_seconds=10'],
                env=self.env(), capture_output=True, timeout=120)
            (self.log_dir / 'bootstrap-stop.log').write_bytes(proc.stdout + b'\n--- stderr ---\n' + proc.stderr)
            self.started = False
        shutil.rmtree(self.root, ignore_errors=True)

    def remotetool(self, *flags):
        return subprocess.run([str(self.tools / 'remotetool')] + self.cas_flags + list(flags) +
                              ['--log_dir=%s' % self.log_dir, '--rpc_timeouts=default=30s'],
                              env=self.env(), capture_output=True, timeout=180)

    def fetch(self, digest, path):
        """A CAS blob checked against its digest, or None."""
        proc = self.remotetool('--operation=download_blob', '--digest=%s' % digest, '--path=%s' % path, '--overwrite')
        if proc.returncode != 0 or not path.exists():
            path.with_name(path.name + '.error').write_bytes(proc.stdout + proc.stderr)
            return None
        data = path.read_bytes()
        hash_, size = digest.split('/')
        if hashlib.sha256(data).hexdigest() != hash_ or len(data) != int(size):
            path.with_name(path.name + '.error').write_text('downloaded bytes do not match %s\n' % digest)
            return None
        return data

    def action_cache(self, digest, path):
        """The action-cache state of `digest`: `present` (with the exit code), `absent` (NOT_FOUND) or `error`.
        On a plaintext endpoint it asks GetActionResult directly (ac_read.py); `remotetool --operation=show_action`
        reads the Action blob after its lookup and so errors for a local action whose blob never reached the CAS.
        On TLS it uses show_action, whose SDK lookup answers nil only for NOT_FOUND."""
        if self.endpoint.startswith('grpc://') and self.ac_read != 'show_action':
            host, _, port = self.service.rpartition(':')
            try:
                code, result, message = ac_read.get_action_result(host, int(port), self.instance, digest)
            except OSError as e:
                code, result, message = None, None, 'connection: %s' % e
            path.write_text('GetActionResult %s: grpc-status %s %s exit %s\n' %
                            (digest, code, message, ac_read.exit_code_of(result) if result is not None else '-'))
            if code == 0:
                return {'state': 'present', 'exitCode': ac_read.exit_code_of(result), 'via': 'GetActionResult'}
            if code == 5:
                return {'state': 'absent', 'via': 'GetActionResult'}
            return {'state': 'error', 'detail': 'grpc-status %s %s' % (code, message), 'via': 'GetActionResult'}
        proc = self.remotetool('--operation=show_action', '--digest=%s' % digest)
        path.write_bytes(proc.stdout + b'\n--- stderr ---\n' + proc.stderr)
        text = proc.stdout.decode('utf-8', 'replace')
        if proc.returncode != 0:
            return {'state': 'error', 'detail': proc.stderr.decode('utf-8', 'replace')[-400:]}
        if 'No action result in cache.' in text:
            return {'state': 'absent', 'via': 'show_action'}
        m = re.search(r'Action Result\s+Exit code: (-?\d+)', text)
        if m:
            return {'state': 'present', 'exitCode': int(m.group(1)), 'via': 'show_action'}
        return {'state': 'error', 'detail': 'show_action printed neither an action result nor its absence'}


class Spec:
    """One rewrapper call. `@EXEC_ROOT@` in argv or a value becomes the call's own exec root."""

    def __init__(self, name, argv, env=(), process_env=(), allowlist=None, files=(), outputs=(),
                 accept_cache=True, update_cache=None, strategy='remote', platform=None, timeout=120):
        self.name, self.argv = name, list(argv)
        self.env = [list(p) for p in env]
        self.process_env = [list(p) for p in process_env]
        self.allowlist = [n for n, _ in self.env] if allowlist is None else list(allowlist)
        self.files, self.outputs = list(files), list(outputs)
        self.accept_cache, self.update_cache = accept_cache, update_cache
        self.strategy, self.platform, self.timeout = strategy, platform, timeout


class Runner:
    def __init__(self, args, out, session):
        self.args, self.out, self.session = args, out, session
        self.procdump = Path(args.procdump).resolve()
        self.invocation = 's4rc-%s' % uuid.uuid4()

    def run(self, spec, directory, session=None):
        """Stages and runs one action as Lake's `runStaged` does; writes its evidence under `directory`."""
        session = session or self.session
        directory.mkdir(parents=True, exist_ok=True)
        temp = Path(tempfile.mkdtemp(prefix='rc-act.'))
        exec_root = temp / 'root'
        cwd = exec_root / 'w'
        cwd.mkdir(parents=True)
        sub = lambda s: s.replace(EXEC_ROOT, str(exec_root))
        argv = [sub(a) for a in spec.argv]
        env = [[n, sub(v)] for n, v in spec.env]
        physical = []
        staged = [('procdump', self.procdump, True)] + spec.files
        if self.args.launcher:
            staged.append(('tools/lake-launch', Path(self.args.launcher).resolve(), True))
        for rel, source, executable in staged:
            dest = cwd / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(source, Path):
                shutil.copyfile(source, dest)
            else:
                dest.write_bytes(source)
            dest.chmod(0o755 if executable else 0o644)
            physical.append('w/' + rel)
        for rel in sorted({str(Path(o).parent) for o in spec.outputs} - {'.'}):
            (cwd / rel).mkdir(parents=True, exist_ok=True)
            physical.append('w/' + rel)
        (temp / 'input-paths').write_text(''.join(p + '\n' for p in physical))
        (temp / 'virtual-inputs').write_text('')
        log = directory / 'action.log'
        platform = spec.platform or self.args.platform
        flags = ['--server_address=%s' % session.socket, '--exec_strategy=%s' % spec.strategy, '--offline=false',
                 '--compare=false', '--exec_root=%s' % exec_root, '--inputs=',
                 '--input_list_paths=%s' % (temp / 'input-paths'), '--virtual_inputs=',
                 '--virtual_inputs_list_paths=%s' % (temp / 'virtual-inputs'),
                 '--output_files=%s' % ','.join('w/' + o for o in spec.outputs), '--output_directories=',
                 '--log_env=false', '--env_var_allowlist=%s' % ','.join(spec.allowlist),
                 '--platform=%s' % platform, '--exec_timeout=%ds' % spec.timeout,
                 '--reclient_timeout=%ds' % (spec.timeout + 30),
                 '--remote_accept_cache=%s' % ('true' if spec.accept_cache else 'false'),
                 '--download_outputs=false', '--download_regex=', '--invocation_id=%s' % self.invocation,
                 '--correlated_invocations_id=s4-reclient-check', '--tool_name=s4-reclient-check',
                 '--command_id=%s' % spec.name, '--action_log=%s' % log, '--log_dir=%s' % session.log_dir]
        if spec.update_cache is not None:
            flags.append('--remote_update_cache=%s' % ('true' if spec.update_cache else 'false'))
        # Lake runs rewrapper in its own environment; an RBE_ variable of the operator's shell would change its flags.
        penv = {k: v for k, v in os.environ.items() if not k.startswith('RBE_') and k != 'FLAG_cfg'}
        penv.update(dict((n, v) for n, v in env))
        penv.update(dict((n, sub(v)) for n, v in spec.process_env))
        call = [str(session.tools / 'rewrapper')] + flags + ['--'] + argv
        started = time.time()
        try:
            proc = subprocess.run(call, cwd=cwd, env=penv, capture_output=True, timeout=spec.timeout + 90)
            rc, stdout, stderr = proc.returncode, proc.stdout, proc.stderr
        except subprocess.TimeoutExpired as e:
            rc, stdout, stderr = None, e.stdout or b'', (e.stderr or b'') + b'\n[driver: rewrapper timed out]\n'
        (directory / 'stdout.bin').write_bytes(stdout)
        (directory / 'stderr.txt').write_bytes(stderr)
        local_outputs = {}
        for o in spec.outputs:
            p = cwd / o
            if p.is_file():
                local_outputs[o] = hashlib.sha256(p.read_bytes()).hexdigest()
        parsed = parse_action_log(log.read_text(errors='replace')) if log.exists() else None
        record = {
            'name': spec.name, 'argv': argv, 'env': env, 'processEnv': spec.process_env, 'allowlist': spec.allowlist,
            'outputs': spec.outputs, 'strategy': spec.strategy, 'platform': platform,
            'acceptCache': spec.accept_cache, 'updateCache': spec.update_cache, 'execRoot': str(exec_root),
            'session': session.label, 'rewrapperArgv': call, 'rewrapperExit': rc,
            'seconds': round(time.time() - started, 3), 'log': parsed, 'localOutputs': local_outputs,
            'action': None, 'command': None,
        }
        action = parsed and parsed['action']
        if action:
            data = self.session.fetch(action, directory / 'action.pb')
            record['action'] = decode_action(data) if data is not None else None
            if record['action'] and record['action']['commandDigest']:
                cdata = self.session.fetch(record['action']['commandDigest'], directory / 'command.pb')
                record['command'] = decode_command(cdata) if cdata is not None else None
            record['ac'] = self.session.action_cache(action, directory / 'show_action.txt')
        else:
            record['ac'] = {'state': 'error', 'detail': 'the action log names no action digest'}
        (directory / 'record.json').write_text(json.dumps(record, indent=1, sort_keys=True) + '\n')
        shutil.rmtree(temp, ignore_errors=True)
        return record

    def ac_again(self, record, directory):
        """The action-cache state of a recorded action, read again after the check's other runs."""
        action = record['log'] and record['log']['action']
        if not action:
            return {'state': 'error', 'detail': 'no action digest'}
        return self.session.action_cache(action, directory / ('show_action-%s-again.txt' % record['name']))


# ---------------------------------------------------------------- checks

def nonce():
    return uuid.uuid4().hex


def launch(r, assigns, program, messages=None):
    """The launcher argv around `program`: `env -i NAME=VALUE … PROGRAM`, or with --launcher Lake's
    `tools/lake-launch NAME=VALUE … [--messages M D] -- PROGRAM`."""
    if not r.args.launcher:
        return ['/usr/bin/env', '-i'] + list(assigns) + list(program)
    return ['tools/lake-launch'] + list(assigns) + (['--messages'] + list(messages) if messages else []) + ['--'] + \
        list(program)


def assigns_of(argv):
    """The NAME=VALUE pairs a launcher argv sets, in order."""
    start = 2 if argv[:2] == ['/usr/bin/env', '-i'] else 1
    pairs = []
    for a in argv[start:]:
        name, sep, value = a.partition('=')
        if a == '--' or a == '--messages' or not sep or not name or '/' in name:
            break
        pairs.append([name, value])
    return pairs


def ran_remotely(record):
    log = record['log']
    return bool(log and log['status'] == 'SUCCESS' and not log['executed_locally'] and record['action'] and
                record['command'])


def procdump_of(directory):
    return parse_procdump((directory / 'stdout.bin').read_bytes().decode('ascii', 'replace'))


def finish(directory, result, ok, unknown, reasons, control):
    """Writes verdict.json. An observed difference is a FAIL; a clean result counts only when the control fired,
    since otherwise it could be blind (UNKNOWN)."""
    if control.get('verdict') != 'FIRED':
        unknown = unknown + ['control %s: %s' % (control.get('verdict', 'UNKNOWN'), control.get('detail', ''))]
    result['control'] = control
    if not ok:
        result['verdict'], result['reasons'] = 'FAIL', reasons + unknown
    elif unknown:
        result['verdict'], result['reasons'] = 'UNKNOWN', unknown
    else:
        result['verdict'], result['reasons'] = 'PASS', reasons
    (directory / 'verdict.json').write_text(json.dumps(result, indent=1, sort_keys=True) + '\n')
    return result


def check_identity(r, base):
    """What the worker runs: hashes of image files, and the runtime `lean --runtime-digest` measures there."""
    d = base / 'identity'
    sysroot = r.args.sysroot
    paths = ['/usr/bin/env', '/usr/bin/python3', '/bin/sh', '/lib64/ld-linux-x86-64.so.2',
             '/lib/x86_64-linux-gnu/libc.so.6', '/lib/x86_64-linux-gnu/libm.so.6',
             '/lib/x86_64-linux-gnu/libstdc++.so.6', '/usr/lib/locale/locale-archive', '/etc/ld.so.cache',
             sysroot + '/bin/lean', sysroot + '/lib/lean/libleanshared.so']
    n = nonce()
    files = ['./procdump', n] + ['--procdump-hash=%s' % p for p in paths]
    hashes = r.run(Spec('identity-hashes', files, accept_cache=False), d / 'hashes')
    probe = r.run(Spec('identity-runtime', launch(r, ['LD_LIBRARY_PATH=%s/lib/lean' % sysroot],
                                                  [sysroot + '/bin/lean', '--runtime-digest']),
                       files=[('nonce.txt', n.encode(), False)], accept_cache=False, update_cache=False),
                  d / 'runtime')
    result = {'check': 'identity', 'paths': {}, 'runtime': None}
    if ran_remotely(hashes):
        result['paths'] = procdump_of(d / 'hashes')['hashes']
    out = (d / 'runtime' / 'stdout.bin').read_bytes().decode('ascii', 'replace').strip()
    if ran_remotely(probe) and re.fullmatch(r'[0-9a-f]{64}', out):
        result['runtime'] = out
    result['probeDoNotCache'] = bool(probe['action'] and probe['action']['doNotCache'])
    result['verdict'] = 'RECORDED' if result['paths'] and result['runtime'] else 'UNKNOWN'
    (d / 'verdict.json').write_text(json.dumps(result, indent=1, sort_keys=True) + '\n')
    return result


def check_item8(r, base, host_configs):
    """Item 8: the variables a worker adds to an action; through `env -i NAME=VALUE …` only the requested remain."""
    d = base / 'item8'
    n = nonce()
    requested = [['S4RC_ITEM8', 'requested'], ['S4RC_NONCE', n]]
    assigns = ['%s=%s' % (k, v) for k, v in requested]
    specs = {
        'env0-allowlist': (Spec('item8-env0-allowlist', ['/usr/bin/env', '-0'], env=requested, accept_cache=False),
                           requested),
        'env0-empty': (Spec('item8-env0-empty', ['/usr/bin/env', '-0'], accept_cache=False), []),
        'procdump-empty': (Spec('item8-procdump-empty', ['./procdump', n], accept_cache=False), []),
        'launcher-env0': (Spec('item8-launcher-env0', launch(r, assigns, ['/usr/bin/env', '-0']),
                               accept_cache=False), requested),
        'launcher-procdump': (Spec('item8-launcher-procdump', launch(r, assigns, ['./procdump', n]),
                                   accept_cache=False), requested),
        'control-planted': (Spec('item8-control-planted',
                                 launch(r, assigns + ['S4RC_PLANTED=as-a-worker-would'], ['/usr/bin/env', '-0']),
                                 accept_cache=False), requested),
    }
    result = {'check': 'item8', 'requested': requested, 'compare': {}, 'runs': {}}
    unknown, reasons = [], []
    for k, (spec, want) in specs.items():
        rec = r.run(spec, d / k)
        result['runs'][k] = {'action': rec['log'] and rec['log']['action'], 'exit': rec['rewrapperExit'],
                             'commandEnvironment': rec['command'] and rec['command']['environment']}
        if not ran_remotely(rec):
            unknown.append('%s did not run remotely (exit %s, status %s)' %
                           (k, rec['rewrapperExit'], rec['log'] and rec['log']['status']))
            continue
        if 'procdump' in k:
            seen = procdump_of(d / k)['environ']
            if seen is None:
                unknown.append('%s: procdump could not read /proc/self/environ' % k)
                continue
        else:
            seen = _nul_list((d / k / 'stdout.bin').read_bytes())
        result['compare'][k] = compare_env(env_pairs(seen), want)
    added = {}
    for k in ('env0-allowlist', 'env0-empty', 'procdump-empty'):
        c = result['compare'].get(k)
        if c is None:
            continue
        for name, value in c['added']:
            added.setdefault(name, set()).add(value)
        if c['changed'] or c['missing'] or c['duplicates']:
            reasons.append('%s: the worker changed, dropped or doubled a requested variable: %s' % (k, c))
    result['workerAdded'] = sorted([name, sorted(v)] for name, v in added.items())
    result['sources'] = {name: config_lines(host_configs, name) for name in added}
    e, p = result['compare'].get('env0-empty'), result['compare'].get('procdump-empty')
    if e is not None and p is not None and e['added'] != p['added']:
        reasons.append('env -0 and /proc/self/environ disagree on the added variables')
    for k in ('launcher-env0', 'launcher-procdump'):
        c = result['compare'].get(k)
        if c is not None and not clean(c):
            reasons.append('%s: the launcher did not leave exactly the requested variables: %s' % (k, c))
    if r.args.expect_injected:
        name, _, value = r.args.expect_injected.partition('=')
        seen_added = any(n2 == name and value in v for n2, v in result['workerAdded'])
        cleared = all(name not in [a[0] for a in result['compare'].get(k, {}).get('added', [])]
                      for k in ('launcher-env0', 'launcher-procdump'))
        result['expectInjected'] = {'name': name, 'value': value, 'seenAsAdded': seen_added,
                                    'clearedByLauncher': cleared}
        if not seen_added:
            reasons.append('the variable the worker injects (%s=%s) was not seen as added' % (name, value))
        if not cleared:
            reasons.append('the launcher did not clear the injected variable %s' % name)
    ctl = result['compare'].get('control-planted')
    control = {'verdict': 'UNKNOWN' if ctl is None else
               ('FIRED' if ['S4RC_PLANTED', 'as-a-worker-would'] in ctl['added'] else 'BLIND'),
               'detail': 'a variable the request did not name reached the process and the comparison reported it',
               'evidence': str(d / 'control-planted')}
    return finish(d, result, not reasons, unknown, reasons, control)


def config_lines(host_configs, name):
    """The lines of the captured worker configuration that name a variable."""
    hits = []
    for path in host_configs:
        try:
            lines = path.read_text(errors='replace').splitlines()
        except OSError:
            continue
        for i, line in enumerate(lines, 1):
            if re.search(r'(?<![A-Za-z0-9_])%s(?![A-Za-z0-9_])' % re.escape(name), line):
                hits.append('%s:%d: %s' % (path.name, i, line.strip()))
    return hits


def check_argv(r, base, runtime):
    """Check 2: the Command carries the argv byte for byte and the process sees it; an altered argument is another
    action that runs and is seen."""
    d = base / 'argv'
    n = nonce()
    other = runtime[:-1] + ('0' if runtime[-1] != '0' else '1')
    a = ['./procdump', '--require-runtime=%s' % runtime, 'two words', 'tab\there', 'q"\'$`\\', 'unicod\u00e9-\u00fc',
         '', '-o', 'lib/x.olean', '--', '=lead', '%s%n', '--procdump-out=out/argv.txt', n]
    a2 = list(a)
    a2[1] = '--require-runtime=%s' % other
    launcher = launch(r, ['LEAN_PATH=lib/lean'], a)
    outs = ['out/argv.txt']
    rec = {
        'first': r.run(Spec('argv-first', a, outputs=outs), d / 'first'),
        'repeat': r.run(Spec('argv-repeat', a, outputs=outs), d / 'repeat'),
        'altered': r.run(Spec('argv-altered', a2, outputs=outs), d / 'altered'),
        'launcher': r.run(Spec('argv-launcher', launcher, outputs=outs), d / 'launcher'),
    }
    result = {'check': 'argv', 'requested': {'first': a, 'altered': a2, 'launcher': launcher}}
    unknown, reasons = [], []
    for k, want, worker_want in (('first', a, a), ('altered', a2, a2), ('launcher', launcher, a)):
        x = rec[k]
        if not ran_remotely(x):
            unknown.append('%s: no remote run with a readable Command (exit %s, status %s)' %
                           (k, x['rewrapperExit'], x['log'] and x['log']['status']))
            continue
        seen = procdump_of(d / k)['argv']
        result[k] = {'commandArgumentsEqual': x['command']['argumentsHex'] == [s.encode().hex() for s in want],
                     'workerArgvEqual': seen == worker_want, 'workerArgv': seen, 'action': x['log']['action'],
                     'commandArguments': x['command']['arguments']}
        if seen is None:
            unknown.append('%s: procdump could not read /proc/self/cmdline' % k)
        elif seen != worker_want:
            reasons.append('%s: the worker process saw another argv' % k)
        if not result[k]['commandArgumentsEqual']:
            reasons.append('%s: the Command arguments are not the requested bytes' % k)
    rp = rec['repeat']['log']
    result['repeat'] = {'completion': rp and rp['completion_status'], 'action': rp and rp['action']}
    control = {'verdict': 'UNKNOWN', 'evidence': str(d / 'altered'),
               'detail': 'an unchanged repeat hits the cache, and one altered argument gives another action digest, '
                         'a fresh execution and an argv the worker saw'}
    if 'first' in result and 'altered' in result:
        repeat_hit = bool(rp and rp['cache_hit'] and rp['action'] == result['first']['action'])
        altered = rec['altered']['log']
        fired = repeat_hit and altered['action'] != result['first']['action'] and not altered['cache_hit'] and \
            result['altered']['workerArgvEqual']
        control['verdict'] = 'FIRED' if fired else 'BLIND'
        control['repeatCacheHit'] = repeat_hit
    return finish(d, result, not reasons, unknown, reasons, control)


def check_env(r, base, worker_added):
    """Check 3: the requested variables reach the Command and the process unchanged, and nothing else is added."""
    d = base / 'env'
    n = nonce()
    requested = [['S4RC_A', 'plain'], ['S4RC_B', 'with space = and = equals'], ['S4RC_D', ''],
                 ['S4RC_E', 'unicod\u00e9'], ['S4RC_F', '/abs/outside:rel/path'], ['S4RC_NONCE', n]]
    under_root = [['S4RC_C', EXEC_ROOT + '/w/lib/lean:' + EXEC_ROOT + '/w']]
    unlisted = [['S4RC_UNLISTED', 'in the rewrapper environment, not in the allowlist']]
    planted = [['S4RC_PLANTED', 'not requested']]
    specs = {
        'allowlist': Spec('env-allowlist', ['./procdump', n], env=requested, process_env=unlisted),
        'under-root': Spec('env-under-root', ['./procdump', n, 'under-root'], env=requested + under_root),
        'launcher': Spec('env-launcher', launch(r, ['%s=%s' % (k, v) for k, v in requested + under_root],
                                                ['./procdump', n]), process_env=unlisted),
        'control-planted': Spec('env-control-planted', ['./procdump', n, 'planted'], env=requested,
                                process_env=planted, allowlist=[p[0] for p in requested + planted]),
    }
    worker_names = {name for name, _ in worker_added}
    result = {'check': 'env', 'workerAdded': worker_added}
    unknown, reasons = [], []
    for k, spec in specs.items():
        x = r.run(spec, d / k)
        if not ran_remotely(x):
            unknown.append('%s: no remote run with a readable Command (exit %s)' % (k, x['rewrapperExit']))
            continue
        seen = procdump_of(d / k)['environ']
        if seen is None:
            unknown.append('%s: procdump could not read /proc/self/environ' % k)
            continue
        req = x['env'] if k != 'launcher' else assigns_of(x['argv'])
        if k == 'under-root':
            # reclient makes an allowlisted value that is an absolute path inside the exec root relative to the working
            # directory (inputprocessor.go RewriteEnvironmentVariables); argv, the launcher's route, is not rewritten.
            result['allowlistRewrite'] = {'requested': dict(req)['S4RC_C'], 'expected': 'lib/lean:.'}
            req = [[n, 'lib/lean:.' if n == 'S4RC_C' else v] for n, v in req]
        c_cmd = compare_env(x['command']['environment'], [] if k == 'launcher' else req)
        c_proc = compare_env(env_pairs(seen), req)
        # Variables the worker adds to every action are item 8's subject; here only the client's part counts.
        c_proc['added'] = [p for p in c_proc['added'] if p[0] not in worker_names]
        result[k] = {'requested': req, 'command': c_cmd, 'process': c_proc}
        if k == 'control-planted':
            continue
        if not clean(c_cmd):
            reasons.append('%s: the Command environment differs from the request: %s' % (k, c_cmd))
        if not clean(c_proc):
            reasons.append('%s: the process environment differs from the request: %s' % (k, c_proc))
    ctl = result.get('control-planted')
    control = {'verdict': 'UNKNOWN' if ctl is None else
               ('FIRED' if ['S4RC_PLANTED', 'not requested'] in ctl['command']['added'] and
                ['S4RC_PLANTED', 'not requested'] in ctl['process']['added'] else 'BLIND'),
               'detail': 'a variable outside the request was reported added in the Command and in the process',
               'evidence': str(d / 'control-planted')}
    return finish(d, result, not reasons, unknown, reasons, control)


def check_failed(r, base, runtime):
    """Check 4: a compile that exits nonzero, or 78, leaves no action-cache entry and runs again; the same shape that
    succeeds leaves one. The probe's `--remote_update_cache=false` sets do_not_cache and leaves none."""
    d = base / 'failed'
    sysroot = r.args.sysroot
    env_ = ['LD_LIBRARY_PATH=%s/lib/lean' % sysroot]
    lean = sysroot + '/bin/lean'
    n = nonce()
    good = ('Good.lean', ('def s4rcNonce : String := "%s"\n' % n).encode(), False)
    bad = ('Bad.lean', ('def s4rcNonce : Nat := "%s"\n' % n).encode(), False)
    wrong = runtime[:-1] + ('0' if runtime[-1] != '0' else '1') if runtime else None
    pd = lambda *extra: ['./procdump', n] + list(extra) + ['--procdump-out=out/r.txt']
    specs = [
        ('p-ok', Spec('failed-p-ok', pd(), outputs=['out/r.txt']), 'present', 0),
        ('p-ok-repeat', Spec('failed-p-ok-repeat', pd(), outputs=['out/r.txt']), 'hit', 0),
        ('p-exit1', Spec('failed-p-exit1', pd('--procdump-exit=1'), outputs=['out/r.txt']), 'absent', 1),
        ('p-exit1-repeat', Spec('failed-p-exit1-repeat', pd('--procdump-exit=1'), outputs=['out/r.txt']), 'rerun', 1),
        ('p-exit78', Spec('failed-p-exit78', pd('--procdump-exit=78'), outputs=['out/r.txt']), 'absent', 78),
        ('p-exit78-repeat', Spec('failed-p-exit78-repeat', pd('--procdump-exit=78'), outputs=['out/r.txt']),
         'rerun', 78),
    ]
    msgs = ['out/M.messages', 'out/M.digests.json']
    compile_ = lambda required, src, olean: launch(r, env_, [lean, '--require-runtime=%s' % required, src, '-o', olean],
                                                   messages=msgs)
    outs = lambda olean: [olean] + (msgs if r.args.launcher else [])
    if runtime:
        specs += [
            ('lean-ok', Spec('failed-lean-ok', compile_(runtime, './Good.lean', 'out/Good.olean'), files=[good],
                             outputs=outs('out/Good.olean')), 'present', 0),
            ('lean-error', Spec('failed-lean-error', compile_(runtime, './Bad.lean', 'out/Bad.olean'), files=[bad],
                                outputs=outs('out/Bad.olean')), 'absent', 1),
            ('lean-refused', Spec('failed-lean-refused', compile_(wrong, './Good.lean', 'out/Good.olean'),
                                  files=[good], outputs=outs('out/Good.olean')), 'absent', 78),
        ]
    probe = launch(r, env_, [lean, '--runtime-digest'])
    specs += [
        ('probe-dnc', Spec('failed-probe-dnc', probe, files=[('nonce.txt', (n + '-dnc').encode(), False)],
                           accept_cache=False, update_cache=False), 'absent', 0),
        ('probe-cached', Spec('failed-probe-cached', probe, files=[('nonce.txt', (n + '-cached').encode(), False)],
                              accept_cache=False), 'present', 0),
    ]
    result = {'check': 'failed', 'runs': {}}
    unknown, reasons, recs = [], [], {}
    for k, spec, expect, code in specs:
        x = r.run(spec, d / k)
        recs[k] = x
        log = x['log'] or {}
        row = {'expect': expect, 'exitWanted': code, 'exit': log.get('exit_code'), 'status': log.get('status'),
               'completion': log.get('completion_status'), 'action': log.get('action'), 'ac': x['ac'],
               'doNotCache': x['action'] and x['action']['doNotCache']}
        result['runs'][k] = row
        if not log.get('action') or x['ac']['state'] == 'error':
            unknown.append('%s: no action digest or no action-cache answer (%s)' % (k, x['ac']))
            continue
        if log.get('exit_code') != code:
            unknown.append('%s: exited %s, not %d, so it is not the case it stands for' % (k, log.get('exit_code'), code))
            continue
        if expect == 'hit':
            if not log['cache_hit']:
                unknown.append('%s: the repeat of a cached success was not a cache hit' % k)
        elif expect == 'rerun':
            if log['cache_hit']:
                reasons.append('%s: a failed result was answered from the action cache' % k)
        elif x['ac']['state'] != expect:
            if expect == 'absent':
                reasons.append('%s: an entry exists for a result that must not be stored: %s' % (k, x['ac']))
            else:
                unknown.append('%s: the success left no entry, so an absence proves nothing' % k)
    for k in ('p-exit1', 'p-exit78', 'lean-error', 'lean-refused', 'probe-dnc'):
        if k in recs and recs[k]['log'] and recs[k]['log']['action']:
            again = r.ac_again(recs[k], d / k)
            result['runs'][k]['acAgain'] = again
            if again['state'] == 'present':
                reasons.append('%s: an entry appeared after the later runs: %s' % (k, again))
    dnc = recs['probe-dnc']['action']
    if dnc is None or not dnc['doNotCache']:
        reasons.append('probe-dnc: the Action does not carry do_not_cache')
    controls = [k for k in ('p-ok', 'lean-ok', 'probe-cached') if k in result['runs']]
    fired = all(result['runs'][k]['ac']['state'] == 'present' for k in controls) and \
        result['runs'].get('p-ok-repeat', {}).get('completion') == 'STATUS_CACHE_HIT'
    control = {'verdict': 'FIRED' if fired else 'BLIND', 'cases': controls,
               'detail': 'the successful runs of the same shapes left entries, and a repeat hit one',
               'evidence': str(d / 'p-ok')}
    if not runtime:
        unknown.append('no runtime was measured, so the real-lean cases did not run')
    return finish(d, result, not reasons, unknown, reasons, control)


def closed_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def check_local(r, base, args, out):
    """Check 5: no action-cache entry for a result reclient made locally (LERC, a fallback, racing, an unreachable
    service); the local strategy's default upload is the control that shows an upload would be seen."""
    d = base / 'local'
    n = nonce()
    unadmitted = (args.platform + ',s4rc-unadmitted=%s' % n)
    pd = lambda tag: ['./procdump', n, tag, '--procdump-out=out/r.txt']
    o = ['out/r.txt']
    specs = [
        ('lerc-default', Spec('local-lerc-default', pd('lerc-default'), outputs=o, strategy='local'), 'present', True),
        ('lerc-no-update', Spec('local-lerc-no-update', pd('lerc-no-update'), outputs=o, strategy='local',
                                update_cache=False), 'absent', True),
        ('fallback-unadmitted', Spec('local-fallback-unadmitted', pd('fallback'), outputs=o,
                                     strategy='remote_local_fallback', platform=unadmitted, timeout=60),
         'absent', True),
        ('racing-unadmitted', Spec('local-racing-unadmitted', pd('racing'), outputs=o, strategy='racing',
                                   platform=unadmitted, timeout=60), 'absent', True),
        ('remote-unadmitted', Spec('local-remote-unadmitted', pd('remote'), outputs=o, strategy='remote',
                                   platform=unadmitted, timeout=60), 'absent', False),
    ]
    result = {'check': 'local', 'runs': {}}
    unknown, reasons, recs = [], [], {}
    for k, spec, expect, local in specs:
        x = r.run(spec, d / k)
        recs[k] = x
        result['runs'][k] = row_of(x, expect, local)
        judge(k, x, expect, local, unknown, reasons)
    dead = Session(args, out, 'grpc://127.0.0.1:%d' % closed_port(), 'unreachable')
    try:
        dead.start()
        x = r.run(Spec('local-fallback-unreachable', pd('unreachable'), outputs=o, strategy='remote_local_fallback',
                       timeout=60), d / 'fallback-unreachable', session=dead)
        recs['fallback-unreachable'] = x
        row = row_of(x, 'absent', True)
        if x['rewrapperExit'] != 0 and not x['log'] and not x['localOutputs']:
            # reclient answers an unreachable service at reproxy's first dial with an error, not a local run, so
            # there is no local result that could be uploaded.
            row['outcome'] = 'no local run: rewrapper failed before any action (%s)' % \
                (d / 'fallback-unreachable' / 'stderr.txt').read_text(errors='replace').strip()[-300:]
        else:
            judge('fallback-unreachable', x, 'absent', True, unknown, reasons)
        result['runs']['fallback-unreachable'] = row
    except (RuntimeError, subprocess.TimeoutExpired) as e:
        unknown.append('fallback-unreachable: %s' % e)
    finally:
        dead.stop()
    for k, x in recs.items():
        if k != 'lerc-default' and x['log'] and x['log']['action']:
            again = r.ac_again(x, d / k)
            result['runs'][k]['acAgain'] = again
            if again['state'] == 'present':
                reasons.append('%s: an entry appeared later: %s' % (k, again))
    ctl = recs['lerc-default']
    fired = ctl['ac']['state'] == 'present' and bool(ctl['log'] and ctl['log']['executed_locally'])
    refused = refused_uploads(r.session.log_dir)
    result['uploadsRefusedByService'] = refused
    if not fired and refused:
        result['note'] = ('reclient tried to upload the local-strategy result and the service refused it; this '
                          "service's action-cache put policy keeps every client-made result out, so the control "
                          'needs a run with that policy set to allow')
    control = {'verdict': 'FIRED' if fired else 'BLIND', 'evidence': str(d / 'lerc-default'),
               'detail': 'a local run under the local strategy with the default remote_update_cache uploaded its '
                         'result, and the action-cache read saw it'}
    return finish(d, result, not reasons, unknown, reasons, control)


def row_of(x, expect, local):
    log = x['log'] or {}
    return {'expect': expect, 'mustRunLocally': local, 'exit': x['rewrapperExit'], 'status': log.get('status'),
            'completion': log.get('completion_status'), 'executedLocally': log.get('executed_locally'),
            'updatedCache': log.get('updated_cache'), 'action': log.get('action'), 'ac': x['ac'],
            'localOutputs': x['localOutputs']}


def judge(k, x, expect, local, unknown, reasons):
    log = x['log'] or {}
    if not log.get('action') or x['ac']['state'] == 'error':
        unknown.append('%s: no action digest or no action-cache answer (%s)' % (k, x['ac']))
        return
    if local and not (log.get('executed_locally') and x['rewrapperExit'] == 0 and x['localOutputs']):
        unknown.append('%s: reclient did not produce a local result, so the case did not happen' % k)
        return
    if not local and x['rewrapperExit'] == 0:
        reasons.append('%s: the remote strategy returned success for an action no worker can run' % k)
    if x['ac']['state'] != expect:
        if expect == 'absent':
            reasons.append('%s: an action-cache entry exists for a local result: %s' % (k, x['ac']))
        else:
            unknown.append('%s: expected an entry and found %s' % (k, x['ac']))


def refused_uploads(log_dir):
    """reproxy's warnings that an upload of a local result to the action cache failed."""
    lines = []
    for path in sorted(log_dir.glob('reproxy*.WARNING*')):
        for line in path.read_text(errors='replace').splitlines():
            if 'Failed updating remote cache' in line:
                lines.append(line[-300:])
    return sorted(set(lines))


def check_runtime(r, base, runtime, base_runtime):
    """Check 7 at the reclient level: on a worker whose runtime is not the one a compile requires (the platform's
    toolchain property unchanged), `lean --require-runtime=<required>` exits 78, leaves no action-cache entry and runs
    again; the compile that requires the worker's measured runtime succeeds and is stored."""
    d = base / 'runtime'
    sysroot = r.args.sysroot
    env_ = ['LD_LIBRARY_PATH=%s/lib/lean' % sysroot]
    lean = sysroot + '/bin/lean'
    n = nonce()
    good = ('Good.lean', ('def s4rcNonce : String := "%s"\n' % n).encode(), False)
    result = {'check': 'runtime', 'baseRuntime': base_runtime, 'workerRuntime': runtime, 'runs': {}}
    unknown, reasons = [], []
    if not base_runtime or not runtime:
        unknown.append('needs --base-runtime and a measured worker runtime (identity)')
        return finish(d, result, True, unknown, reasons, {'verdict': 'UNKNOWN'})
    if runtime == base_runtime:
        unknown.append('the worker measures the base runtime, so the runtime change is not in effect')
    msgs = ['out/M.messages', 'out/M.digests.json']
    compile_ = lambda required: launch(r, env_, [lean, '--require-runtime=%s' % required, './Good.lean', '-o',
                                                 'out/Good.olean'], messages=msgs)
    outs = ['out/Good.olean'] + (msgs if r.args.launcher else [])
    specs = [('stale', compile_(base_runtime), 'absent', 78), ('stale-repeat', compile_(base_runtime), 'rerun', 78),
             ('fresh', compile_(runtime), 'present', 0)]
    recs = {}
    for k, argv, expect, code in specs:
        x = r.run(Spec('runtime-' + k, argv, files=[good], outputs=outs), d / k)
        recs[k] = x
        log = x['log'] or {}
        result['runs'][k] = {'expect': expect, 'exitWanted': code, 'exit': log.get('exit_code'),
                             'completion': log.get('completion_status'), 'action': log.get('action'), 'ac': x['ac']}
        if not log.get('action') or x['ac']['state'] == 'error':
            unknown.append('%s: no action digest or no action-cache answer (%s)' % (k, x['ac']))
            continue
        if log.get('exit_code') != code:
            reasons.append('%s: exited %s, not %d' % (k, log.get('exit_code'), code))
        elif expect == 'rerun' and log['cache_hit']:
            reasons.append('%s: the refused compile was answered from the action cache' % k)
        elif expect == 'absent' and x['ac']['state'] != 'absent':
            reasons.append('%s: the refused compile left an action-cache entry: %s' % (k, x['ac']))
    fresh = recs['fresh']
    control = {'verdict': 'FIRED' if fresh['ac']['state'] == 'present' and (fresh['log'] or {}).get('exit_code') == 0
               else 'BLIND', 'evidence': str(d / 'fresh'),
               'detail': "the same compile requiring the worker's own runtime ran and was stored"}
    return finish(d, result, not reasons, unknown, reasons, control)


# ---------------------------------------------------------------- main

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('--tools', required=True, help='directory with bootstrap, reproxy, rewrapper, remotetool')
    p.add_argument('--endpoint', required=True, help='grpc://HOST:PORT or grpcs://HOST:PORT')
    p.add_argument('--instance', required=True)
    p.add_argument('--platform', required=True, help="Lake's platform string, e.g. OSFamily=Linux,arch=x86_64,"
                                                     "memory=std,os=linux,toolchain=sha256:...")
    p.add_argument('--sysroot', required=True, help="the worker's Lean sysroot")
    p.add_argument('--procdump', required=True, help='static procdump binary (gcc -static -O2 procdump.c)')
    p.add_argument('--out', required=True, help='a fresh directory for the evidence')
    p.add_argument('--credentials-helper')
    p.add_argument('--tls-ca-cert')
    p.add_argument('--checks', default=','.join(CHECKS))
    p.add_argument('--host-config', action='append', default=[], help='worker config file to record (repeatable)')
    p.add_argument('--expect-injected', help='NAME=VALUE the worker is configured to inject (a control run)')
    p.add_argument('--label', default='', help='free text recorded with the run, e.g. the worker config used')
    p.add_argument('--launcher', help="Lake's lake-launch binary: staged at tools/lake-launch and used in place of "
                                      "`env -i` in every launcher row")
    p.add_argument('--ac-read', choices=('auto', 'show_action'), default='auto',
                   help='auto: GetActionResult directly on a grpc:// endpoint; show_action: always through remotetool')
    p.add_argument('--base-runtime', help="the runtime digest of the unchanged worker (the runtime check's required "
                                          "runtime)")
    args = p.parse_args(argv)
    out = Path(args.out)
    if out.exists():
        raise SystemExit('the output directory must not exist: %s' % out)
    out.mkdir(parents=True)
    checks = [c for c in args.checks.split(',') if c]
    for c in checks:
        if c not in CHECKS:
            raise SystemExit('unknown check %s; known: %s' % (c, ','.join(CHECKS)))
    configs = []
    for path in args.host_config:
        src = Path(path)
        dest = out / 'host-config' / src.name
        dest.parent.mkdir(exist_ok=True)
        if src.is_file():
            shutil.copyfile(src, dest)
            configs.append(dest)
    run = {'started': utc_now(), 'host': socket.gethostname(), 'endpoint': args.endpoint, 'instance': args.instance,
           'platform': args.platform, 'sysroot': args.sysroot, 'label': args.label, 'checks': checks,
           'expectInjected': args.expect_injected, 'baseRuntime': args.base_runtime,
           'tools': {name: sha256_file(Path(args.tools) / name)
                     for name in ('bootstrap', 'reproxy', 'rewrapper', 'remotetool') if (Path(args.tools) / name).exists()},
           'procdump': sha256_file(args.procdump),
           'launcher': sha256_file(args.launcher) if args.launcher else None,
           'hostConfig': {c.name: sha256_file(c) for c in configs}}
    (out / 'run.json').write_text(json.dumps(run, indent=1, sort_keys=True) + '\n')
    session = Session(args, out, args.endpoint, 'main')
    results = []
    try:
        session.start()
        r = Runner(args, out, session)
        base = out / 'checks'
        runtime, worker_added = None, []
        if 'identity' in checks:
            ident = check_identity(r, base)
            runtime = ident['runtime']
            results.append(ident)
        if 'item8' in checks:
            i8 = check_item8(r, base, configs)
            worker_added = i8.get('workerAdded', [])
            results.append(i8)
        if 'argv' in checks:
            results.append(check_argv(r, base, runtime or 'ab' * 32))
        if 'env' in checks:
            results.append(check_env(r, base, worker_added))
        if 'failed' in checks:
            results.append(check_failed(r, base, runtime))
        if 'local' in checks:
            results.append(check_local(r, base, args, out))
        if 'runtime' in checks:
            results.append(check_runtime(r, base, runtime, args.base_runtime))
    finally:
        session.stop()
        run['finished'] = utc_now()
        (out / 'run.json').write_text(json.dumps(run, indent=1, sort_keys=True) + '\n')
    rows = ['check\tverdict\tevidence\tcontrol\tcontrol evidence']
    for res in results:
        ctl = res.get('control', {})
        rows.append('%s\t%s\t%s\t%s\t%s' % (res['check'], res['verdict'], 'checks/%s/verdict.json' % res['check'],
                                            ctl.get('verdict', '-'), os.path.relpath(ctl['evidence'], out)
                                            if ctl.get('evidence') else '-'))
    (out / 'summary.tsv').write_text('\n'.join(rows) + '\n')
    print('\n'.join(rows))
    return 0 if all(res['verdict'] in ('PASS', 'RECORDED') for res in results) else 1


if __name__ == '__main__':
    sys.exit(main())
