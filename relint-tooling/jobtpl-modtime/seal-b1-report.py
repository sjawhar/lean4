#!/usr/bin/env python3
"""seal-b1-report.py LOG...: counts the log-only design B'1 prototype's reports (LINUX-2693 seal hardening) in Lake build
logs, read from stdin when LOG is '-'. Each compile that wrote a usage record prints `SEAL-B1 module=M ... flagged=F
exemptFlagged=X`, then `SEAL-B1-SRC`, `SEAL-B1-CHAIN` and `SEAL-B1-EVAL` lines. Prints the totals, the sources by
module, the evaluation sites by module, and one example chain per source; a log with no SEAL-B1 line says UNKNOWN."""
import collections, re, sys

TOOL = ('Init', 'Std', 'Lean', 'Lake', 'LeanIR')
mods = {}            # module -> (flagged, exemptFlagged, roots, reached)
srcs = collections.defaultdict(set)      # source declaration -> modules whose compile reaches it
src_mod = {}
src_why = {}
chains = {}
evals = collections.defaultdict(set)     # (site, primitive) -> modules
eval_mod = {}
errors = []
unsafe = collections.defaultdict(set)   # (site, const) -> modules
unsafe_mod = {}
pat = re.compile(r'SEAL-B1(-SRC|-CHAIN|-EVAL|-UNSAFE|-ERROR)? (module=\S+.*)$')
for path in sys.argv[1:] or ['-']:
    f = sys.stdin if path == '-' else open(path, errors='replace')
    for line in f:
        m = pat.search(line.rstrip('\n'))
        if not m:
            continue
        kind, rest = m.group(1) or '', m.group(2)
        mod = re.match(r'module=(\S+)', rest).group(1)
        if kind == '':
            kv = dict(re.findall(r'(\w+)=(\S+)', rest))
            mods[mod] = (kv.get('flagged') == '1', kv.get('exemptFlagged') == '1', int(kv.get('roots', 0)),
                         int(kv.get('reached', 0)))
        elif kind == '-SRC':
            s = re.search(r' src=(\S+) srcModule=(\S+) why=(.*)$', rest)
            srcs[s.group(1)].add(mod)
            src_mod[s.group(1)] = s.group(2)
            src_why[s.group(1)] = s.group(3)
        elif kind == '-CHAIN':
            c = rest.split(' ', 1)[1]
            chains.setdefault(c.split(' > ')[-1], (mod, c))
        elif kind == '-EVAL':
            s = re.search(r' site=(\S+) siteModule=(\S+) primitive=(\S+)', rest)
            evals[(s.group(1), s.group(3))].add(mod)
            eval_mod[s.group(1)] = s.group(2)
        elif kind == '-UNSAFE':
            u = re.search(r' site=(\S+) siteModule=(\S+) const=(\S+)', rest)
            unsafe[(u.group(1), u.group(3))].add(mod)
            unsafe_mod[u.group(1)] = u.group(2)
        else:
            errors.append(rest)
if not mods:
    print('UNKNOWN: no SEAL-B1 report line in the logs read')
    sys.exit(0)
def ws(m):
    return m.split('.')[0] not in TOOL
mach = [m for m in mods if m.split('.')[0] in ('Linux', 'Firmware', 'MachCSL', 'MachCSLMeta', 'LeanRV64D', 'Sail')
        or not m.split('.')[0] in ('Batteries', 'Iris', 'Qq')]
print(f'compiles reported: {len(mods)} (machcsl tree, incl. vendored model/Sail: {len(mach)})')
for label, idx in (('flagged as is', 0), ('flagged with the exemption stand-ins (Iris deserialize, Qq.Commands, '
                                          'MachCSL.BlockTac)', 1)):
    allf = sum(1 for v in mods.values() if v[idx])
    machf = sum(1 for m in mach if mods[m][idx])
    print(f'{label}: {allf} of {len(mods)} compiles; {machf} of {len(mach)} machcsl-tree compiles')
print(f'errors: {len(errors)}')
for e in errors[:10]:
    print('  ERROR', e[:300])
print('\nsources (declaration, its module, compiles reaching it, why):')
for s, ms in sorted(srcs.items(), key=lambda kv: -len(kv[1])):
    print(f'  {len(ms):6d}  {s}  [{src_mod[s]}]  {src_why[s][:200]}')
    if s in chains:
        print(f'          e.g. in {chains[s][0]}: {chains[s][1][:400]}')
print('\nevaluation sites (site, its module, primitive, compiles reaching it):')
for (s, p), ms in sorted(evals.items(), key=lambda kv: -len(kv[1])):
    print(f'  {len(ms):6d}  {s}  [{eval_mod[s]}]  {p}')
bt = set()
for (s, p), ms in evals.items():
    if eval_mod[s] == 'MachCSL.BlockTac':
        bt |= ms
print(f'\nBlockTac: compiles whose runnable code reaches a MachCSL.BlockTac evaluation site: {len(bt)}')

# The default-deny variant: a reached reference to any unsafe toolchain constant is a source, except the reviewed
# non-reinterpreting ones (ALLOW) and the checked evaluation primitives, whose call sites the SRC lines judge.
ALLOW = {'unsafeBaseIO', 'unsafeIO', 'unsafeEIO', 'ptrAddrUnsafe', 'withPtrAddr', 'withPtrAddrUnsafe', 'ptrEq',
         'ptrEqList', 'withPtrEq', 'withPtrEqUnsafe'}
CHECKED = {'Lean.evalConstCheck', 'Lean.Environment.evalConstCheck', "Lean.Meta.evalExpr'", 'Lean.Meta.evalExpr'}
if unsafe:
    print('\nreached references to unsafe toolchain constants (const, site, its module, compiles):')
    for (site, c), ms in sorted(unsafe.items(), key=lambda kv: -len(kv[1])):
        tag = 'allowed' if c in ALLOW else ('checked-eval' if c in CHECKED else 'DENY')
        print(f'  {len(ms):6d}  {c}  at {site}  [{unsafe_mod[site]}]  {tag}')
    deny = set()
    deny_x = set()
    for (site, c), ms in unsafe.items():
        if c in ALLOW or c in CHECKED:
            continue
        deny |= ms
        ex = site == 'Iris.ProofMode.SynthTacticEntrySerialized.deserialize' or unsafe_mod[site] in ('Qq.Commands', 'MachCSL.BlockTac')
        if not ex:
            deny_x |= ms
    srcflag = {m for m, v in mods.items() if v[0]}
    srcflag_x = {m for m, v in mods.items() if v[1]}
    allm = set(mods)
    machs = set(mach)
    for label, a, b in (('default-deny, as is', deny | srcflag, None), ('default-deny, with the stand-in exemptions', deny_x | srcflag_x, None)):
        print(f'{label}: {len(a)} of {len(allm)} compiles; {len(a & machs)} of {len(machs)} machcsl-tree compiles')
