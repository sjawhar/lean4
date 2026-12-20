#!/usr/bin/env python3
"""covtable.py COLUMN=RUN_DIR ...: one Markdown row per c-seal case (LINUX-2693 verification v24), with each column's
outcome read from that run's result/test-usageCutoffSealed*.log (`SEAL-RESULT[...]`, `BIND-RESULT[...]`). A case a run
did not reach prints `not run`; a column whose run has no such log prints `UNKNOWN (no log)`."""
import glob, os, re, sys

ROWS = [
    ('import all, read directly', 'usageCutoffSealedReader', 'direct'),
    ('import all, through attributes', 'usageCutoffSealedReader', 'attributes'),
    ('import all, wrapped', 'usageCutoffSealedReader', 'wrapped'),
    ('import all, inlined', 'usageCutoffSealedReader', 'inlined'),
    ('import all, inlined (module file)', 'usageCutoffSealedReader', 'inlinedmodule'),
    ('import all, through a chain', 'usageCutoffSealedReader', 'chain'),
    ('import all, from a dependency package', 'usageCutoffSealedReader', 'dependency'),
    ('constructed private name', 'usageCutoffSealedReader', 'reflect'),
    ('open private ... in', 'usageCutoffSealedReader', 'openprivatein'),
    ('open private ... from', 'usageCutoffSealedReader', 'openprivate'),
    ('evalConst', 'usageCutoffSealedReader', 'evalconst'),
    ('find by name', 'usageCutoffSealedReader', 'findname'),
    ("the importer's own macro", 'usageCutoffSealedReader', 'macro'),
    ("another plain module's elaborator", 'usageCutoffSealedReader', 'elabcode'),
    ('modifyStateRaw hands imported state to a callback', 'usageCutoffSealedReader', 'mutstate'),
    ('recording switched off: extension policy cleared', 'usageCutoffSealedReader', 'policyclear'),
    ('  control: the same read, policy intact', 'usageCutoffSealedReader', 'policyctl'),
    ('recording switched off: table registered as digested', 'usageCutoffSealedReader', 'digestreg'),
    ('  control: the same read, registry intact', 'usageCutoffSealedReader', 'digestctl'),
    ('recording switched off: usage recording flag', 'usageCutoffSealedReader', 'recoff'),
    ('recording switched off: recorded names cleared', 'usageCutoffSealedReader', 'usedclear'),
    ('compiler-generated variant, by extern symbol', 'usageCutoffSealedReader', 'redargsym'),
    ('compiler-generated variant, by IR name', 'usageCutoffSealedReader', 'redargname'),
    ('workspace SigExt read with getSigCore?', 'usageCutoffSealedReader', 'customext'),
    ('workspace DeclExt read with getDeclCore?', 'usageCutoffSealedReader', 'customdecl'),
    ('workspace @[extern] bound to a toolchain symbol', 'usageCutoffSealedReader', 'externsym'),
    ('read through an import with no usage digest', 'usageCutoffSealedReader', 'toolchainrecord'),
    ('interpreted generic recording reader does not mark (Iris shape)', 'usageCutoffSealedReader', 'genericreader'),
    ('  control: a raw read under it marks', 'usageCutoffSealedReader', 'genericraw'),
    ('import all of a module with no sealed data keeps the importer', 'usageCutoffSealedReader', 'unrelated'),
    ('recording reader only (control)', 'usageCutoffSealedReader', 'recording'),
    ('recording reader, kept (precision control)', 'usageCutoffSealedReader', 'recordingkept'),
    ('mangled-name probe', 'usageCutoffSealedReader', 'mangled'),
    ('closure record bound by the decision: reader in K', 'usageCutoffSealedBinding', 'control'),
    ("  K's build-directory .usage rewritten, bound .usekey kept", 'usageCutoffSealedBinding', 'tampered'),
    ('  clean K only in the artifact cache', 'usageCutoffSealedBinding', 'cacheonly'),
]


def outcomes(run):
    res, logs = {}, glob.glob(os.path.join(run, 'result', 'test-usageCutoffSealed*.log'))
    for f in logs:
        test = os.path.basename(f)[len('test-'):-len('.log')]
        for line in open(f, errors='replace'):
            m = re.match(r'(SEAL|BIND)-RESULT\[(\w+)\]: ([A-Z ]+?):', line)
            if m:
                res[(test, m.group(2))] = m.group(3)
    return res, bool(logs)


cols = [a.split('=', 1) for a in sys.argv[1:]]
data = [(name,) + outcomes(run) for name, run in cols]
print('| c-seal case | test: case | ' + ' | '.join(n for n, _, _ in data) + ' |')
print('|---|---|' + '---|' * len(data))
for label, test, case in ROWS:
    cells = [(r.get((test, case), 'not run') if ok else 'UNKNOWN (no log)') for _, r, ok in data]
    print(f'| {label} | {test}: {case} | ' + ' | '.join(cells) + ' |')
