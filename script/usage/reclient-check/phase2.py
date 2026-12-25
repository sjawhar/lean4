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
from reclient_check import parse_action_log  # noqa: E402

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


def store_modules(store):
    """The module each usage-store blob names first (a .qtrace or entry starts with its own module's name), by blob."""
    names = {}
    for p in sorted(store.rglob('*')) if store.exists() else []:
        if p.is_file():
            head = p.read_bytes()[:160]
            m = re.search(rb'Fix[\x00-\x1f]{1,16}([A-Za-z][A-Za-z0-9]*)', head)
            names[str(p.relative_to(store))] = ('Fix.' + m.group(1).decode()) if m else None
    return names


def remote_lines(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else None


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('--arm', required=True, choices=('baseline', 'injected', 'mixed', 'exit78'))
    p.add_argument('--toolchain-dir', required=True, help='host Lean toolchain (bin/lake, bin/lean), same githash as the worker')
    p.add_argument('--tools', required=True, help='pinned reclient tool directory')
    p.add_argument('--launcher', required=True, help='lake-launch binary')
    p.add_argument('--leaky-launcher', help='a launcher that keeps the worker environment (the injected arm control)')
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
    summary = {'arm': args.arm, 'nonce': nonce, 'launcher': sha256(Path(args.launcher)),
               'githash': subprocess.run([str(tc / 'bin' / 'lean'), '--githash'], capture_output=True,
                                         text=True).stdout.strip(), 'runs': {}}

    def service_build(name, launcher):
        root = out / name / 'project'
        write_fixture(root, args.arm, nonce)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('LAKE_', 'RBE_', 'LEAN_'))}
        env.update({
            'PATH': '%s:%s' % (tc / 'bin', os.environ.get('PATH', '/usr/bin:/bin')),
            'LAKE_REMOTE_EXEC': args.endpoint, 'LAKE_REMOTE_EXEC_INSTANCE': args.instance,
            'LAKE_REMOTE_EXEC_TOOLCHAIN': args.remote_toolchain, 'LAKE_REMOTE_EXEC_SYSROOT': args.sysroot,
            'LAKE_REMOTE_EXEC_FALLBACK': 'fail', 'LAKE_REMOTE_EXEC_TIMEOUT': '600',
            'LAKE_REMOTE_EXEC_RECLIENT_DIR': str(Path(args.tools).resolve()),
            'LAKE_REMOTE_EXEC_LAUNCHER': str(Path(launcher).resolve()),
            'LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR': str(out / name / 'reclient'),
            'LAKE_REMOTE_EXEC_LOG': str(out / name / 'remote.jsonl'),
            'LAKE_CACHE_DIR': str(out / name / 'lake-cache'), 'TMPDIR': str(out / name / 'tmp'),
        })
        (out / name / 'tmp').mkdir(parents=True)
        rc = run([str(tc / 'bin' / 'lake'), 'build', 'Fix'], root, env, out / name / 'build.log')
        lib = root / '.lake' / 'build' / 'lib' / 'lean'
        rec = {'exit': rc, 'launches': launches(out / name / 'reclient'), 'remote': remote_lines(out / name / 'remote.jsonl'),
               'oleans': {p.name: sha256(p) for p in sorted(lib.rglob('*.olean'))} if lib.exists() else {}}
        if rc == 0 or (lib / 'Fix' / 'ReadsEnv.olean').exists():
            rb = subprocess.run([str(tc / 'bin' / 'lean'), 'Read.lean'], cwd=root, capture_output=True, text=True,
                                env={'PATH': env['PATH'], 'LEAN_PATH': str(lib)})
            rec['readback'] = (rb.stdout + rb.stderr).strip()
        store = out / name / 'lake-cache' / 'usage'
        rec['store'] = store_modules(store)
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
    main_rec = service_build('service', args.launcher)
    probes = [l for l in main_rec['launches'] if l['target'] == 'lean-runtime-probe']
    compiles = [l for l in main_rec['launches'] if l['target'] not in ('lean-runtime-probe', 'verify Lean toolchain')]
    summary['probes'], summary['compileLaunches'] = len(probes), len(compiles)
    refused = [l for l in compiles if l['exit'] == 78]
    summary['exit78Launches'] = [l['target'] for l in refused]
    if not main_rec['launches']:
        unknown.append('Lake launched nothing through reclient (see service/build.log)')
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
        stored = set(main_rec['store'].values())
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
                if mod in stored:
                    reasons.append('%s: the unpinned compile has a usage-store entry' % mod)
            elif unpinned:
                reasons.append('%s: an unpinned compile before the bound' % mod)
        summary['fellBack'] = fell_back
        summary['storedModules'] = sorted(m for m in stored if m)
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
    summary['control'] = control
    if reasons:
        summary['verdict'] = 'FAIL'
    elif unknown or control.get('verdict') != 'FIRED':
        summary['verdict'] = 'UNKNOWN'
    else:
        summary['verdict'] = 'PASS'
    summary['reasons'] = reasons + unknown
    (out / 'summary.json').write_text(json.dumps(summary, indent=1, sort_keys=True) + '\n')
    print(json.dumps({k: summary[k] for k in ('arm', 'verdict', 'reasons', 'probes', 'compileLaunches')}, indent=1))
    return 0 if summary['verdict'] == 'PASS' else 1


if __name__ == '__main__':
    sys.exit(main())
