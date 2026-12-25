#!/usr/bin/env python3
"""Lake through the real reclient and a real Buildbarn worker (LINUX-2693 task 4.21, checks 6-8).

Builds a small fixture with Lake in service mode (`--exec_strategy=remote`, lake-launch) on a worker VM and judges
one arm per run, since each arm needs its own worker configuration:

- `injected` (check 6): the worker adds S4RC_INJECTED to every action. Fix.ReadsEnv reads it at elaboration; the
  compile must see it unset, and the remote .olean must equal a clean local build's bytes. Control: the same build
  with `--leaky-launcher` (a launcher that keeps the worker's environment) must see it set.
- `mixed` (check 7): the worker runs two runners on one platform with different runtimes. Every compile that lands on
  the other runtime exits 78; Lake probes again and resends; no output of a refused attempt is kept, and the build
  ends with every module built. Control: at least one refusal happened (else the arm did not test anything).
- `exit78` (check 8): Fix.Exit78's own code exits 78. Lake makes at most 3 attempts, probing before each, then fails
  the module as an ordinary failure with no output. Control: the other modules of the same build succeed.

- `keep`: an unread edit keeps Fix.User with its pinned identity; a read edit is the control.
- `inactive`: a service that does not answer records nothing; a planted pinless record is the control.
- `default`: no static-launcher override; Lake takes bin/lake-launch beside itself. Control: without that file the build
  fails and names it.

Every build sets LAKE_REMOTE_EXEC_LAUNCHER to a decoy (decoy_launcher.c), as images set it to the Python launcher, and
checks that the decoy left no mark and that every launched action staged the expected launcher's bytes (read from the
CAS: Action, Command, input root). Controls: the decoy run directly leaves its mark (every arm), and in `baseline` the
decoy named as the static launcher fails the staged-launcher check.

Evidence goes under --out; summary.json holds the verdict. README.md says how to run it.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from reclient_check import _digest, decode_action, decode_command, parse_action_log, proto_fields  # noqa: E402

READS_ENV = '''import Lean
open Lean Elab Command in
elab "s4rc_env" : command => do
  let v ← IO.getEnv "S4RC_INJECTED"
  elabCommand (← `(def $(mkIdent `seenEnv) : String := $(quote (v.getD "unset"))))
s4rc_env
'''
EXIT78 = '#eval (IO.Process.exit 78 : IO Unit)\n'
READ = 'import Fix.ReadsEnv\n#eval IO.println s!"seenEnv={seenEnv}"\n'


def write_fixture(root, arm, nonce):
    (root / 'Fix').mkdir(parents=True)
    (root / 'lakefile.toml').write_text('name = "fix"\n\n[[lean_lib]]\nname = "Fix"\n')
    mods = ['Leaf%d' % i for i in range(8)]
    for m in mods:
        (root / 'Fix' / (m + '.lean')).write_text('def %s : String := "%s-%s"\n' % (m.lower(), m, nonce))
    # The nonce keeps each run's actions out of the action cache that earlier runs filled.
    (root / 'Fix' / 'ReadsEnv.lean').write_text(READS_ENV + '-- %s\n' % nonce)
    imports = ['Fix.' + m for m in mods] + ['Fix.ReadsEnv']
    if arm == 'keep':
        # Fix.User reads Fix.Base's `base` (its type) and nothing else of it, so a new theorem in Fix.Base is an edit
        # it does not read, and a change of `base`'s type is one it reads (the pattern of remoteExecUsageKeep).
        (root / 'Fix' / 'Base.lean').write_text('def base : Nat := 1\n')
        (root / 'Fix' / 'User.lean').write_text('import Fix.Base\ndef user := base + 1\n')
        imports += ['Fix.Base', 'Fix.User']
    if arm == 'exit78':
        (root / 'Fix' / 'Exit78.lean').write_text(EXIT78)
        imports.append('Fix.Exit78')
    (root / 'Fix.lean').write_text(''.join('import %s\n' % i for i in imports))
    (root / 'Read.lean').write_text(READ)


def run(cmd, cwd, env, log, timeout=3600):
    with open(log, 'wb') as f:
        p = subprocess.run(cmd, cwd=cwd, env=env, stdout=f, stderr=subprocess.STDOUT, timeout=timeout)
    return p.returncode


def launches(log_dir):
    """Every rewrapper launch Lake logged: target, and the action log's status, exit code and action digest."""
    out = []
    for launch in sorted(log_dir.rglob('*.launch')):
        text = launch.read_text(errors='replace')
        m = re.search(r' for (.+?) \(exec_root=', text)
        action_log = launch.with_suffix('')
        log_text = action_log.read_text(errors='replace') if action_log.exists() else ''
        parsed = parse_action_log(log_text) if log_text else None
        required = re.search(r'--require-runtime=([0-9a-f]{64})', log_text)
        out.append({'target': m.group(1) if m else None, 'launch': str(launch.relative_to(log_dir)),
                    'status': parsed and parsed['status'], 'exit': parsed and parsed['exit_code'],
                    'completion': parsed and parsed['completion_status'], 'action': parsed and parsed['action'],
                    'requiredRuntime': required.group(1) if required else None})
    return out


RECORD_MAGIC = (b'QTRC', b'QCTB')  # a module's trace and its contribution record


def record_module(head):
    """The module a QTRC/QCTB record is of, read from its head: the name is stored as an ASCII component count ('1' for
    Fix, '2' for Fix.Leaf0), then per component 0x01, a little-endian u64 length and the bytes. The fixture's first
    component is Fix. None when the head holds no such name."""
    i = head.find(b'\x01\x03' + b'\x00' * 7 + b'Fix')
    if i < 1:
        return None
    count = head[i - 1] - 0x30
    if not 1 <= count <= 8:
        return None
    pos, parts = i, []
    for _ in range(count):
        if pos + 9 > len(head) or head[pos] != 1:
            return None
        n = int.from_bytes(head[pos + 1:pos + 9], 'little')
        if pos + 9 + n > len(head):
            return None
        parts.append(head[pos + 9:pos + 9 + n].decode('utf-8', 'replace'))
        pos += 9 + n
    return '.'.join(parts)


def store_modules(store):
    """For each usage-store blob, the module it is a record of: a trace (QTRC) or contribution (QCTB), named by
    record_module ('?' when a record's name cannot be read). Any other blob (an output Lake keeps beside the records:
    .olean, .ilean, C, an index or a service record) is no module's record and maps to None, even when its text names
    Fix.* symbols."""
    names = {}
    for p in sorted(store.rglob('*')) if store.exists() else []:
        if p.is_file():
            head = p.read_bytes()[:200]
            names[str(p.relative_to(store))] = (record_module(head) or '?') if head.startswith(RECORD_MAGIC) else None
    return names


def fallback_record_findings(fell_back, names):
    """The mixed arm's store check: (reasons, unknowns). A module that took the unpinned compile after the bound must
    have no record; a record whose module cannot be read leaves the check unable to say."""
    stored = {m for m in names.values() if m}
    reasons = ['%s: the unpinned compile has a usage-store entry' % mod for mod in sorted(fell_back) if mod in stored]
    unread = sorted(k for k, m in names.items() if m == '?')
    unknown = ['records whose module cannot be read: %s' % unread] if unread else []
    return reasons, unknown


def blob_runtimes(store, candidates):
    """For each usage-store blob, the candidate runtime digests whose 32 bytes it holds (a trace records its runtime)."""
    out = {}
    for p in sorted(store.rglob('*')) if store.exists() else []:
        if p.is_file():
            data = p.read_bytes()
            out[str(p.relative_to(store))] = sorted(c for c in candidates if c and bytes.fromhex(c) in data)
    return out


def decisions(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []


def remote_lines(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else None


# The decoy (decoy_launcher.c) leaves this file on the machine that runs it, and this text on its stderr.
DECOY_MARK = Path('/tmp/s4rc-decoy-launcher-ran')
DECOY_TEXT = b'S4RC-DECOY-LAUNCHER-RAN'


class Cas:
    """CAS reads through the pinned remotetool, each blob checked against its digest (plaintext endpoints only)."""

    def __init__(self, tools, endpoint, instance, log_dir):
        if not endpoint.startswith('grpc://'):
            raise SystemExit('phase2.py reads the CAS of a grpc:// endpoint only: %s' % endpoint)
        self.flags = ['--service=%s' % endpoint[len('grpc://'):], '--instance=%s' % instance, '--service_no_security',
                      '--log_dir=%s' % log_dir, '--rpc_timeouts=default=30s']
        self.tool, self.dir, self.cache = str(Path(tools) / 'remotetool'), Path(log_dir), {}
        self.dir.mkdir(parents=True, exist_ok=True)

    def get(self, digest):
        if digest in self.cache:
            return self.cache[digest]
        path = self.dir / digest.replace('/', '_')
        proc = subprocess.run([self.tool] + self.flags + ['--operation=download_blob', '--digest=%s' % digest,
                                                          '--path=%s' % path, '--overwrite'], capture_output=True,
                              timeout=180)
        data = path.read_bytes() if proc.returncode == 0 and path.exists() else None
        if data is not None:
            hash_, size = digest.split('/')
            if hashlib.sha256(data).hexdigest() != hash_ or len(data) != int(size):
                data = None
        self.cache[digest] = data
        return data


def directory_entries(data):
    """build.bazel.remote.execution.v2.Directory: {name: ('file' | 'dir', digest)}."""
    out = {}
    for number, value in proto_fields(data):
        if number in (1, 2):
            node = dict(proto_fields(value))
            out[node.get(1, b'').decode('utf-8')] = ('file' if number == 1 else 'dir', _digest(node.get(2, b'')))
    return out


def staged_program(cas, action_digest):
    """The Command's argv[0] and the digest of the file at that path in the action's input root (relative to the
    working directory), or a reason it could not be read."""
    data = cas.get(action_digest)
    if data is None:
        return None, None, 'the Action blob could not be read'
    action = decode_action(data)
    cdata = cas.get(action['commandDigest']) if action['commandDigest'] else None
    if cdata is None:
        return None, None, 'the Command blob could not be read'
    command = decode_command(cdata)
    if not command['arguments']:
        return None, None, 'the Command has no argv'
    argv0 = command['arguments'][0]
    if argv0.startswith('/'):
        return argv0, None, None  # a program of the worker image, staged by no action
    parts = [x for x in command['workingDirectory'].split('/') + argv0.split('/') if x and x != '.']
    if '..' in parts:
        return argv0, None, 'argv[0] leaves the input root'
    digest = action['inputRootDigest']
    for i, name in enumerate(parts):
        ddata = cas.get(digest)
        if ddata is None:
            return argv0, None, 'an input Directory blob could not be read'
        entry = directory_entries(ddata).get(name)
        want = 'file' if i == len(parts) - 1 else 'dir'
        if entry is None or entry[0] != want:
            return argv0, None, 'the input root has no %s %s' % (want, '/'.join(parts[:i + 1]))
        digest = entry[1]
    return argv0, digest.split('/')[0], None


def launcher_report(cas, rec, build_log, expected, require_launch=True):
    """Which launcher the build's actions staged and ran. `ok`: the decoy left no mark (file or log text), and every
    action started through tools/lake-launch staged exactly `expected`'s bytes, with at least one such action unless
    `require_launch` is false (a build that must send nothing)."""
    staged, unread, direct = {}, [], 0
    for action in sorted({l['action'] for l in rec['launches'] if l.get('action')}):
        argv0, digest, why = staged_program(cas, action)
        if why:
            unread.append([action, why])
        elif argv0 != 'tools/lake-launch':
            direct += 1
        else:
            staged.setdefault(digest, []).append(action)
    log = build_log.read_bytes() if build_log.exists() else b''
    report = {'expected': expected, 'markFile': DECOY_MARK.exists(), 'markInBuildLog': DECOY_TEXT in log,
              'stagedLaunchers': {d: len(a) for d, a in staged.items()}, 'unread': unread,
              'actionsNotLaunched': direct}
    report['ok'] = bool(expected) and not report['markFile'] and not report['markInBuildLog'] and not unread and \
        set(staged) <= {expected} and (bool(staged) or not require_launch)
    return report


def mark_detector_control(decoy):
    """Runs the decoy once as anything would: the mark checks must see it. Clears the mark before and after."""
    stale = DECOY_MARK.exists()
    DECOY_MARK.unlink(missing_ok=True)
    proc = subprocess.run([str(decoy)], capture_output=True, timeout=30)
    seen = DECOY_MARK.exists() and DECOY_TEXT in proc.stderr and proc.returncode == 97
    DECOY_MARK.unlink(missing_ok=True)
    return {'verdict': 'FIRED' if seen else 'BLIND', 'staleMarkRemoved': stale, 'exit': proc.returncode,
            'detail': 'the decoy run directly left its mark file and stderr text and exited 97'}


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('--arm', required=True,
                   choices=('baseline', 'injected', 'mixed', 'exit78', 'keep', 'inactive', 'default'))
    p.add_argument('--toolchain-dir', required=True, help='host Lean toolchain (bin/lake, bin/lean), same githash as the worker')
    p.add_argument('--tools', required=True, help='pinned reclient tool directory')
    p.add_argument('--launcher', required=True, help='lake-launch binary')
    p.add_argument('--leaky-launcher', help='a launcher that keeps the worker environment (the injected arm control)')
    p.add_argument('--decoy-launcher', required=True,
                   help='decoy_launcher.c built static: set as LAKE_REMOTE_EXEC_LAUNCHER, which Lake must not read')
    p.add_argument('--endpoint', default='grpc://127.0.0.1:18980')
    p.add_argument('--instance', default='lean')
    p.add_argument('--remote-toolchain', required=True, help='LAKE_REMOTE_EXEC_TOOLCHAIN, e.g. sha256:<runner image>')
    p.add_argument('--sysroot', required=True, help="the worker's Lean sysroot")
    p.add_argument('--out', required=True)
    args = p.parse_args()
    out = Path(args.out)
    if out.exists():
        raise SystemExit('the output directory must not exist: %s' % out)
    out.mkdir(parents=True)
    tc = Path(args.toolchain_dir).resolve()
    nonce = uuid.uuid4().hex
    cas = Cas(args.tools, args.endpoint, args.instance, out / 'cas')
    summary = {'arm': args.arm, 'nonce': nonce, 'launcher': sha256(Path(args.launcher)),
               'decoy': sha256(Path(args.decoy_launcher)), 'launcherChecks': {}, 'launcherFaults': [],
               'markControl': mark_detector_control(Path(args.decoy_launcher).resolve()),
               'githash': subprocess.run([str(tc / 'bin' / 'lean'), '--githash'], capture_output=True,
                                         text=True).stdout.strip(), 'runs': {}}

    def service_build(name, launcher, root=None, cache=None, endpoint=None, fallback='fail', expected=None, judge=True,
                      require_launch=True):
        """One `lake build Fix` in service mode. `launcher` is LAKE_REMOTE_EXEC_STATIC_LAUNCHER (None: unset, so Lake
        takes its toolchain's bin/lake-launch); LAKE_REMOTE_EXEC_LAUNCHER is always the decoy. `expected` is the
        launcher whose bytes every launched action must stage (default: the one Lake should use); `judge` adds a
        failed launcher check to the arm's reasons."""
        if root is None:
            root = out / name / 'project'
            write_fixture(root, args.arm, nonce)
        cache = cache or out / name / 'lake-cache'
        env = {k: v for k, v in os.environ.items() if not k.startswith(('LAKE_', 'RBE_', 'LEAN_'))}
        env.update({
            'PATH': '%s:%s' % (tc / 'bin', os.environ.get('PATH', '/usr/bin:/bin')),
            'LAKE_REMOTE_EXEC': endpoint or args.endpoint, 'LAKE_REMOTE_EXEC_INSTANCE': args.instance,
            'LAKE_REMOTE_EXEC_TOOLCHAIN': args.remote_toolchain, 'LAKE_REMOTE_EXEC_SYSROOT': args.sysroot,
            'LAKE_REMOTE_EXEC_FALLBACK': fallback, 'LAKE_REMOTE_EXEC_TIMEOUT': '600',
            'LAKE_REMOTE_EXEC_RECLIENT_DIR': str(Path(args.tools).resolve()),
            # Images set the old variable to the Python launcher: Lake must not read it.
            'LAKE_REMOTE_EXEC_LAUNCHER': str(Path(args.decoy_launcher).resolve()),
            'LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR': str(out / name / 'reclient'),
            'LAKE_REMOTE_EXEC_LOG': str(out / name / 'remote.jsonl'),
            'LAKE_CACHE_DIR': str(cache), 'TMPDIR': str(out / name / 'tmp'),
            'LAKE_USAGE_DECISIONS': str(out / name / 'decisions.jsonl'),
        })
        if launcher is not None:
            env['LAKE_REMOTE_EXEC_STATIC_LAUNCHER'] = str(Path(launcher).resolve())
        want = expected or sha256(Path(launcher) if launcher is not None else tc / 'bin' / 'lake-launch')
        DECOY_MARK.unlink(missing_ok=True)
        (out / name / 'tmp').mkdir(parents=True)
        rc = run([str(tc / 'bin' / 'lake'), 'build', 'Fix'], root, env, out / name / 'build.log')
        lib = root / '.lake' / 'build' / 'lib' / 'lean'
        rec = {'exit': rc, 'launches': launches(out / name / 'reclient'), 'remote': remote_lines(out / name / 'remote.jsonl'),
               'oleans': {p.name: sha256(p) for p in sorted(lib.rglob('*.olean'))} if lib.exists() else {}}
        if rc == 0 or (lib / 'Fix' / 'ReadsEnv.olean').exists():
            rb = subprocess.run([str(tc / 'bin' / 'lean'), 'Read.lean'], cwd=root, capture_output=True, text=True,
                                env={'PATH': env['PATH'], 'LEAN_PATH': str(lib)})
            rec['readback'] = (rb.stdout + rb.stderr).strip()
        store = cache / 'usage'
        rec['store'] = store_modules(store)
        rec['decisions'] = decisions(out / name / 'decisions.jsonl')
        rec['root'] = str(root)
        rec['launcherCheck'] = launcher_report(cas, rec, out / name / 'build.log', want, require_launch)
        summary['launcherChecks'][name] = rec['launcherCheck']
        if judge and not rec['launcherCheck']['ok']:
            summary['launcherFaults'].append('%s: launcher check failed: %s' % (name, rec['launcherCheck']))
        (out / name / 'record.json').write_text(json.dumps(rec, indent=1, sort_keys=True) + '\n')
        summary['runs'][name] = {k: rec[k] for k in ('exit', 'readback') if k in rec}
        return rec

    def local_build():
        root = out / 'local' / 'project'
        write_fixture(root, args.arm, nonce)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('LAKE_', 'RBE_', 'LEAN_', 'S4RC_'))}
        env.update({'PATH': '%s:%s' % (tc / 'bin', os.environ.get('PATH', '/usr/bin:/bin')),
                    'LAKE_CACHE_DIR': str(out / 'local' / 'lake-cache')})
        rc = run([str(tc / 'bin' / 'lake'), 'build', 'Fix.ReadsEnv'], root, env, out / 'local' / 'build.log')
        lib = root / '.lake' / 'build' / 'lib' / 'lean'
        return {'exit': rc, 'oleans': {p.name: sha256(p) for p in sorted(lib.rglob('*.olean'))} if lib.exists() else {}}

    reasons, unknown, control = [], [], {'verdict': 'UNKNOWN'}
    if args.arm in ('keep', 'inactive', 'default'):
        arm = {'keep': keep_arm, 'inactive': inactive_arm, 'default': default_arm}[args.arm]
        return finish(summary, out, *arm(args, out, tc, service_build))
    main_rec = service_build('service', args.launcher)
    probes = [l for l in main_rec['launches'] if l['target'] == 'lean-runtime-probe']
    compiles = [l for l in main_rec['launches'] if l['target'] not in ('lean-runtime-probe', 'verify Lean toolchain')]
    summary['probes'], summary['compileLaunches'] = len(probes), len(compiles)
    refused = [l for l in compiles if l['exit'] == 78]
    summary['exit78Launches'] = [l['target'] for l in refused]
    if not main_rec['launches']:
        unknown.append('Lake launched nothing through reclient (see service/build.log)')
    if args.arm == 'baseline':
        # The launcher check's control: the decoy named as the static launcher must fail the same check.
        ctl = service_build('control-decoy-static', args.decoy_launcher, expected=summary['launcher'], judge=False)
        summary['launcherControl'] = {'verdict': 'BLIND' if ctl['launcherCheck']['ok'] else 'FIRED',
                                      'check': ctl['launcherCheck'],
                                      'detail': 'with the decoy as the static launcher, the launcher check failed'}
        if ctl['launcherCheck']['ok']:
            unknown.append('the launcher check passed with the decoy as the static launcher, so it is blind')
    if args.arm in ('baseline', 'injected'):
        if main_rec['exit'] != 0:
            reasons.append('the service build failed (exit %s)' % main_rec['exit'])
        if main_rec.get('readback') != 'seenEnv=unset':
            reasons.append('the remote compile of Fix.ReadsEnv saw %r, not unset' % main_rec.get('readback'))
        loc = local_build()
        summary['local'] = loc
        a, b = main_rec['oleans'].get('ReadsEnv.olean'), loc['oleans'].get('ReadsEnv.olean')
        summary['readsEnvOlean'] = {'service': a, 'local': b}
        if not a or not b:
            unknown.append('no ReadsEnv.olean to compare (service %s, local %s)' % (a, b))
        elif a != b:
            reasons.append('the remote ReadsEnv.olean differs from a clean local build')
        if args.arm == 'injected':
            if not args.leaky_launcher:
                unknown.append('no --leaky-launcher, so the control did not run')
            else:
                leak = service_build('control-leaky', args.leaky_launcher)
                fired = leak.get('readback') == 'seenEnv=set-by-worker'
                control = {'verdict': 'FIRED' if fired else 'BLIND', 'readback': leak.get('readback'),
                           'detail': 'with a launcher that keeps the worker environment, the compile saw the injected '
                                     'variable'}
        else:
            control = {'verdict': 'FIRED' if probes and compiles else 'BLIND',
                       'detail': 'the build sent a probe and compiles through reclient'}
    elif args.arm == 'mixed':
        # A module refused at every pinned attempt gets one unpinned compile, whose result is kept but recorded in no
        # store entry (the parent's ruling, 2026-12-25).
        if main_rec['exit'] != 0:
            reasons.append('the build did not end with every module built (exit %s)' % main_rec['exit'])
        for line in main_rec['remote']:
            if line.get('result') in ('executed', 'cached') and line.get('exitCode') == 78:
                reasons.append('a module line records a refused compile as its result: %s' % line.get('target'))
        if refused and len(probes) < 2:
            reasons.append('a compile exited 78 but Lake did not probe again')
        by_module = {}
        for l in compiles:
            by_module.setdefault(l['target'], []).append(l)
        fell_back = []
        for mod, ls in sorted(by_module.items()):
            pinned_refused = [l for l in ls if l['requiredRuntime'] and l['exit'] == 78]
            unpinned = [l for l in ls if not l['requiredRuntime']]
            if len(pinned_refused) >= 3:
                fell_back.append(mod)
                if len(unpinned) != 1 or unpinned[0]['exit'] != 0:
                    reasons.append('%s: refused at the bound, then %d unpinned compiles (%s), not one that succeeded' %
                                   (mod, len(unpinned), [l['exit'] for l in unpinned]))
            elif unpinned:
                reasons.append('%s: an unpinned compile before the bound' % mod)
        summary['fellBack'] = fell_back
        summary['storedModules'] = sorted({m for m in main_rec['store'].values() if m})
        store_reasons, store_unknown = fallback_record_findings(fell_back, main_rec['store'])
        reasons += store_reasons
        unknown += store_unknown
        control = {'verdict': 'FIRED' if refused else 'BLIND', 'refusals': len(refused), 'fellBack': fell_back,
                   'detail': 'at least one compile landed on the other runtime and was refused'}
        if refused and not fell_back:
            unknown.append('no module reached the bound, so the unpinned fallback was not exercised')
    else:
        exit_mod = [l for l in compiles if 'Exit78' in (l['target'] or '')]
        pinned = [l for l in exit_mod if l['requiredRuntime']]
        unpinned = [l for l in exit_mod if not l['requiredRuntime']]
        summary['exit78Attempts'] = {'pinned': len(pinned), 'unpinned': len(unpinned),
                                     'exits': [l['exit'] for l in exit_mod]}
        if len(pinned) != 3 or len(unpinned) > 1:
            reasons.append('Fix.Exit78 was sent %d times pinned and %d unpinned, not 3 and at most 1' %
                           (len(pinned), len(unpinned)))
        if any(l['exit'] != 78 for l in exit_mod):
            reasons.append('an attempt of Fix.Exit78 did not exit 78: %s' % [l['exit'] for l in exit_mod])
        if main_rec['exit'] == 0:
            reasons.append('the build succeeded although Fix.Exit78 always exits 78')
        if 'Exit78.olean' in main_rec['oleans']:
            reasons.append('Fix.Exit78 has an .olean')
        if 'Fix.Exit78' in main_rec['store'].values():
            reasons.append('the usage store holds an entry naming Fix.Exit78')
        others = [n for n in main_rec['oleans'] if n.startswith('Leaf')]
        control = {'verdict': 'FIRED' if len(others) == 8 else 'BLIND', 'leafOleans': len(others),
                   'detail': "the build's other modules compiled remotely"}
    return finish(summary, out, reasons, unknown, control)


def finish(summary, out, reasons, unknown, control, extra=None):
    summary.update(extra or {})
    reasons = reasons + summary.get('launcherFaults', [])
    if summary.get('markControl', {}).get('verdict') != 'FIRED':
        unknown = unknown + ['the decoy mark detector did not fire: %s' % summary.get('markControl')]
    summary['control'] = control
    if reasons:
        summary['verdict'] = 'FAIL'
    elif unknown or control.get('verdict') != 'FIRED':
        summary['verdict'] = 'UNKNOWN'
    else:
        summary['verdict'] = 'PASS'
    summary['reasons'] = reasons + unknown
    (out / 'summary.json').write_text(json.dumps(summary, indent=1, sort_keys=True) + '\n')
    print(json.dumps({k: summary.get(k) for k in ('arm', 'verdict', 'reasons', 'probes', 'compileLaunches')}, indent=1))
    return 0 if summary['verdict'] == 'PASS' else 1


def module_launches(rec, module):
    return [l for l in rec['launches'] if l['target'] == module]


def keep_arm(args, out, tc, service_build):
    """Build, an unused edit to Fix.Base (a new theorem), build again in the same workspace: Fix.User is kept with no
    compile request, its keep names the identity of its pinned compile, and its trace holds the pinned runtime.
    Control: a third build after a used edit (`base` becomes an Int) must compile Fix.User again and keep nothing of it.
    With --leaky-launcher, a fourth build with a launcher of other bytes must not keep it either (the identity binds
    the launcher's SHA-256)."""
    reasons, unknown = [], []
    b1 = service_build('build1', args.launcher)
    root, cache = Path(b1['root']), out / 'build1' / 'lake-cache'
    user1 = module_launches(b1, 'Fix.User')
    pins1 = sorted({l['requiredRuntime'] for l in user1 if l['requiredRuntime'] and l['exit'] == 0})
    if b1['exit'] != 0 or not pins1:
        unknown.append('build 1 did not compile Fix.User remotely under a pin (exit %s, launches %s)' %
                       (b1['exit'], [(l['exit'], bool(l['requiredRuntime'])) for l in user1]))
    d1 = [d for d in b1['decisions'] if d.get('module') == 'Fix.User' and d.get('record') == 'decision']
    with open(root / 'Fix' / 'Base.lean', 'a') as f:
        f.write('theorem s4rcUnused : True := trivial\n')
    b2 = service_build('build2', args.launcher, root=root, cache=cache)
    d2 = [d for d in b2['decisions'] if d.get('module') == 'Fix.User' and d.get('record') == 'decision']
    leaf0 = [l for l in module_launches(b2, 'Fix.Base') if l['exit'] == 0]
    extra = {'build1': {'exit': b1['exit'], 'userPins': pins1, 'userDecisions': d1},
             'build2': {'exit': b2['exit'], 'userLaunches': len(module_launches(b2, 'Fix.User')),
                        'baseLaunches': len(leaf0), 'userDecisions': d2,
                        'userRemote': [r for r in b2['remote'] if r.get('target') == 'Fix.User']}}
    if b2['exit'] != 0:
        reasons.append('build 2 failed (exit %s)' % b2['exit'])
    if not leaf0:
        unknown.append('build 2 did not compile the edited Fix.Base, so the edit did not reach the build')
    if module_launches(b2, 'Fix.User'):
        reasons.append('build 2 sent a compile request for Fix.User, which an unused edit must not need')
    keep = [d for d in d2 if d.get('verdict') == 'keep']
    if not keep:
        reasons.append('build 2 recorded no keep for Fix.User: %s' % d2)
    elif d1 and keep[0].get('identity') != d1[-1].get('identity'):
        reasons.append('the keep names identity %s, not the identity %s of the pinned compile in build 1' %
                       (keep[0].get('identity'), d1[-1].get('identity')))
    elif not d1:
        unknown.append('build 1 recorded no decision for Fix.User, so the kept identity cannot be compared')
    traces = [p for p in (root / '.lake').rglob('User*') if p.is_file() and p.suffix in ('.qtrace', '.trace')]
    held = sorted({c[:8] for t in traces for c in pins1 if bytes.fromhex(c) in t.read_bytes()})
    extra['build2']['userTraces'] = [str(t.relative_to(root)) for t in traces]
    extra['build2']['tracePins'] = held
    if pins1 and not held:
        reasons.append("no trace of Fix.User holds build 1's pinned runtime %s" % pins1[0][:8])
    base_src = root / 'Fix' / 'Base.lean'
    base_src.write_text(base_src.read_text().replace('def base : Nat := 1', 'def base : Int := 1', 1))
    b3 = service_build('build3-used-edit', args.launcher, root=root, cache=cache)
    user3 = [l for l in module_launches(b3, 'Fix.User') if l['exit'] == 0]
    d3 = [d for d in b3['decisions'] if d.get('module') == 'Fix.User' and d.get('record') == 'decision']
    extra['build3'] = {'exit': b3['exit'], 'userLaunches': len(user3), 'userDecisions': d3}
    fired = bool(user3) and not any(d.get('verdict') == 'keep' for d in d3)
    control = {'verdict': 'FIRED' if fired else 'BLIND',
               'detail': "after a used edit (base's type), Fix.User was compiled again and not kept"}
    if args.leaky_launcher:
        b4 = service_build('build4-other-launcher', args.leaky_launcher, root=root, cache=cache)
        user4 = [l for l in module_launches(b4, 'Fix.User') if l['exit'] == 0]
        d4 = [d for d in b4['decisions'] if d.get('module') == 'Fix.User' and d.get('record') == 'decision']
        extra['build4'] = {'exit': b4['exit'], 'userLaunches': len(user4), 'userDecisions': d4}
        if any(d.get('verdict') == 'keep' for d in d4) or not user4:
            reasons.append('with a launcher of other bytes Fix.User was kept or not compiled: the keep does not bind '
                           'the launcher')
    return reasons, unknown, control, extra


def inactive_arm(args, out, tc, service_build):
    """An inactive session: the service does not answer at the start (a closed port) and LAKE_REMOTE_EXEC_FALLBACK is
    `fail`. Every module that needs a compile fails; no compile goes through reclient; nothing is recorded, so the usage
    store holds no blob for any module. Control: the same check on a copy of that store with one planted pinless record
    must report it."""
    import socket
    reasons, unknown = [], []
    with socket.socket() as s_:
        s_.bind(('127.0.0.1', 0))
        dead = 'grpc://127.0.0.1:%d' % s_.getsockname()[1]
    ina = service_build('inactive', args.launcher, endpoint=dead, fallback='fail', require_launch=False)
    compiles = [l for l in ina['launches'] if l['target'] not in ('lean-runtime-probe', 'verify Lean toolchain')]
    store = out / 'inactive' / 'lake-cache' / 'usage'
    extra = {'endpoint': dead, 'inactive': {'exit': ina['exit'], 'compileLaunches': len(compiles),
                                            'remote': sorted({(r.get('result'), r.get('code')) for r in ina['remote']}),
                                            'stored': ina['store']}}
    if ina['exit'] == 0:
        reasons.append('the build succeeded with the service not answering and the fallback `fail`')
    if compiles:
        reasons.append('%d compiles went through reclient with the session inactive' % len(compiles))
    recorded = recorded_modules(store)
    if recorded:
        reasons.append('the usage store holds records with the session inactive: %s' % recorded)
    if not ina['remote']:
        unknown.append('Lake wrote no module line, so the build did not reach the service path')
    # Control: one pinless record (a trace head naming Fix.Leaf0, as a store blob begins) planted into a copy of the
    # inactive store must be reported by the same check.
    planted = out / 'planted-store' / 'usage'
    if store.exists():
        shutil.copytree(store, planted)
    blob = planted / 'v1' / 'cas' / ('0' * 64)
    blob.parent.mkdir(parents=True, exist_ok=True)
    blob.write_bytes(b'QTRC\x02' + b'\x00' * 8 + b'2' + b'\x01' + (3).to_bytes(8, 'little') + b'Fix' + b'\x01' +
                     (5).to_bytes(8, 'little') + b'Leaf0' + b'\x00' * 64)  # the name as a real record stores it
    caught = recorded_modules(planted)
    extra['planted'] = {'blob': str(blob.relative_to(out)), 'reported': caught}
    control = {'verdict': 'FIRED' if 'Fix.Leaf0' in caught else 'BLIND',
               'detail': 'a planted pinless record of Fix.Leaf0 in a copy of the store is reported'}
    return reasons, unknown, control, extra


def recorded_modules(store):
    """The modules the usage store holds a record of (every blob counts; an unnamed one as '?')."""
    return sorted({m or '?' for m in store_modules(store).values()})


def default_arm(args, out, tc, service_build):
    """No static-launcher override: Lake takes bin/lake-launch beside itself, as the route-lake overlay ships it (L is
    copied to H/bin/lake-launch for the arm; the decoy stays in LAKE_REMOTE_EXEC_LAUNCHER). Pass: the build succeeds and
    every launched action staged L's bytes with no decoy mark. Control: without H/bin/lake-launch the same build fails,
    sends no compile, and names that path, so the default path is the one Lake reads."""
    reasons, unknown = [], []
    dest = tc / 'bin' / 'lake-launch'
    backup = tc / 'bin' / 'lake-launch.s4rc-orig'
    had = dest.exists()
    extra = {'defaultPath': str(dest), 'preexisting': sha256(dest) if had else None}
    if had:
        os.replace(dest, backup)
    try:
        shutil.copyfile(args.launcher, dest)
        os.chmod(dest, 0o755)
        b1 = service_build('default', None)
        compiles = [l for l in b1['launches'] if l['target'] not in ('lean-runtime-probe', 'verify Lean toolchain')]
        extra['default'] = {'exit': b1['exit'], 'compileLaunches': len(compiles), 'check': b1['launcherCheck']}
        if b1['exit'] != 0:
            reasons.append('the build with the default launcher path failed (exit %s)' % b1['exit'])
        if not compiles:
            unknown.append('the build with the default launcher path sent no compile')
        os.unlink(dest)
        b2 = service_build('control-no-default', None, expected=sha256(Path(args.launcher)), judge=False)
        log = (out / 'control-no-default' / 'build.log').read_text(errors='replace')
        sent = [l for l in b2['launches'] if l['target'] not in ('lean-runtime-probe', 'verify Lean toolchain')]
        fired = b2['exit'] != 0 and not sent and str(dest) in log
        extra['controlNoDefault'] = {'exit': b2['exit'], 'compileLaunches': len(sent), 'pathNamed': str(dest) in log}
        control = {'verdict': 'FIRED' if fired else 'BLIND',
                   'detail': 'without H/bin/lake-launch the build failed, sent no compile and named that path'}
    finally:
        if dest.exists():
            os.unlink(dest)
        if had:
            os.replace(backup, dest)
    return reasons, unknown, control, extra


if __name__ == '__main__':
    sys.exit(main())
