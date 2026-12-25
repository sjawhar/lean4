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

        def fake(name, launcher, root=None, cache=None, endpoint=None, fallback='fail', require_launch=True):
            self.assertEqual(fallback, 'fail')
            self.assertFalse(require_launch)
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


def _pv(n):
    out = b''
    while True:
        b, n = n & 0x7F, n >> 7
        if n:
            out += bytes([b | 0x80])
        else:
            return out + bytes([b])


def _pf(num, val):
    return _pv(num << 3 | 2) + _pv(len(val)) + val


def _pi(num, val):
    return _pv(num << 3) + _pv(val)


class FakeCas:
    """A dict CAS: put(bytes) -> 'hash/size'."""

    def __init__(self):
        self.blobs = {}

    def put(self, data):
        import hashlib
        d = '%s/%d' % (hashlib.sha256(data).hexdigest(), len(data))
        self.blobs[d] = data
        return d

    def get(self, digest):
        return self.blobs.get(digest)


def _dproto(digest):
    h, size = digest.split('/')
    return _pf(1, h.encode()) + _pi(2, int(size))


def staged_action(cas, launcher_bytes, argv0='tools/lake-launch', workdir='w'):
    """An Action whose input root holds `launcher_bytes` at workdir/tools/lake-launch; returns its digest."""
    f = cas.put(launcher_bytes)
    tools = cas.put(_pf(1, _pf(1, b'lake-launch') + _pf(2, _dproto(f)) + _pi(4, 1)))
    w = cas.put(_pf(2, _pf(1, b'tools') + _pf(2, _dproto(tools))))
    root = cas.put(_pf(2, _pf(1, workdir.encode()) + _pf(2, _dproto(w))))
    cmd = cas.put(_pf(1, argv0.encode()) + _pf(1, b'--') + _pf(6, workdir.encode()))
    return cas.put(_pf(1, _dproto(cmd)) + _pf(2, _dproto(root)))


class Phase2LauncherTest(unittest.TestCase):
    """phase2.py's launcher checks: the staged launcher read from Action, Command and input root, the decoy mark, the
    default-path arm; each with the fault it must catch."""

    def setUp(self):
        import hashlib
        import phase2
        self.phase2, self.h = phase2, hashlib
        self.tmp = Path(tempfile.mkdtemp(prefix='p2-launch.'))
        self.L, self.D = b'\x7fELF static lake-launch', b'\x7fELF decoy'
        self.log = self.tmp / 'build.log'
        self.log.write_bytes(b'lake: remote: ok\n')
        phase2.DECOY_MARK.unlink(missing_ok=True)

    def tearDown(self):
        self.phase2.DECOY_MARK.unlink(missing_ok=True)
        shutil.rmtree(self.tmp, ignore_errors=True)

    def report(self, actions, cas, require=True, expected=None):
        rec = {'launches': [{'action': a} for a in actions]}
        return self.phase2.launcher_report(cas, rec, self.log, expected or self.h.sha256(self.L).hexdigest(), require)

    def test_staged_launcher_is_read_from_the_input_root(self):
        cas = FakeCas()
        a = staged_action(cas, self.L)
        argv0, digest, why = self.phase2.staged_program(cas, a)
        self.assertEqual((argv0, digest, why), ('tools/lake-launch', self.h.sha256(self.L).hexdigest(), None))
        self.assertTrue(self.report([a], cas)['ok'])

    def test_decoy_staged_fails_the_check(self):
        cas = FakeCas()
        r = self.report([staged_action(cas, self.L), staged_action(cas, self.D)], cas)
        self.assertFalse(r['ok'])
        self.assertIn(self.h.sha256(self.D).hexdigest(), r['stagedLaunchers'])

    def test_mark_file_fails_the_check(self):
        cas = FakeCas()
        a = staged_action(cas, self.L)
        self.phase2.DECOY_MARK.write_text('ran')
        self.assertFalse(self.report([a], cas)['ok'])

    def test_mark_text_in_the_build_log_fails_the_check(self):
        cas = FakeCas()
        a = staged_action(cas, self.L)
        self.log.write_bytes(b'error: S4RC-DECOY-LAUNCHER-RAN\n')
        self.assertFalse(self.report([a], cas)['ok'])

    def test_unreadable_blob_fails_the_check(self):
        cas = FakeCas()
        a = staged_action(cas, self.L)
        del cas.blobs[next(d for d, b in cas.blobs.items() if b'lake-launch' in b and b.startswith(b'\n'))]
        r = self.report([a], cas)
        self.assertFalse(r['ok'])
        self.assertTrue(r['unread'])

    def test_no_launch_passes_only_when_none_is_required(self):
        cas = FakeCas()
        self.assertFalse(self.report([], cas)['ok'])
        self.assertTrue(self.report([], cas, require=False)['ok'])

    def test_direct_action_is_not_a_launcher_action(self):
        cas = FakeCas()
        r = self.report([staged_action(cas, self.L), staged_action(cas, b'lean', argv0='/sys/bin/lean')], cas)
        self.assertTrue(r['ok'], r)
        self.assertEqual(r['actionsNotLaunched'], 1)

    def test_mark_detector_control(self):
        decoy = self.tmp / 'decoy'
        subprocess.run(['gcc', '-static', '-O2', '-o', str(decoy), str(HERE / 'decoy_launcher.c')], check=True)
        self.assertEqual(self.phase2.mark_detector_control(decoy)['verdict'], 'FIRED')
        self.assertFalse(self.phase2.DECOY_MARK.exists())
        self.assertEqual(self.phase2.mark_detector_control(Path('/bin/true'))['verdict'], 'BLIND')

    def default_arm(self, preexisting=None, control_succeeds=False):
        tc = self.tmp / 'tc'
        (tc / 'bin').mkdir(parents=True)
        dest = tc / 'bin' / 'lake-launch'
        if preexisting is not None:
            dest.write_bytes(preexisting)
        launcher = self.tmp / 'L'
        launcher.write_bytes(self.L)
        out = self.tmp / 'out'
        seen = {}

        def fake(name, launcher_, expected=None, judge=True, **kw):
            self.assertIsNone(launcher_)
            seen[name] = dest.read_bytes() if dest.exists() else None
            (out / name).mkdir(parents=True, exist_ok=True)
            ok = dest.exists() or control_succeeds
            (out / name / 'build.log').write_text('' if ok else 'error: no static launcher at %s\n' % dest)
            return {'exit': 0 if ok else 1, 'launcherCheck': {'ok': ok},
                    'launches': [{'target': 'Fix.Leaf0', 'exit': 0}] if ok else []}

        args = type('A', (), {'launcher': str(launcher)})()
        result = self.phase2.default_arm(args, out, tc, fake)
        return result, seen, dest

    def test_default_arm_uses_bin_lake_launch_and_restores(self):
        (reasons, unknown, control, extra), seen, dest = self.default_arm(preexisting=b'python launcher')
        self.assertEqual((reasons, unknown, control['verdict']), ([], [], 'FIRED'))
        self.assertEqual(seen, {'default': self.L, 'control-no-default': None})
        self.assertEqual(dest.read_bytes(), b'python launcher')

    def test_default_arm_control_blind_when_lake_builds_without_the_file(self):
        (_, _, control, _), _, dest = self.default_arm(control_succeeds=True)
        self.assertEqual(control['verdict'], 'BLIND')
        self.assertFalse(dest.exists())


FAKE_LAKE = r"""#!/bin/sh
# A scripted Lake for the command-line rows: the service does not answer, as in the inactive arm.
printf '%s\n' '{"target":"Fix","result":"error","code":"unavailable"}' >> "$LAKE_REMOTE_EXEC_LOG"
echo "lake: remote: the build service did not answer"
exit 75
"""

FAKE_LEAN_GITHASH = """#!/bin/sh
[ "$1" = --githash ] && echo c986b7c9b929f6b88a4490264a10858482c380f2
exit 0
"""


def run_as_command(script_dir, tmp, decoy, tc, name):
    """Runs phase2.py exactly as the command lines do, and returns what is wrong with the run: no output, no
    summary.json, no verdict, or an exit status that disagrees with the verdict (0 exactly when it is PASS)."""
    out = tmp / ('out-' + name)
    proc = subprocess.run(
        [sys.executable, str(script_dir / 'phase2.py'), '--arm', 'inactive', '--toolchain-dir', str(tc),
         '--tools', str(tc / 'bin'), '--launcher', str(decoy), '--remote-toolchain', 'sha256:' + '0' * 64,
         '--sysroot', '/nonexistent', '--decoy-launcher', str(decoy), '--out', str(out)],
        capture_output=True, text=True, timeout=300)
    problems = []
    if not proc.stdout.strip():
        problems.append('no output on stdout')
    summary = out / 'summary.json'
    if not summary.exists():
        problems.append('no summary.json')
        verdict = None
    else:
        verdict = json.loads(summary.read_text()).get('verdict')
        if verdict not in ('PASS', 'FAIL', 'UNKNOWN'):
            problems.append('summary.json has no verdict')
    if (proc.returncode == 0) != (verdict == 'PASS'):
        problems.append('exit %d with verdict %s' % (proc.returncode, verdict))
    return problems, proc, verdict


class Phase2CommandTest(unittest.TestCase):
    """The scripts in the bundle run as commands, as the VM runs them; a script that defines main() and never calls it
    exits 0 in silence, and these rows must catch that."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix='p2-cmd.'))
        cls.decoy = cls.tmp / 'decoy-launcher'
        subprocess.run(['gcc', '-static', '-O2', '-o', str(cls.decoy), str(HERE / 'decoy_launcher.c')], check=True)
        cls.tc = cls.tmp / 'tc'
        (cls.tc / 'bin').mkdir(parents=True)
        for name, text in (('lake', FAKE_LAKE), ('lean', FAKE_LEAN_GITHASH)):
            (cls.tc / 'bin' / name).write_text(text)
            (cls.tc / 'bin' / name).chmod(0o755)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def copy_scripts(self, name, without_main_call=False):
        d = self.tmp / name
        shutil.copytree(HERE, d, ignore=shutil.ignore_patterns('__pycache__', 'test_*'))
        if without_main_call:
            text = (d / 'phase2.py').read_text()
            guard = "\n\nif __name__ == '__main__':\n    sys.exit(main())\n"
            self.assertIn(guard, text)
            (d / 'phase2.py').write_text(text.replace(guard, '\n'))
        return d

    def test_control_a_phase2_that_never_calls_main_fails_the_row(self):
        problems, proc, _ = run_as_command(self.copy_scripts('old', without_main_call=True), self.tmp, self.decoy,
                                           self.tc, 'old')
        self.assertEqual(proc.returncode, 0)
        self.assertIn('no output on stdout', problems)
        self.assertIn('no summary.json', problems)
        self.assertIn('exit 0 with verdict None', problems)

    def test_phase2_run_as_a_command_writes_its_verdict(self):
        problems, proc, verdict = run_as_command(self.copy_scripts('new'), self.tmp, self.decoy, self.tc, 'new')
        self.assertEqual(problems, [], proc.stdout + proc.stderr)
        self.assertEqual(verdict, 'PASS', proc.stdout)

    def test_leaky_launcher_run_as_a_command_writes_its_output(self):
        out = self.tmp / 'leaky.c'
        proc = subprocess.run([sys.executable, str(HERE / 'leaky_launcher.py'),
                               str(HERE.parent.parent.parent / 'src' / 'lake' / 'launcher' / 'lake-launch.c'), str(out)],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn('putenv(*e)', out.read_text())


class StoreNamingTest(unittest.TestCase):
    """store_modules on REAL record heads (testdata/README.md): head B's store keeps output blobs whose text names Fix.*
    beside its records; only QTRC/QCTB blobs are records, each named by the name it stores. A recorded unpinned compile
    of the root module Fix (its real QTRC or QCTB, planted) must make the mixed arm's store check fail."""

    REAL = HERE / 'testdata' / 'store-c986b7c9-mixed'
    ROOT = HERE / 'testdata' / 'root-fix'
    FELL_BACK = ['Fix', 'Fix.Leaf1', 'Fix.Leaf2', 'Fix.Leaf3', 'Fix.Leaf4', 'Fix.Leaf5']

    def setUp(self):
        import phase2
        self.phase2 = phase2
        self.tmp = Path(tempfile.mkdtemp(prefix='store-names.'))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def copy_real(self, plant=None):
        d = self.tmp / ('store-' + (plant or 'clean'))
        shutil.copytree(self.REAL, d)
        if plant:
            shutil.copyfile(self.ROOT / plant, d / 'v1' / 'cas' / ('f' * 64))
        return d

    def test_real_store_names_only_its_records(self):
        names = self.phase2.store_modules(self.REAL)
        self.assertEqual(sorted({m for m in names.values() if m}),
                         ['Fix.Leaf0', 'Fix.Leaf6', 'Fix.Leaf7', 'Fix.ReadsEnv'])
        self.assertEqual(sum(1 for m in names.values() if m), 8)
        self.assertEqual(self.phase2.fallback_record_findings(self.FELL_BACK, names), ([], []))

    def test_control_the_bundle_7b_rule_fails_the_real_store(self):
        import re

        def old(head):
            m = re.search(rb'Fix[\x00-\x1f]{1,16}([A-Za-z][A-Za-z0-9]*)', head)
            return ('Fix.' + m.group(1).decode()) if m else ('Fix' if b'Fix' in head else None)
        names = {str(p.relative_to(self.REAL)): old(p.read_bytes()[:160]) for p in self.REAL.rglob('*') if p.is_file()}
        reasons, _ = self.phase2.fallback_record_findings(self.FELL_BACK, names)
        self.assertEqual(reasons, ['Fix: the unpinned compile has a usage-store entry'])

    def test_planted_root_records_are_reported(self):
        for plant in ('QTRC-root-Fix', 'QCTB-root-Fix'):
            names = self.phase2.store_modules(self.copy_real(plant))
            self.assertEqual(names['v1/cas/' + 'f' * 64], 'Fix', plant)
            reasons, _ = self.phase2.fallback_record_findings(self.FELL_BACK, names)
            self.assertEqual(reasons, ['Fix: the unpinned compile has a usage-store entry'], plant)
        clean = self.phase2.store_modules(self.copy_real())
        self.assertEqual(self.phase2.fallback_record_findings(self.FELL_BACK, clean), ([], []))

    def test_control_the_bundle_7c_rule_misses_the_root_contribution(self):
        import re
        head = (self.ROOT / 'QCTB-root-Fix').read_bytes()[:160]
        m = re.search(rb'Fix[\x00-\x1f]{1,16}([A-Za-z][A-Za-z0-9]*)', head)
        self.assertEqual(('Fix.' + m.group(1).decode()) if m else 'Fix', 'Fix.Leaf0')

    def test_unreadable_record_name_leaves_the_check_unknown(self):
        d = self.copy_real()
        (d / 'v1' / 'cas' / ('e' * 64)).write_bytes(b'QTRC\x02' + b'\x00' * 100)
        names = self.phase2.store_modules(d)
        reasons, unknown = self.phase2.fallback_record_findings(self.FELL_BACK, names)
        self.assertEqual(reasons, [])
        self.assertTrue(unknown)

    def test_inactive_still_counts_every_blob(self):
        self.assertIn('?', self.phase2.recorded_modules(self.REAL))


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
