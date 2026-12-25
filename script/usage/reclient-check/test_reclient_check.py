#!/usr/bin/env python3
"""Tests of reclient_check.py against a fake reclient, so that a driver fault shows here and not on a worker VM.

The fake bootstrap/rewrapper/remotetool keep a CAS and an action cache in a directory and run each action on this
machine. They model only what the driver reads: the action log, the Action and Command blobs, and show_action's two
answers. Run: python3 test_reclient_check.py (needs gcc for procdump; no reclient, no service).
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import reclient_check as rc  # noqa: E402

FAKE_REWRAPPER = r'''#!/usr/bin/env python3
import hashlib, json, os, subprocess, sys
from pathlib import Path
store = Path(os.environ['FAKE_RECLIENT_STORE'])
def v(n):
    b = b''
    while True:
        x = n & 0x7f; n >>= 7
        if n: b += bytes([x | 0x80])
        else: return b + bytes([x])
def f(num, val): return v(num << 3 | 2) + v(len(val)) + val
def fi(num, val): return v(num << 3) + v(val)
def put(data):
    h = hashlib.sha256(data).hexdigest()
    (store / 'cas').mkdir(parents=True, exist_ok=True)
    (store / 'cas' / h).write_bytes(data)
    return '%s/%d' % (h, len(data)), f(1, h.encode()) + fi(2, len(data))
args = sys.argv[1:]
cut = args.index('--')
flags = dict(a[2:].split('=', 1) for a in args[:cut])
argv = args[cut + 1:]
allow = [n for n in flags['env_var_allowlist'].split(',') if n]
env = {n: os.environ[n] for n in allow if n in os.environ}
root = flags['exec_root']
for k in env:
    env[k] = ':'.join(os.path.relpath(v, root + '/w') if v.startswith(root + '/w') else v for v in env[k].split(':'))
fault = os.environ.get('FAKE_FAULT', '')
if fault == 'add-env':
    env['FAKE_ADDED'] = 'by the client'
if fault == 'alter-argv':
    argv = [a.replace('two words', 'two  words') for a in argv]
platform = flags['platform']
outs = [o for o in flags['output_files'].split(',') if o]
cmd = b''.join(f(1, a.encode()) for a in argv)
cmd += b''.join(f(2, f(1, k.encode()) + f(2, env[k].encode())) for k in sorted(env))
cmd += f(5, b''.join(f(1, f(1, k.encode()) + f(2, val.encode())) for k, val in
                     sorted(p.split('=', 1) for p in platform.split(','))))
cmd += f(6, b'w') + b''.join(f(7, o[2:].encode()) for o in outs)
cdig, cproto = put(cmd)
strategy = flags['exec_strategy']
update = flags.get('remote_update_cache', 'true') == 'true'
dnc = strategy == 'remote' and not update
action = f(1, cproto) + (fi(7, 1) if dnc else b'')
adig, _ = put(action)
ac = store / 'ac' / adig.replace('/', '_')
unadmitted = 's4rc-unadmitted' in platform
sessions = store / 'sessions'
unreachable = (sessions / hashlib.sha256(flags['server_address'].encode()).hexdigest()).read_text() != '127.0.0.1:1'
completion, status, local = None, None, False
if flags['remote_accept_cache'] == 'true' and ac.exists() and strategy == 'remote':
    rec = json.loads(ac.read_text())
    sys.stdout.buffer.write(bytes.fromhex(rec['stdout']))
    code, completion, status = rec['exit'], 'STATUS_CACHE_HIT', 'CACHE_HIT'
elif strategy == 'remote' and unadmitted:
    print('No workers exist', file=sys.stderr)
    code, completion, status = 45, 'STATUS_REMOTE_FAILURE', 'REMOTE_ERROR'
else:
    local = strategy == 'local' or unadmitted or unreachable
    p = subprocess.run(argv, env=env, capture_output=True)
    sys.stdout.buffer.write(p.stdout)
    code = p.returncode
    status = 'SUCCESS' if code == 0 else 'NON_ZERO_EXIT'
    completion = ('STATUS_LOCAL_EXECUTION' if strategy == 'local' else 'STATUS_LOCAL_FALLBACK') if local else \
        ('STATUS_REMOTE_EXECUTION' if code == 0 else 'STATUS_NON_ZERO_EXIT')
    store_it = (code == 0 or fault == 'store-failures') and ((not local and not dnc) or (strategy == 'local' and update))
    if store_it:
        ac.parent.mkdir(parents=True, exist_ok=True)
        ac.write_text(json.dumps({'exit': code, 'stdout': p.stdout.hex()}))
log = 'command:  {\n\targs:  "x"\n}\nresult:  {\n\tstatus:  %s\n\texit_code:  %d\n}\n' % (status, code)
log += 'remote_metadata:  {\n\tcommand_digest:  "%s"\n\taction_digest:  "%s"\n}\n' % (cdig, adig)
log += 'local_metadata:  {\n\texecuted_locally:  %s\n}\n' % ('true' if local else 'false')
log += 'completion_status:  %s\n' % completion
Path(flags['action_log']).write_text(log)
sys.exit(code)
'''

FAKE_BOOTSTRAP = r'''#!/usr/bin/env python3
import hashlib, os, sys
from pathlib import Path
flags = dict(a[2:].split('=', 1) if '=' in a else (a[2:], 'true') for a in sys.argv[1:])
if 'shutdown' not in flags:
    sessions = Path(os.environ['FAKE_RECLIENT_STORE']) / 'sessions'
    sessions.mkdir(parents=True, exist_ok=True)
    (sessions / hashlib.sha256(flags['server_address'].encode()).hexdigest()).write_text(os.environ['RBE_service'])
'''

FAKE_REMOTETOOL = r'''#!/usr/bin/env python3
import os, shutil, sys
from pathlib import Path
store = Path(os.environ['FAKE_RECLIENT_STORE'])
flags = dict(a[2:].split('=', 1) if '=' in a else (a[2:], 'true') for a in sys.argv[1:])
digest = flags['digest']
if flags['operation'] == 'download_blob':
    src = store / 'cas' / digest.split('/')[0]
    if not src.exists():
        sys.exit('NOT_FOUND')
    shutil.copyfile(src, flags['path'])
elif flags['operation'] == 'show_action':
    ac = store / 'ac' / digest.replace('/', '_')
    print('Command\n=======\n')
    print('Action Result\n\nExit code: 0' if ac.exists() else '\nNo action result in cache.')
'''

FAKE_LEAN = r'''#!/bin/sh
case $1 in
  --runtime-digest) echo c6ae2bad7b6137f06be8ad118e79e25e743006f36df50327bff23663a83896d5; exit 0 ;;
  --require-runtime=c6ae2bad7b6137f06be8ad118e79e25e743006f36df50327bff23663a83896d5) ;;
  --require-runtime=*) exit 78 ;;
esac
shift
src=$1; shift
grep -q '"' "$src" && grep -q ': Nat' "$src" && { echo "$src:1:0: error: type mismatch"; exit 1; }
[ "$1" = -o ] && printf olean > "$2"
'''


class FakeReclientTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix='rc-test.'))
        tools = cls.tmp / 'tools'
        tools.mkdir()
        (tools / 'bootstrap').write_text(FAKE_BOOTSTRAP)
        (tools / 'reproxy').write_text('#!/bin/sh\nexit 0\n')
        (tools / 'rewrapper').write_text(FAKE_REWRAPPER)
        (tools / 'remotetool').write_text(FAKE_REMOTETOOL)
        sysroot = cls.tmp / 'sysroot'
        (sysroot / 'bin').mkdir(parents=True)
        (sysroot / 'lib' / 'lean').mkdir(parents=True)
        (sysroot / 'bin' / 'lean').write_text(FAKE_LEAN)
        for p in list(tools.iterdir()) + [sysroot / 'bin' / 'lean']:
            p.chmod(0o755)
        procdump = cls.tmp / 'procdump'
        subprocess.run(['gcc', '-static', '-O2', '-o', str(procdump), str(HERE / 'procdump.c')], check=True)
        cls.tools, cls.sysroot, cls.procdump = tools, sysroot, procdump
        cls.out, cls.proc = cls.drive('faithful', '', ','.join(rc.CHECKS))

    @classmethod
    def drive(cls, name, fault, checks, extra=()):
        out = cls.tmp / ('out-' + name)
        env = dict(os.environ, FAKE_RECLIENT_STORE=str(cls.tmp / ('store-' + name)), FAKE_FAULT=fault)
        proc = subprocess.run(
            [sys.executable, str(HERE / 'reclient_check.py'), '--tools', str(cls.tools), '--endpoint',
             'grpc://127.0.0.1:1', '--instance', 'lean', '--platform', 'OSFamily=Linux,os=linux,toolchain=sha256:00',
             '--sysroot', str(cls.sysroot), '--procdump', str(cls.procdump), '--out', str(out), '--label', name,
             '--checks', checks, '--ac-read', 'show_action', '--base-runtime', 'b' * 64] + list(extra),
            env=env, capture_output=True, text=True, timeout=600)
        return out, proc

    @classmethod
    def tearDownClass(cls):
        if not os.environ.get('RC_TEST_KEEP'):
            shutil.rmtree(cls.tmp, ignore_errors=True)

    def verdict(self, check, out=None):
        return json.loads(((out or self.out) / 'checks' / check / 'verdict.json').read_text())

    def test_lake_launch_as_the_launcher(self):
        launcher = self.tmp / 'lake-launch'
        subprocess.run(['gcc', '-static', '-O2', '-o', str(launcher),
                        str(HERE.parent.parent.parent / 'src' / 'lake' / 'launcher' / 'lake-launch.c')], check=True)
        out, proc = self.drive('lake-launch', '', 'identity,item8,argv,env,failed,runtime', ['--launcher', str(launcher)])
        for check in ('item8', 'argv', 'env', 'failed', 'runtime'):
            v = self.verdict(check, out)
            self.assertEqual(v['verdict'], 'PASS', (check, v['reasons'], proc.stderr[-2000:]))
        argv = json.loads((out / 'checks' / 'item8' / 'launcher-env0' / 'record.json').read_text())['argv']
        self.assertEqual(argv[0], 'tools/lake-launch')

    def test_each_check_fails_on_its_fault(self):
        for fault, checks, check in (('add-env', 'item8,env', 'env'), ('alter-argv', 'identity,argv', 'argv'),
                                     ('store-failures', 'identity,failed', 'failed')):
            out, proc = self.drive(fault, fault, checks)
            v = self.verdict(check, out)
            self.assertEqual(v['verdict'], 'FAIL', (fault, v['reasons'], proc.stderr[-2000:]))

    def test_driver_runs_every_check(self):
        self.assertTrue((self.out / 'summary.tsv').exists(), self.proc.stdout + self.proc.stderr)
        rows = (self.out / 'summary.tsv').read_text().splitlines()[1:]
        self.assertEqual([r.split('\t')[0] for r in rows], list(rc.CHECKS), self.proc.stderr)

    def test_identity_reads_runtime(self):
        v = self.verdict('identity')
        self.assertEqual(v['runtime'], 'c6ae2bad7b6137f06be8ad118e79e25e743006f36df50327bff23663a83896d5')
        self.assertTrue(v['probeDoNotCache'])
        self.assertRegex(v['paths']['/usr/bin/env'], '^[0-9a-f]{64}$')

    def test_item8_on_this_machine(self):
        v = self.verdict('item8')
        self.assertEqual(v['control']['verdict'], 'FIRED', v)
        self.assertEqual(v['verdict'], 'PASS', v['reasons'])

    def test_argv_env_failed_local_pass_on_a_faithful_fake(self):
        for check in ('argv', 'env', 'failed', 'local', 'runtime'):
            v = self.verdict(check)
            self.assertEqual(v['verdict'], 'PASS', (check, v['reasons']))
            self.assertEqual(v['control']['verdict'], 'FIRED', (check, v['control']))


class AcReadTest(unittest.TestCase):
    """ac_read against a real gRPC server (grpcio's C core, whose HPACK uses Huffman and the dynamic table)."""

    def test_status_codes_and_exit_code(self):
        try:
            import grpc
            from concurrent import futures
        except ImportError:
            self.skipTest('grpcio is not installed (run with a python that has it, e.g. a uv venv)')
        import ac_read
        present = 'ab' * 32 + '/10'

        def handler(request, context):
            if request == ac_read.request_bytes('lean', present):
                return bytes([0x20, 78])
            if b'perm' in request:
                context.abort(grpc.StatusCode.PERMISSION_DENIED, 'denied')
            context.abort(grpc.StatusCode.NOT_FOUND, 'not found')
        server = grpc.server(futures.ThreadPoolExecutor(2))
        server.add_generic_rpc_handlers([grpc.method_handlers_generic_handler(
            'build.bazel.remote.execution.v2.ActionCache',
            {'GetActionResult': grpc.unary_unary_rpc_method_handler(handler)})])
        port = server.add_insecure_port('127.0.0.1:0')
        server.start()
        try:
            code, result, _ = ac_read.get_action_result('127.0.0.1', port, 'lean', present)
            self.assertEqual((code, ac_read.exit_code_of(result)), (0, 78))
            self.assertEqual(ac_read.get_action_result('127.0.0.1', port, 'lean', 'cd' * 32 + '/5')[0], 5)
            self.assertEqual(ac_read.get_action_result('127.0.0.1', port, 'perm', 'cd' * 32 + '/5')[0], 7)
        finally:
            server.stop(0)


class Phase2ArmTest(unittest.TestCase):
    """phase2.py's keep and inactive arms judged on scripted builds (no Lake), each with the fault its control and
    checks must catch."""

    R = 'ba' * 32

    def setUp(self):
        import phase2
        self.phase2 = phase2
        self.tmp = Path(tempfile.mkdtemp(prefix='p2-test.'))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def keep_builds(self, user_in_b2=False, kept=True, b3_kept=False, trace_pin=True):
        R = self.R
        out = self.tmp / 'keep'
        root = out / 'build1' / 'project'

        def fake(name, launcher, root=root, cache=None, endpoint=None, fallback='fail'):
            r = root
            (r / 'Fix').mkdir(parents=True, exist_ok=True)
            (r / 'Fix' / 'Base.lean').touch()
            (r / '.lake').mkdir(exist_ok=True)
            (r / '.lake' / 'User.qtrace').write_bytes(b'QTRC' + (bytes.fromhex(R) if trace_pin else b'\0' * 32))
            launch = lambda m, rt=R, e=0: {'target': m, 'exit': e, 'requiredRuntime': rt}
            ident = {'module': 'Fix.User', 'record': 'decision', 'identity': 'I1'}
            if name == 'build1':
                return {'exit': 0, 'root': str(r), 'launches': [launch('Fix.Base'), launch('Fix.User')],
                        'decisions': [dict(ident, verdict='compile')], 'remote': []}
            if name == 'build2':
                return {'exit': 0, 'root': str(r), 'launches': [launch('Fix.Base')] + ([launch('Fix.User')] if user_in_b2 else []),
                        'decisions': [dict(ident, verdict='keep' if kept else 'compile')], 'remote': []}
            return {'exit': 0, 'root': str(r), 'launches': [launch('Fix.Base')] + ([] if b3_kept else [launch('Fix.User')]),
                    'decisions': [dict(ident, identity='I3', verdict='keep' if b3_kept else 'compile')], 'remote': []}

        args = type('A', (), {'launcher': 'L', 'leaky_launcher': None})()
        return self.phase2.keep_arm(args, out, Path('/nonexistent'), fake)

    def test_keep_passes_on_a_keep(self):
        reasons, unknown, control, _ = self.keep_builds()
        self.assertEqual((reasons, unknown, control['verdict']), ([], [], 'FIRED'))

    def test_keep_fails_when_the_module_is_sent_again(self):
        reasons, _, _, _ = self.keep_builds(user_in_b2=True)
        self.assertTrue(any('sent a compile request' in r for r in reasons), reasons)

    def test_keep_fails_without_a_keep_record(self):
        reasons, _, _, _ = self.keep_builds(kept=False)
        self.assertTrue(any('no keep' in r for r in reasons), reasons)

    def test_keep_fails_when_the_trace_lacks_the_pin(self):
        reasons, _, _, _ = self.keep_builds(trace_pin=False)
        self.assertTrue(any('pinned runtime' in r for r in reasons), reasons)

    def test_keep_control_blind_when_a_used_edit_is_kept(self):
        _, _, control, _ = self.keep_builds(b3_kept=True)
        self.assertEqual(control['verdict'], 'BLIND')

    def inactive(self, exit_=1, launches=(), stored=False):
        out = self.tmp / 'inactive'

        def fake(name, launcher, root=None, cache=None, endpoint=None, fallback='fail'):
            self.assertEqual(fallback, 'fail')
            store = out / name / 'lake-cache' / 'usage' / 'v1' / 'cas'
            store.mkdir(parents=True, exist_ok=True)
            if stored:
                (store / ('1' * 64)).write_bytes(b'QTRC' + b'\0' * 8 + b'Fix' + b'\0' * 7 + b'\x05Leaf3')
            return {'exit': exit_, 'launches': [{'target': t, 'exit': 0, 'requiredRuntime': None} for t in launches],
                    'remote': [{'result': 'error', 'code': 'unavailable'}],
                    'store': self.phase2.store_modules(out / name / 'lake-cache' / 'usage')}

        args = type('A', (), {'launcher': 'L'})()
        return self.phase2.inactive_arm(args, out, Path('/nonexistent'), fake)

    def test_inactive_passes_when_nothing_is_recorded(self):
        reasons, unknown, control, _ = self.inactive()
        self.assertEqual((reasons, unknown, control['verdict']), ([], [], 'FIRED'))

    def test_inactive_fails_on_a_recorded_module(self):
        reasons, _, _, _ = self.inactive(stored=True)
        self.assertTrue(any('holds records' in r for r in reasons), reasons)

    def test_inactive_fails_on_a_reclient_compile(self):
        reasons, _, _, _ = self.inactive(launches=['Fix.Leaf0'])
        self.assertTrue(any('went through reclient' in r for r in reasons), reasons)

    def test_inactive_fails_on_success(self):
        reasons, _, _, _ = self.inactive(exit_=0)
        self.assertTrue(any('succeeded' in r for r in reasons), reasons)


class UnitTest(unittest.TestCase):
    def test_compare_env_reports_a_planted_variable(self):
        c = rc.compare_env([['A', '1'], ['P', 'x']], [['A', '1']])
        self.assertEqual(c['added'], [['P', 'x']])
        self.assertFalse(rc.clean(c))
        self.assertTrue(rc.clean(rc.compare_env([['A', '1']], [['A', '1']])))

    def test_compare_env_reports_changed_and_missing(self):
        c = rc.compare_env([['A', '2']], [['A', '1'], ['B', '']])
        self.assertEqual(c['changed'], [['A', '1', '2']])
        self.assertEqual(c['missing'], ['B'])

    def test_action_log_fields(self):
        log = ('result:  {\n\tstatus:  NON_ZERO_EXIT\n\texit_code:  78\n}\nremote_metadata:  {\n\tresult:  {\n'
               '\t\tstatus:  NON_ZERO_EXIT\n\t}\n\taction_digest:  "%s/298"\n}\ncompletion_status:  '
               'STATUS_NON_ZERO_EXIT\n' % ('9c' * 32))
        p = rc.parse_action_log(log)
        self.assertEqual((p['status'], p['exit_code'], p['action'], p['cache_hit']),
                         ('NON_ZERO_EXIT', 78, '9c' * 32 + '/298', False))

    def test_procdump_parse(self):
        text = 'argv %s\nenviron unreadable\nhash %s absent\n' % (b'a\0b c\0\0'.hex(), b'/x'.hex())
        p = rc.parse_procdump(text)
        self.assertEqual(p['argv'], ['a', 'b c', ''])
        self.assertIsNone(p['environ'])
        self.assertEqual(p['hashes'], {'/x': 'absent'})


if __name__ == '__main__':
    unittest.main()
