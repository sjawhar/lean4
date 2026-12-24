#!/usr/bin/env bash
# One case of `lake usage-imports verify` (INTERFACE.md, section `verify`), from the red team's attacks on it
# (usage-imports-verify-run2.json to run5.json): `case.sh NAME` makes the workspace work/NAME, builds it with the usage
# cutoff on, lets `analyze` propose dropping T.Edit's unread import of T.Spare, and checks what `verify` says of it.
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/../common.sh"

export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
PY="${PYTHON:-python3}"
FIX="$PY $HERE/../usageImports/fixture.py"

NAME=$1
mkdir -p "$HERE/work/$NAME"
cd "$HERE/work/$NAME"

# T.Edit imports Lean, T.Base and T.Spare, and reads only base
base() {
  mkdir -p T
  printf 'def base : Nat := 7\n' > T/Base.lean
  printf 'def spare : Nat := 11\n' > T/Spare.lean
  printf 'import Lean\nimport T.Base\nimport T.Spare\ndef editVal : Nat := base\n' > T/Edit.lean
}
toml() {
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
}
# prepare TARGET... -- MODULE...: builds the targets with the usage cutoff on, projects the modules' records, and
# analyzes T.Edit, which drops its import of T.Spare
prepare() {
  local targets=()
  while [ "$1" != -- ]; do targets+=("$1"); shift; done
  shift
  test_run build "${targets[@]}"
  test_cmd $FIX chunk chunk.json "$@"
  test_cmd $FIX manifest manifest.json T.Edit "$@"
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_cmd $FIX expect report.json findings 1 'T.Edit remove=T.Spare keep=Lean/*/*,T.Base/T.Base/read'
}
# refused TEXT ARG...: `lake usage-imports verify ARG...` exits 2 and prints TEXT. Its output goes to a file outside
# the workspace, since `verify` reads every file of the workspace
refused() {
  local text=$1 out="../$NAME.verify.out" rc=0
  shift
  echo "\$ lake usage-imports verify $*"
  $LAKE usage-imports verify "$@" > "$out" 2>&1 || rc=$?
  cat "$out"
  if [ "$rc" != 2 ]; then echo "FAILURE: Expected Lake to exit with code 2, not $rc."; exit 1; fi
  grep -F -- "$text" "$out" > /dev/null || { echo "FAILURE: no '$text' in the output."; exit 1; }
}
# slowRunning: a compile of T/Slow.lean runs (the pattern does not match this grep's own command line)
slowRunning() {
  grep -s -l -a -E 'T/Slow\.lea[n]' /proc/[0-9]*/cmdline > /dev/null
}
# rexpect RECORD CHECK...: each CHECK of the JSON file RECORD holds: PATH=VALUE (VALUE a string, true, false or null),
# PATH~TEXT (TEXT in the string), PATH#N (the number N) or PATH>0; PATH's parts are separated by `.`, a number indexing
# an array
rexpect() {
  echo "\$ rexpect $*"
  "$PY" - "$@" <<'EOF' || exit 1
import json, re, sys
r = json.load(open(sys.argv[1]))
bad = 0
for c in sys.argv[2:]:
    path, op, want = re.match(r'([^=~>#]+)([=~>#])(.*)', c).groups()
    v = r
    for k in path.split('.'):
        v = (v[int(k)] if int(k) < len(v) else None) if isinstance(v, list) and k.isdigit() else \
            (v.get(k) if isinstance(v, dict) else None)
    ok = (v is None if want == 'null' else v is (want == 'true') if want in ('true', 'false') else v == want) \
        if op == '=' else \
        (isinstance(v, str) and want in v) if op == '~' else \
        (type(v) is int and v == int(want)) if op == '#' else (type(v) is int and v > 0)
    print(('ok   ' if ok else 'FAILURE: ') + f'{c} (the record has {json.dumps(v)[:300]})')
    bad += not ok
sys.exit(1 if bad else 0)
EOF
}
# rowReason RECORD MODULE TEXT...: the reason of MODULE's row in the record holds each TEXT
rowReason() {
  echo "\$ rowReason $*"
  "$PY" - "$@" <<'EOF' || exit 1
import json, sys
rows = {'.'.join(r['name']): r for r in json.load(open(sys.argv[1]))['rows']}
reason = (rows.get(sys.argv[2]) or {}).get('reason') or ''
bad = [t for t in sys.argv[3:] if t not in reason]
print(f'FAILURE: {sys.argv[2]}: {reason!r} lacks {bad}' if bad else f'ok   {sys.argv[2]}: {reason!r}')
sys.exit(1 if bad else 0)
EOF
}
# variant RECORD OUT EDIT: OUT is RECORD with EDIT, a Python statement on `v`, the record (`ent(name, when, mods)`
# makes a `determinism.differ` entry of a module, `fil(path, when, mods)` one of a file)
variant() {
  "$PY" - "$@" <<'EOF' || exit 1
import json, sys
v = json.load(open(sys.argv[1]))
nm = lambda s: s.split('.')
ent = lambda n, w, ms: {'name': nm(n), 'outputs': ['olean'], 'when': w, 'modules': [nm(m) for m in ms]}
fil = lambda p, w, ms: {'path': p, 'when': w, 'modules': [nm(m) for m in ms]}
exec(sys.argv[3])
json.dump(v, open(sys.argv[2], 'w'))
EOF
}
# applyRefused RECORD TEXT: `apply` refuses RECORD (exit 2) and says TEXT
applyRefused() {
  local out="../$NAME.apply.out" rc=0
  echo "\$ lake usage-imports apply --verification $1"
  $LAKE usage-imports apply --verification "$1" > "$out" 2>&1 || rc=$?
  cat "$out"
  if [ "$rc" != 2 ]; then echo "FAILURE: Expected apply to exit with code 2, not $rc."; exit 1; fi
  grep -F -- "$2" "$out" > /dev/null || { echo "FAILURE: no '$2' in the output."; exit 1; }
}
# mkM IMPORT VAL: T.M imports Lean and T.IMPORT; n counts its compiles under `verify` (the cutoff off), in
# ../$NAME.M.count; it defines valM := VAL (a Lean expression in n)
mkM() {
  "$PY" - "$PWD/../$NAME.M.count" "$1" "$2" <<'EOF'
import sys
cnt, imp, val = sys.argv[1:]
open('T/M.lean', 'w').write(f'''import Lean
import T.{imp}
open Lean Elab Command in
run_cmd do
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    let f : System.FilePath := "{cnt}"
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    n := n + 1
    IO.FS.writeFile f (toString n)
  elabCommand (← `(def valM : Nat := $(quote ({val}))))
''')
EOF
}
# splitLakefile: lakefile.lean whose target `splitter` writes .lake/build/extra.txt, a file no module owns, in each
# build under `verify`: "round1" in its builds 3 and 4 (round 1's), else "base". Round 1 [T.Edit, T.Other] then
# differs in it alone, which names no candidate: the group splits, [T.Edit] in round 2, [T.Other] in round 3
splitLakefile() {
  cat > lakefile.lean <<EOF
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules \`T]
target splitter : Unit := do
  let some m ← findModule? \`T.Base | error "no T.Base"
  (← m.olean.fetch).mapM fun _ => do
    if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
      let f : FilePath := "$PWD/../$NAME.split.count"
      let mut n := 0
      if ← f.pathExists then
        n := (← IO.FS.readFile f).trimAscii.copy.toNat!
      IO.FS.writeFile f (toString (n + 1))
      IO.FS.writeFile ("." / ".lake" / "build" / "extra.txt") (if n + 1 == 3 || n + 1 == 4 then "round1" else "base")
EOF
}
# tamperCase IMPORT KIND: T.Edit and T.Other each drop T.Spare; T.Noisy imports T.IMPORT, logs a message, and is
# changed by the lakefile's target `tamper` right after its build in verify's builds 3 and 4 (round 1's): KIND `log`
# empties the log in its trace (its other outputs the same), KIND `olean` overwrites its `.olean`. Runs verify into
# verify.json and leaves the exit to the case
tamperCase() {
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  printf 'import Lean\nimport T.%s\nopen Lean Elab Command in\nrun_cmd logInfo "noisy"\ndef noisyVal : Nat := 3\n' \
    "$1" > T/Noisy.lean
  local action
  if [ "$2" = log ]; then
    action='match Lean.Json.parse (← IO.FS.readFile m.traceFile) with
          | .ok j => IO.FS.writeFile m.traceFile (j.setObjVal! "log" (Lean.Json.arr #[])).compress
          | .error e => error e'
  else
    action='IO.FS.writeFile m.oleanFile "not an olean"'
  fi
  cat > lakefile.lean <<EOF
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules \`T]
target tamper : Unit := do
  let some m ← findModule? \`T.Noisy | error "no T.Noisy"
  (← m.olean.fetch).mapM fun _ => do
    if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
      let f : FilePath := "$PWD/../$NAME.tamper.count"
      let mut n := 0
      if ← f.pathExists then
        n := (← IO.FS.readFile f).trimAscii.copy.toNat!
      IO.FS.writeFile f (toString (n + 1))
      if n + 1 == 3 || n + 1 == 4 then
        $action
EOF
  test_run build T
  MODS="T.Base T.Edit T.Noisy T.Other T.Spare"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,T.Other $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  rm -f ../$NAME.tamper.count
  echo "\$ lake usage-imports verify --manifest manifest.json --report report.json --out verify.json T"
  $LAKE usage-imports verify --manifest manifest.json --report report.json --out verify.json T || true
}
# soBody: the Lean statements of a run_cmd that set `acc` to a digest of each shared library under .lake/build/lib
soBody() {
  printf '%s\n' "  let mut acc : Array String := #[]
  for e in (← System.FilePath.readDir (System.FilePath.mk \"$PWD/.lake/build/lib\")).qsort (fun a b => a.fileName < b.fileName) do
    if e.path.extension == some \"so\" then
      let b ← IO.FS.readBinFile e.path
      acc := acc.push s!\"{e.fileName}:{b.size}:{b.foldl (fun (h : Nat) x => (h * 31 + x.toNat) % 1000000007) 7}\""
}
# soLibs: lib T has `precompileModules`, its root T imports T.Edit and T.Y (T.Y imports T.Base); lib V is not
# precompiled. Lake puts T's whole shared library in the trace of each module that imports a module of T
# (`Module.fetchImportLibs`), so it compiles such a module again whenever an edit of a module of T relinks it, whether
# or not the module imports the edited one
soLibs() {
  base
  printf 'import T.Base\ndef yVal : Nat := base\n' > T/Y.lean
  printf 'import T.Edit\nimport T.Y\n' > T.lean
  mkdir -p V
  printf 'name = "p"\ndefaultTargets = ["T", "V"]\n[[lean_lib]]\nname = "T"\nprecompileModules = true\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "V"\nglobs = ["V.+"]\n' >> lakefile.toml
}
# soCase MODE: soLibs, and V.Z imports T.Y alone (outside T.Edit's cone) and logs from a run_cmd, as MODE says: `log`
# a digest of each shared library (soBody), `src` the import lines of T/Edit.lean, `warn` the digest as a warning, or
# `noise` the number of its compiles under `verify` (its count in ../$NAME.Z.count), which is not the same from one
# compile to the next. T.Edit drops T.Spare. Runs verify into verify.json and leaves the exit to the case
soCase() {
  soLibs
  local body lg=logInfo
  case $1 in
    src) body="  let s ← IO.FS.readFile (System.FilePath.mk \"$PWD/T/Edit.lean\")
  let msg := s!\"Edit imports {(s.splitOn \"\\n\").filter (·.startsWith \"import\")}\"" ;;
    noise) body="  let f := System.FilePath.mk \"$PWD/../$NAME.Z.count\"
  let mut n := 0
  if (← IO.getEnv \"LAKE_USAGE_CUTOFF\") == some \"false\" then
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    IO.FS.writeFile f (toString (n + 1))
  let msg := s!\"compile {n + 1}\"" ;;
    *) body="$(soBody)
  let msg := s!\"so {acc}\"" ;;
  esac
  [ "$1" = warn ] && lg=logWarning
  printf 'import Lean\nimport T.Y\nopen Lean Elab Command in\nrun_cmd do\n%s\n  %s msg\ndef zVal : Nat := 1\n' \
    "$body" "$lg" > V/Z.lean
  test_run build T V
  MODS="T T.Base T.Edit T.Spare T.Y V.Z"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  rm -f ../$NAME.Z.count
  echo "\$ lake usage-imports verify --manifest manifest.json --report report.json --out verify.json T V"
  $LAKE usage-imports verify --manifest manifest.json --report report.json --out verify.json T V || true
}
# rv7Z MODE: V/Z.lean, which imports T.Y alone (outside T.Edit's cone) and logs, from its count of compiles under
# `verify` (n) and a digest of each shared library (acc): MODE `noise-edit` one message "compile n so acc" (noise and
# the edit's change in one output), `noise-edit2` the two in two messages, `coincide` "so acc" and, in its 3rd
# compile, also "slow"
rv7Z() {
  "$PY" - "$PWD" "$NAME" "$1" "$(soBody)" <<'EOF'
import sys
pwd, name, mode, so = sys.argv[1:]
count = f'''  let f := System.FilePath.mk "{pwd}/../{name}.Z.count"
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    n := n + 1
    IO.FS.writeFile f (toString n)
'''
body = {
  'noise-edit': '  logInfo s!"compile {n} so {acc}"\n',
  'noise-edit2': '  logInfo s!"compile {n}"\n  logInfo s!"so {acc}"\n',
  'coincide': '  logInfo s!"so {acc}"\n  if n == 3 then logInfo "slow"\n',
}[mode]
open('V/Z.lean', 'w').write('import Lean\nimport T.Y\nopen Lean Elab Command in\nrun_cmd do\n' + count + so + '\n' +
                            body + 'def zVal : Nat := 1\n')
EOF
}
# rv7W MODE: V/W.lean, which imports T.Y and V.Q and defines wVal from its count of compiles under `verify` (n) and a
# digest of each shared library (acc): MODE `orig` "A" in its 1st compile, "B" in its 2nd, then "A" with T's library
# as in its 1st compile, else "B", and "C" from its 6th; `step` n in its 1st and 2nd, then "acc:early" in its 3rd and
# 4th and "acc:late" from its 5th
rv7W() {
  "$PY" - "$PWD" "$NAME" "$1" "$(soBody)" <<'EOF'
import sys
pwd, name, mode, so = sys.argv[1:]
count = f'''  let f := System.FilePath.mk "{pwd}/../{name}.W.count"
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    n := n + 1
    IO.FS.writeFile f (toString n)
'''
val = {
  'orig': f'''  let s0 := System.FilePath.mk "{pwd}/../{name}.W.so0"
  if n == 1 then IO.FS.writeFile s0 (toString acc)
  let first ← if ← s0.pathExists then IO.FS.readFile s0 else pure (toString acc)
  let edited := first != toString acc
  let v := if n ≤ 1 then "A" else if n == 2 then "B" else if edited then (if n ≥ 6 then "C" else "B") else "A"
''',
  'step': '  let v := if n == 1 || n == 2 then toString n else s!"{acc}:{if n ≥ 5 then "late" else "early"}"\n',
}[mode]
tail = '  elabCommand (← `(def $(mkIdent `wVal) : String := $(quote v)))\n'
open('V/W.lean', 'w').write('import Lean\nimport T.Y\nimport V.Q\nopen Lean Elab Command in\nrun_cmd do\n' + count + so +
                            '\n' + val + tail)
EOF
}
# rv7WCase MODE: soLibs, V.Q, rv7W MODE; T.Edit drops T.Spare and V.W drops V.Q (V.W in the run's cone: every build
# compiles it). Runs verify into verify.json and leaves the exit to the case
rv7WCase() {
  soLibs
  printf 'def q : Nat := 5\n' > V/Q.lean
  rv7W "$1"
  test_run build T V
  MODS="T T.Base T.Edit T.Spare T.Y V.Q V.W"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,V.W $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only || true
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
want = {('T', 'Edit'): [['T', 'Spare']], ('V', 'W'): [['V', 'Q']]}
for x in r['modules']:
    x['remove'] = want.get(tuple(x['name']), [])
    x['replace'] = None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  rm -f ../$NAME.W.count ../$NAME.W.so0
  echo "\$ lake usage-imports verify --manifest manifest.json --report report.json --out verify.json T V"
  $LAKE usage-imports verify --manifest manifest.json --report report.json --out verify.json T V || true
}

# graph FILE MOD:IMPORT,IMPORT... ...: FILE is a `lean-closure-graph/2` graph (the CI inventory's form) of the modules
# given, each with its direct imports
graph() {
  local out=$1
  shift
  "$PY" - "$out" "$@" <<'EOF'
import json, sys
mods = {}
for a in sys.argv[2:]:
    m, imps = a.split(':', 1)
    mods[m] = [i for i in imps.split(',') if i]
json.dump({'schema': 'lean-closure-graph/2', 'modules': mods}, open(sys.argv[1], 'w'))
EOF
}
# rootsTop: the workspace of the roots cases: the root T.Top imports T.Edit, and U.Ci, in the library U, imports it too;
# the cases vary the roots file and the graph, not the workspace
rootsTop() {
  base
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/Top.lean
  mkdir -p U
  printf 'import T.Edit\ndef ciVal : Nat := editVal\n' > U/Ci.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "U"\nglobs = ["U.+"]\n' >> lakefile.toml
  prepare T U -- T.Base T.Edit T.Spare T.Top U.Ci
  printf '+T.Top\n' > ../$NAME.roots
}
# noisyAt MODULE IMPORT FROM [once]: T.MODULE imports T.IMPORT and logs a message that changes from its FROM-th compile
# under `verify` (the cutoff off), or, with `once`, in its FROM-th compile alone. Its count of compiles is
# ../$NAME.MODULE.count
noisyAt() {
  local cmp='≥'
  [ "${4:-}" = once ] && cmp='=='
  cat > T/$1.lean <<EOF
import Lean
import T.$2
open Lean Elab Command in
run_cmd do
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    let f : System.FilePath := "$PWD/../$NAME.$1.count"
    let mut n := 0
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    IO.FS.writeFile f (toString (n + 1))
    logInfo m!"{if n + 1 $cmp $3 then "the restored build" else "every build before it"}"
def val$1 : Nat := 0
EOF
}
# noisyLog: T.Noisy imports T.Edit and its log differs in its fifth compile under `verify` alone, the restored build's:
# the baseline, its repeat and round 1's two builds agree, the restored build differs in T.Noisy's log alone, and later
# builds, which compile T.Noisy again (it is in the run's cone), agree with the baseline again
noisyLog() {
  noisyAt Noisy Edit 5 once
}
# restoredPrepare MODULE...: the workspace of the restored-build cases: T.Other also drops its unread import of T.Spare;
# the workspace (T.Base, T.Edit, T.Other, T.Spare and MODULE...) is built, T.Edit and T.Other (and ANALYZED, a comma
# list) are analyzed, and the counts of compiles are set back to 0 for `verify`
restoredPrepare() {
  toml
  test_run build T
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Other T.Spare "$@"
  test_cmd $FIX manifest manifest.json T.Edit,T.Other${ANALYZED:+,$ANALYZED} T.Base T.Edit T.Other T.Spare "$@"
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  rm -f ../$NAME.count ../$NAME.*.count
}
# restoredTrace MODE: T.Late imports T.Edit, and its fifth compile under `verify`, the restored build's, deletes T.Base's
# trace (MODE `missing`) or writes it with bytes that are not JSON (`malformed`); T.Base itself is not rebuilt. The
# trace's digest is then not of a message log, so its difference is not one of the messages alone: the run is refused
# (an error), and no proposal is made invalid in its place
restoredTrace() {
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  cat > T/Late.lean <<EOF
import T.Edit
open Lean Elab Command in
run_cmd do
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    let f : System.FilePath := "$PWD/../$NAME.count"
    let mut n := 0
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    IO.FS.writeFile f (toString (n + 1))
    let t : System.FilePath := "$PWD/.lake/build/lib/lean/T/Base.trace"
    if n + 1 ≥ 5 && (← t.pathExists) then
      if "$1" == "missing" then IO.FS.removeFile t else IO.FS.writeFile t "not json"
def lateVal : Nat := editVal
EOF
  restoredPrepare T.Late
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  rexpect verify.json 'errors.0.reason~does not repeat after the rounds: 1 modules' \
    'determinism.differ.0.name.1=Base' 'determinism.differ.0.outputs.0=trace'
  test_status 2 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
}
# sealed LOG RECORD STATUS: RECORD has STATUS and names LOG by its SHA-256 and its count of lines, LOG ends with its end
# line for STATUS, and every line of LOG is one of verify's
sealed() {
  echo "\$ sealed $*"
  "$PY" - "$@" <<'EOF' || exit 1
import hashlib, json, sys
log, rec, status = sys.argv[1:4]
data = open(log, 'rb').read()
lines = data.decode().splitlines()
r = json.load(open(rec))
seal = (r.get('run') or {}).get('log') or {}
checks = [
    (r.get('status') == status, f"the record's status is {r.get('status')!r}"),
    (seal.get('sha256') == hashlib.sha256(data).hexdigest(), f"the record names the log by {seal}"),
    (seal.get('lines') == len(lines), f"the record counts {seal.get('lines')} lines, the log has {len(lines)}"),
    (bool(lines) and lines[-1].startswith(f'usage-imports verify: end: {status} '), f"the log ends {lines[-1:]}"),
    (all(l.startswith('usage-imports verify: ') for l in lines), "a line of the log is not verify's"),
]
for ok, what in checks:
    print(('ok   ' if ok else 'FAILURE: ') + what)
sys.exit(0 if all(ok for ok, _ in checks) else 1)
EOF
}

case "$NAME" in

# Case 01: an executable's root, which no library lists, counts T.Edit's imported modules into its program. `verify`
# names only T, and must build the executable all the same, and see Main's outputs or its binary change
executable)
  base
  cat > Main.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
def main : IO Unit := IO.println observed
EOF
  toml
  printf '[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  prepare T app -- Main T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  ;;

# Case 02: T.Hidden, which the library's globs leave out and its root T imports, counts T.Edit's imported modules.
# `verify` must build and compare it all the same
glob-excluded)
  base
  printf 'import T.Edit\n' > T.lean
  cat > T/Hidden.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def observed : Nat := $(quote n)))
EOF
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T", "T.Edit", "T.Base", "T.Spare"]\n' \
    > lakefile.toml
  prepare T +T.Hidden -- T T.Base T.Edit T.Hidden T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Hidden differ' verify.json
  ;;

# Case 23: as case 02, with T.Hidden reached only through T's import and left out of the manifest
omitted-root-import)
  base
  printf 'import T.Hidden\n' > T.lean
  cat > T/Hidden.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
EOF
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T", "T.Edit", "T.Base", "T.Spare"]\n' \
    > lakefile.toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Hidden differ' verify.json
  ;;

# Case 12: T.Consumer needs T.Spare in its closure, and `verify` is asked to build T.Edit alone: it must build every
# importer of the edited module all the same
unbuilt-consumer)
  base
  cat > T/Consumer.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  unless (← getEnv).allImportedModuleNames.contains `T.Spare do
    throwError "Spare disappeared"
EOF
  toml
  prepare T -- T.Base T.Consumer T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json +T.Edit
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Consumer differ' verify.json
  ;;

# Case 03: a custom target copies T.Edit's source into the build directory. `verify` must build the workspace's custom
# targets and compare what they write
custom-target)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
input_file src where
  path := "T/Edit.lean"
target copied (pkg) : FilePath := do
  withCurrPackage pkg do
    let file := pkg.buildDir / "witness.txt"
    buildFileAfterDep file (← src.fetch) (text := true) fun src => do
      createParentDirs file
      IO.FS.writeFile file (← IO.FS.readFile src)
EOF
  prepare T copied -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'witness.txt' verify.json
  ;;

# Case 04: a module facet copies T.Edit's source into the build directory. `verify` must build the workspace's custom
# module facets of the modules it rebuilds
module-facet)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
module_facet copied mod : FilePath := do
  let source ← inputTextFile mod.leanFile
  let file := mod.pkg.buildDir / "witness.txt"
  buildFileAfterDep file source (text := true) fun src => do
    createParentDirs file
    IO.FS.writeFile file (← IO.FS.readFile src)
EOF
  prepare T +T.Edit:copied -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'witness.txt' verify.json
  ;;

# Case 05: T.Edit's compile logs whether its header imports T.Spare, outside the header. `verify` must compare each
# compile's messages
diagnostics)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  logInfo m!"headerHasSpare={(← getEnv).imports.any (·.module == `T.Spare)}"
EOF
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Edit differ (log)' verify.json
  ;;

# Case 06: T.Edit's compile writes a file into the workspace. `verify` must compare the files a build writes
file-output)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  IO.FS.writeFile "witness.txt" (toString ((← getEnv).imports.any (·.module == `T.Spare)))
EOF
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'witness.txt' verify.json
  ;;

# Cases 07 and 08: T.Edit needs T.Spare only where a variable or a file says so. A boundary: `verify` certifies the
# build in its environment, and records the variables and the untracked inputs it ran with
environment)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  if (← IO.getEnv "STRICT_IMPORTS") == some "1" || (← (System.FilePath.mk "strict.flag").pathExists) then
    unless (← getEnv).imports.any (·.module == `T.Spare) do
      throwError "strict machine requires Spare"
EOF
  toml
  prepare T -- T.Base T.Edit T.Spare
  printf 'notes\n' > notes.txt
  export USAGE_IMPORTS_PROBE=on
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  unset USAGE_IMPORTS_PROBE
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd $FIX vrecord verify.json USAGE_IMPORTS_PROBE on notes.txt
  ;;

# Case 09: T.Consumer, which imports T.Edit, defines a random number. Its outputs differ between two builds of the same
# sources, so `verify` can certify no proposal whose cone holds it, and says which module
determinism)
  base
  cat > T/Consumer.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n ← IO.rand 0 1000000
  elabCommand (← `(def observed : Nat := $(quote n)))
EOF
  toml
  prepare T -- T.Base T.Consumer T.Edit T.Spare
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid'
  test_cmd grep -F 'T.Consumer' verify.json
  ;;

# Case 10: `verify` certifies the exact edit it built, blank import lines, and carries it; `apply` writes that edit
# and nothing else: a source that is not the one `verify` edited is refused
patch)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd_fails $FIX vapplied verify.json
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  test_cmd grep -Fx 'import T.Base' T/Edit.lean
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  test_cmd test "$(wc -l < T/Edit.lean)" = 4
  # applied twice: the source is no longer the one `verify` edited
  test_status 2 usage-imports apply --verification verify.json
  # another form of the same cut, its line deleted: refused
  printf 'import Lean\nimport T.Base\ndef editVal : Nat := base\n' > T/Edit.lean
  test_status 2 usage-imports apply --verification verify.json
  test_cmd test "$(wc -l < T/Edit.lean)" = 3
  ;;

# Case 32 (usage-imports-verify-r18-probes.json): two patches verified together, the second file read-only. `apply`
# writes nothing, names the file, and leaves no temporary file; once the file is writable it applies both
apply-readonly)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  toml
  test_run build T
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Other T.Spare
  test_cmd $FIX manifest manifest.json T.Edit,T.Other T.Base T.Edit T.Other T.Spare
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' 'T.Other remove=verified' determinism=ok
  sha256sum T/*.lean > before.sum
  ls -a T > before.ls
  chmod a-w T/Other.lean
  test_status_out 2 'T/Other.lean' usage-imports apply --verification verify.json
  chmod u+w T/Other.lean
  test_cmd sha256sum -c before.sum
  ls -a T > after.ls
  test_cmd cmp before.ls after.ls
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  ;;

# Case 41 (usage-imports-verify-r18-breadth.json): T.Edit reads mode.txt, a recorded input. `apply` after mode.txt
# changed writes nothing and names it
apply-input)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  let mode ← IO.FS.readFile "mode.txt"
  if mode == "strict" then
    unless (← getEnv).imports.any (·.module == `T.Spare) do
      throwError "changed recorded input requires Spare"
EOF
  printf relaxed > mode.txt
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  printf strict > mode.txt
  test_status_out 2 'mode.txt' usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  printf relaxed > mode.txt
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  ;;

# Case 74 (usage-imports-verify-r19-mechanisms.json): a file of the workspace has the name `apply` used for its
# temporary file. `apply` must leave it as it is and write the patch
apply-temp-name)
  base
  toml
  printf 'unrelated data\n' > T/.Edit.lean.usage-imports-apply
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  test_cmd grep -Fx 'unrelated data' T/.Edit.lean.usage-imports-apply
  ;;

# Case 75: that name is a symbolic link to a file outside the workspace. `apply` must not write through it
apply-temp-symlink)
  base
  toml
  printf 'outside data\n' > ../apply-temp-symlink.outside
  ln -s "$(cd .. && pwd)/apply-temp-symlink.outside" T/.Edit.lean.usage-imports-apply
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  test_cmd grep -Fx 'outside data' ../apply-temp-symlink.outside
  test_cmd test -L T/.Edit.lean.usage-imports-apply
  ;;

# Case 76: T/Edit.lean has mode 600. `apply` must keep its mode
apply-mode)
  base
  toml
  chmod 600 T/Edit.lean
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  test_cmd test "$(stat -c %a T/Edit.lean)" = 600
  ;;

# `--scope T`: T.Other is imported by U.Out, of the library U, outside the scope, so its proposal is `unverified`, and
# the reason names U.Out and the count (the module U.Out and the library U); T.Edit, every dependent of which is in
# the scope, is verified
scope-importer)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  mkdir -p U
  printf 'import T.Other\ndef outVal : Nat := otherVal\n' > U/Out.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "U"\nglobs = ["U.+"]\n' >> lakefile.toml
  test_run build T U
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Other T.Spare U.Out
  test_cmd $FIX manifest manifest.json T.Edit,T.Other T.Base T.Edit T.Other T.Spare U.Out
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=verified' 'T.Other remove=unverified' determinism=ok
  test_cmd grep -F 'the module U.Out, outside the scope, depends on it (2 dependents outside the scope)' verify.json
  test_cmd grep -F '"specs":["T"]' verify.json
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# A custom target fed by T.Edit, in the scope (`--scope T`), is outside it: Lake cannot see what a custom target's build
# reads, so T.Edit's proposal is `unverified`, the target named
scope-target-outside)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target stamp pkg : Unit := do
  let some m ← findModule? `T.Edit | error "no T.Edit"
  (← m.olean.fetch).mapM fun _ => do
    IO.FS.createDirAll pkg.buildDir
    IO.FS.writeFile (pkg.buildDir / "stamp.txt") "built"
EOF
  prepare T stamp -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=unverified' determinism=ok
  test_cmd grep -F 'the target p/stamp, outside the scope, depends on it (1 dependents outside the scope)' verify.json
  ;;

# The trace: `verify` builds each custom target outside the scope once with `LAKE_FETCH_TRACE`, which records every
# module whose outputs it fetches. `notes` reads a text file and T.Base's `.olean`, not T.Edit's: it is no dependent
# of T.Edit, whose proposal is verified; the record lists the trace
scope-trace-clear)
  base
  printf 'notes\n' > notes.txt
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target notes pkg : Unit := do
  let some m ← findModule? `T.Base | error "no T.Base"
  (← m.olean.fetch).mapM fun _ => do
    let text ← IO.FS.readFile (pkg.dir / "notes.txt")
    IO.FS.createDirAll pkg.buildDir
    IO.FS.writeFile (pkg.buildDir / "notes.out") text
EOF
  prepare T notes -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd grep -F '"spec":"@p/notes"' verify.json
  ;;

# `--coverage`: no build; one row per library of the root package taken as the scope. U.Out (library U) imports
# T.Other, and the library H holds T.Edit. Under the rule, with the scope @/T, U.Out and U block T.Other and H blocks
# T.Edit; with a library counted only through a module of it that imports the edited one, T.Edit is verifiable
coverage)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  mkdir -p U
  printf 'import T.Other\ndef outVal : Nat := otherVal\n' > U/Out.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "U"\nglobs = ["U.+"]\n[[lean_lib]]\nname = "H"\nroots = ["T.Edit"]\n' >> lakefile.toml
  test_run build T U H
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Other T.Spare U.Out
  test_cmd $FIX manifest manifest.json T.Edit,T.Other T.Base T.Edit T.Other T.Spare U.Out
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  find .lake -type f -print0 | sort -z | xargs -0 sha256sum > ../coverage.before
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --coverage ../coverage.json
  find .lake -type f -print0 | sort -z | xargs -0 sha256sum > ../coverage.after
  test_cmd cmp ../coverage.before ../coverage.after
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  test_cmd python3 - ../coverage.json <<'EOF'
import json, sys
c = json.load(open(sys.argv[1]))
rows = {tuple(r['scope']): r for r in c['rows']}
assert c['edited'] == 2, c
want = {
  ('@/T',): dict(modules=4, inside=2, blocked={'module': 1, 'lean_lib': 2, 'lean_exe': 0}, verifiable=0,
                 verifiableIfLibByImportOnly=1),
  ('@/U',): dict(modules=4, inside=1, blocked={'module': 0, 'lean_lib': 1, 'lean_exe': 0}, verifiable=0,
                 verifiableIfLibByImportOnly=1),
  ('@/H',): dict(modules=3, inside=1, blocked={'module': 0, 'lean_lib': 1, 'lean_exe': 0}, verifiable=0,
                 verifiableIfLibByImportOnly=1),
}
for k, w in want.items():
    r = rows[k]
    for f, v in w.items():
        assert r[f] == v, (k, f, r[f], v)
    print('ok', k, r)
EOF
  ;;

# A path dependency declares an executable whose root has no source (as F0's dependencies do: `no source of [test]`).
# No build of the root package builds it, so `verify` leaves it out of its graph, with and without `--scope`
dep-exe-missing)
  base
  mkdir -p dep/D
  printf 'def dval : Nat := 1\n' > dep/D/Lib.lean
  printf 'name = "dep"\n[[lean_lib]]\nname = "D"\nglobs = ["D.+"]\n[[lean_exe]]\nname = "test"\nroot = "test"\n' \
    > dep/lakefile.toml
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[require]]\nname = "dep"\npath = "dep"\n' >> lakefile.toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out scoped.json --scope T
  test_cmd $FIX vexpect scoped.json verified 'T.Edit remove=verified' determinism=ok
  ;;

# A custom target outside the scope fetches T.«altr-juart» and T.«2nd», whose components need escapes (machcsl has
# Firmware.…altr-juart…). Both are edited: the trace must name them exactly, so the target is a dependent of each and
# both proposals are `unverified`
scope-trace-escaped)
  base
  printf 'import Lean\nimport T.Base\nimport T.Spare\ndef hyph : Nat := base\n' > T/altr-juart.lean
  printf 'import Lean\nimport T.Base\nimport T.Spare\ndef second : Nat := base\n' > T/2nd.lean
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target stamp pkg : Unit := do
  let some a ← findModule? `T.«altr-juart» | error "no T.altr-juart"
  let some b ← findModule? `T.«2nd» | error "no T.2nd"
  let ja ← a.olean.fetch
  let jb ← b.olean.fetch
  (ja.mix jb).mapM fun _ => do
    IO.FS.createDirAll pkg.buildDir
    IO.FS.writeFile (pkg.buildDir / "stamp.txt") "built"
EOF
  test_run build T stamp
  MODS="T.2nd T.Base T.Edit T.Spare T.altr-juart"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.altr-juart,T.2nd $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T
  test_cmd $FIX vexpect verify.json unverified 'T.altr-juart remove=unverified' 'T.2nd remove=unverified' \
    determinism=ok
  test_cmd grep -F 'the target p/stamp, outside the scope, depends on it (1 dependents outside the scope)' verify.json
  test_cmd grep -F '"first":{"kind":"target","package":["p"],"target":["stamp"]}' verify.json
  test_cmd grep -F '"name":["T","altr-juart"]' verify.json
  test_cmd grep -F '"name":["T","2nd"]' verify.json
  ;;

# A custom target outside the scope whose build fails cannot be traced: it stays a dependent of every edited module,
# so T.Edit's proposal is `unverified`, the failed trace in its reason
scope-trace-failed)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target bad : Unit := do
  error "this target always fails"
EOF
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=unverified' determinism=ok
  test_cmd grep -F 'the target p/bad (untraced: its build failed), outside the scope, depends on it' verify.json
  ;;

# An executable whose root imports T.Edit is outside the scope `T`: T.Edit's proposal is `unverified`, the root module
# and the executable both counted
scope-exe-outside)
  base
  printf 'import T.Edit\ndef main : IO Unit := IO.println editVal\n' > Main.lean
  toml
  printf '[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  prepare T app -- Main T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=unverified' determinism=ok
  test_cmd grep -F 'the module Main, outside the scope, depends on it (2 dependents outside the scope)' verify.json
  test_cmd grep -F '"lean_exe":1' verify.json
  ;;

# The same custom target in the scope (`--scope T --scope @/stamp`): built and compared; it writes the same file with
# and without the edit, so T.Edit's proposal is verified
scope-target-inside)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target stamp pkg : Unit := do
  let some m ← findModule? `T.Edit | error "no T.Edit"
  (← m.olean.fetch).mapM fun _ => do
    IO.FS.createDirAll pkg.buildDir
    IO.FS.writeFile (pkg.buildDir / "stamp.txt") "built"
EOF
  prepare T stamp -- T.Base T.Edit T.Spare
  rm -f .lake/build/stamp.txt
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T \
    --scope @/stamp
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd grep -F '"specs":["T","@/stamp"' verify.json
  test_cmd test -e .lake/build/stamp.txt
  ;;

# The same executable in the scope (`--scope T --scope @/app`): built and compared; its binary links T.Edit's object,
# which the edit changes, so T.Edit's proposal is dropped for the binary
scope-exe-inside)
  base
  printf 'import T.Edit\ndef main : IO Unit := IO.println editVal\n' > Main.lean
  toml
  printf '[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  prepare T app -- Main T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope T \
    --scope @/app
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'bin/app' verify.json
  ;;

# `--max-rounds N` bounds a run. With T.Other planted, its proposal is dropped in round 1 and T.Edit's is verified in
# round 2; with one round, T.Edit's proposal, which no round decided, is `unverified`, never dropped
max-rounds)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  toml
  test_run build T
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Other T.Spare
  test_cmd $FIX manifest manifest.json T.Edit,T.Other T.Base T.Edit T.Other T.Spare
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out full.json --plant T.Other T
  test_cmd $FIX vexpect full.json dropped 'T.Edit remove=verified' 'T.Other remove=dropped' determinism=ok \
    plant=detected
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out capped.json --plant T.Other \
    --max-rounds 1 T
  test_cmd $FIX vexpect capped.json dropped 'T.Edit remove=unverified' 'T.Other remove=dropped' determinism=ok \
    plant=detected
  test_cmd grep -F -- '--max-rounds 1' capped.json
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out zero.json --max-rounds 0 T
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 104: T.Noisy's log differs in the restored build alone (noisyLog). T.Edit's proposal, whose cone holds T.Noisy,
# is `invalid`; T.Other's, whose cone does not, had passed in one round with T.Edit's, so it is built again without it
# (a second pass: round 2 tries T.Other alone, T.Noisy compiled again with the baseline's log), and verifies; the run
# is not refused, and `apply` writes T.Other's patch alone: T.Noisy's difference is outside its cone
restored-log)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  noisyLog
  restoredPrepare T.Noisy
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=verified'
  test_cmd grep -F 'the message log of T.Noisy differs between two builds of the same sources' verify.json
  rexpect verify.json 'errors.0=null' 'determinism.differ.0.when=restored' 'determinism.differ.0.outputs.0=log' \
    'rounds.1.pass#2' 'rounds.1.tried.0.1=Other' 'rounds.1.tried.1=null' 'rounds.1.build#0' 'rounds.2=null'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  test_cmd_fails grep -F 'T.Spare' T/Other.lean
  ;;

# Case 135, the case 104 whose noise stays: T.Noisy's log changes from its fifth compile on, the restored build's. In
# round 2, T.Noisy, compiled again, still differs from the baseline: nothing excepts it (step 7), and it names no
# candidate, so T.Other, a group of one, is dropped; `apply` writes nothing
restored-log-step)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  noisyAt Noisy Edit 5
  restoredPrepare T.Noisy
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=dropped'
  rowReason verify.json T.Other 'round 2' 'the outputs of T.Noisy differ (log)'
  rexpect verify.json 'errors.0=null' 'rounds.1.pass#2' 'rounds.1.tried.0.1=Other' 'rounds.1.differ.0.name.1=Noisy' \
    'rounds.1.dropped.0.1=Other'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# Case 105, the control of case 104: T.Noisy's fifth compile under `verify` changes a definition, so its olean differs
# in the restored build too. The workspace did not come back to the baseline, and the run is refused (an error), so
# `apply` writes nothing, not even T.Other's patch
restored-olean)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  cat > T/Noisy.lean <<EOF
import T.Edit
open Lean Elab Command in
run_cmd do
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    let f : System.FilePath := "$PWD/../$NAME.count"
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    IO.FS.writeFile f (toString (n + 1))
  elabCommand (← \`(def noisyVal : Nat := \$(quote (if n + 1 ≥ 5 then 1 else 0))))
EOF
  restoredPrepare T.Noisy
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  rexpect verify.json 'errors.0.reason~the build without the proposals does not repeat after the rounds: 1 modules'
  test_status 2 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# Case 106: as case 104, and T.Agree, which imports T.Other, reads
# T/Edit.lean and T/Other.lean as it compiles and defines whether they agree on importing T.Spare. The baseline, the
# round that drops both imports and the restored build all agree; T.Other's patch alone does not. When the restored
# build makes T.Edit's proposal invalid, T.Other's is built again without it, its exact set, and dropped for T.Agree's
# outputs: no patch certifies a part of a group that never built without the rest
restored-log-subset)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  noisyLog
  cat > T/Agree.lean <<EOF
import Lean
import T.Other
open Lean Elab Command in
run_cmd do
  let e ← IO.FS.readFile ("$PWD/T/Edit.lean" : System.FilePath)
  let o ← IO.FS.readFile ("$PWD/T/Other.lean" : System.FilePath)
  let same := (e.splitOn "import T.Spare").length == (o.splitOn "import T.Spare").length
  elabCommand (← \`(def agreeVal : Bool := \$(quote same)))
EOF
  restoredPrepare T.Noisy T.Agree
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=dropped'
  test_cmd grep -F 'the outputs of T.Agree differ' verify.json
  rexpect verify.json 'errors.0=null' 'rounds.1.pass#2' 'rounds.1.tried.0.1=Other'
  ;;

# Case 109, a limit on the passes: T.Edit, T.Other, T.Third and T.Fourth each drop T.Spare, and pass together in
# round 1. T.Noisy (importing T.Edit), T.Noisy2 (T.Other) and T.Noisy3 (T.Third) each log another message in the
# restored build of passes 1, 2 and 3 alone (their 5th, 8th and 11th compiles). Each restored build makes one more
# proposal invalid, and the next pass tries the others again (rounds 2 and 3, each passing); at the third, the pass
# limit, T.Fourth, which no build showed to fail and none built without T.Third, is `unverified` (`invalid` is a shown
# failure), its reason naming the pass and the round, and `apply` writes none of the rows
restored-log-limit)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  printf 'import T.Base\nimport T.Spare\ndef thirdVal : Nat := base\n' > T/Third.lean
  printf 'import T.Base\nimport T.Spare\ndef fourthVal : Nat := base\n' > T/Fourth.lean
  noisyAt Noisy Edit 5 once
  noisyAt Noisy2 Other 8 once
  noisyAt Noisy3 Third 11 once
  ANALYZED=T.Third,T.Fourth restoredPrepare T.Noisy T.Noisy2 T.Noisy3 T.Third T.Fourth
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=invalid' \
    'T.Third remove=invalid' 'T.Fourth remove=unverified'
  rowReason verify.json T.Fourth 'not verified as a set: the pass limit (3)' 'the restored build of pass 3' \
    'after round 3' 'made T.Third invalid'
  rexpect verify.json 'errors.0=null' 'rounds.1.pass#2' 'rounds.1.tried.2.1=Fourth' 'rounds.2.pass#3' \
    'rounds.2.tried.0.1=Third' 'rounds.2.tried.1.1=Fourth' 'rounds.2.build#0' 'rounds.3=null' \
    'determinism.differ.1.when=restored 2' 'determinism.differ.2.when=restored 3'
  test_status 0 usage-imports apply --verification verify.json
  for m in Edit Other Third Fourth; do test_cmd grep -Fx 'import T.Spare' T/$m.lean; done
  ;;

# Case 110: T.Mx imports T.Other, and T.Edit imports T.Mx and reads it. T.Mx's log differs between the baseline's two
# builds, so T.Other, whose cone holds it, is `invalid`; from its third compile, round 1's, T.Mx's definition changes
# too. Round 1 edits T.Edit alone, whose cone T.Mx is outside: nothing is excepted (step 7), T.Edit is dropped, never
# verified, and the restored build, whose `.olean` of T.Mx differs, refuses the run
excepted-olean)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  printf 'import Lean\nimport T.Base\nimport T.Spare\nimport T.Mx\ndef editVal : Nat := base + valMx\n' > T/Edit.lean
  cat > T/Mx.lean <<EOF
import Lean
import T.Other
open Lean Elab Command in
run_cmd do
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    let f : System.FilePath := "$PWD/../$NAME.count"
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    IO.FS.writeFile f (toString (n + 1))
  logInfo m!"{if n + 1 == 1 then "first" else "later"}"
  elabCommand (← \`(def \$(mkIdent \`valMx) : Nat := \$(quote (if n + 1 ≥ 3 then 1 else 0))))
EOF
  restoredPrepare T.Mx
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=dropped' 'T.Other remove=invalid'
  rexpect verify.json 'determinism.differ.0.when=baseline' 'determinism.differ.0.outputs.0=log' \
    'rounds.0.excepted=null' 'errors.0.reason~the build without the proposals does not repeat after the rounds'
  rexpect verify.json 'rounds.0.dropped.0.1=Edit' 'rounds.0.dropped.1=null'
  test_status 2 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 111: T.N names the `Foo` instance of the module last
# in its discovery order; T.A imports T.P, T.B imports T.Q then T.P, and T.N imports T.A then T.B, so its name is "Q".
# The report (written as the review's: analyze proposes only T.B's) drops T.P from both, which together keeps "Q",
# while T.A's alone gives "P". T.Noisy (importing T.B) logs another message in the restored build, which makes T.B
# `invalid`; T.A, verified only together with it, is built again alone (pass 2) and dropped for T.N's outputs, so
# `apply` writes nothing
restored-subset-instance)
  mkdir -p T
  printf 'class Foo where\n  name : String\n' > T/Foo.lean
  printf 'import T.Foo\ninstance instP : Foo := ⟨"P"⟩\n' > T/P.lean
  printf 'import T.Foo\ninstance instQ : Foo := ⟨"Q"⟩\n' > T/Q.lean
  printf 'import T.P\ndef aVal : Nat := 1\n' > T/A.lean
  printf 'import T.Q\nimport T.P\ndef bVal : Nat := 2\n' > T/B.lean
  printf 'import T.A\nimport T.B\ndef nName : String := Foo.name\n' > T/N.lean
  noisyAt Noisy B 5
  toml
  test_run build T
  MODS="T.A T.B T.Foo T.N T.Noisy T.P T.Q"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.A,T.B $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
want = {('T', 'A'): [['T', 'P']], ('T', 'B'): [['T', 'P']]}
for x in r['modules']:
    x['remove'] = want.get(tuple(x['name']), [])
    x['replace'] = None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  rm -f ../$NAME.count ../$NAME.*.count
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.A remove=dropped' 'T.B remove=invalid'
  rexpect verify.json 'errors.0=null' 'rounds.0.tried.1.1=B' 'rounds.1.pass#2' 'rounds.1.edited.0.1=A' \
    'rounds.1.edited.1=null' 'rounds.1.dropped.0.1=A' 'rounds.1.differ.0.name.1=N'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.P' T/A.lean
  test_cmd grep -Fx 'import T.P' T/B.lean
  ;;

# Case 112: `--plant T.Edit` with case 104's T.Noisy (its log changes from
# its seventh compile, the restored build's after round 2): the plant drops T.Edit in round 1, T.Other verifies in
# round 2, and the restored build's log of T.Noisy, whose cone T.Edit holds, leaves T.Edit `dropped`: the control saw
# its plant (exit 1), not a false "did not see the declaration planted"
restored-log-plant)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  noisyAt Noisy Edit 7
  restoredPrepare T.Noisy
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --plant T.Edit T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' 'T.Other remove=verified' plant=detected
  rexpect verify.json 'errors.0=null' 'determinism.differ.0.when=restored'
  ;;

# Case 113: `--scope +T.Hidden`, a module no glob reaches (case 101's workspace). The scope's graph is seeded with it
# as `lake build +T.Hidden` finds it, so the scope holds T.Hidden and T.Edit; T.Edit's importer T, outside the scope,
# leaves it `unverified` for that reason
scope-hidden)
  base
  printf 'import T.Edit\n' > T.lean
  cat > T/Hidden.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def observed : Nat := $(quote n)))
EOF
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T", "T.Edit", "T.Base", "T.Spare"]\n' \
    > lakefile.toml
  prepare T +T.Hidden -- T T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json --scope +T.Hidden
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=unverified'
  rexpect verify.json 'scope.modules>0' 'scope.specs.0=+T.Hidden'
  test_cmd grep -F 'outside the scope, depends on it' verify.json
  test_cmd_fails grep -F 'the scope does not hold T.Edit' verify.json
  ;;

# Case 114: the library T is built with its shared library (`defaultFacets`), which Lake links from its modules'
# objects. Dropping T.Edit's unread import changes T.Edit's `.c` (its imports' initializers), so its object, and so the
# library's binary and the files beside it. They are T's modules' as their objects are: not compared in a round that
# edits one of them, and T.Edit verifies
lib-binary)
  base
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf 'defaultFacets = ["leanArts", "shared"]\n' >> lakefile.toml
  prepare T -- T.Base T.Edit T.Spare
  ls .lake/build/lib/lib*T*.so > /dev/null || { echo "FAILURE: T's shared library was not built"; exit 1; }
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified'
  rexpect verify.json 'errors.0=null' 'rounds.0.differ.0=null' 'rounds.0.build#0' 'rounds.1=null'
  ;;

# Case 115: `--roots` with the root T.Top, as CI's run (a run without it also builds each edited module).
# T.Top imports T.Edit, which imports T.Base and T.Spare, the only path to T.Spare; T.Spare imports T.Base and reads
# nothing of it. The report proposes both drops. In round 1, the build exits 0 and T.Spare is not built at all
# (`missing`): T.Edit's dropped import, not T.Spare's, took it out of the build, so T.Edit's proposal is dropped, and
# T.Spare's verifies in round 2
cut-reach)
  base
  printf 'import T.Base\ndef spare : Nat := 11\n' > T/Spare.lean
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/Top.lean
  toml
  test_run build +T.Top
  MODS="T.Base T.Edit T.Spare T.Top"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,T.Spare $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
want = {('T', 'Edit'): [['T', 'Spare']], ('T', 'Spare'): [['T', 'Base']]}
for x in r['modules']:
    x['remove'] = want.get(tuple(x['name']), [])
    x['replace'] = None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  printf '+T.Top\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Top:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:T.Base
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' 'T.Spare remove=verified'
  rowReason verify.json T.Edit 'round 1' 'T.Spare is no longer built' 'an import T.Edit removes'
  rexpect verify.json 'rounds.0.differ.0.name.1=Spare' 'rounds.0.differ.0.outputs.0=missing' \
    'rounds.0.differ.0.blamed.0.1=Edit' 'rounds.0.differ.0.blamed.1=null'
  rexpect verify.json 'errors.0=null' 'rounds.0.split=false' 'rounds.0.dropped.0.1=Edit' 'rounds.0.dropped.1=null' \
    'rounds.1.tried.0.1=Spare' 'rounds.1.build#0' 'rounds.2=null'
  ;;

# Case 120, a removal that leaves its import built takes nothing out of the build: `--roots` with the root T.Top.
# T.Top imports T.R; T.R imports T.Y and T.Z; T.Z imports T.Y; T.Y imports T.D, the only path to it; T.D imports
# T.Base and T.Spare. T.Y drops T.D, T.Z drops T.Y (T.Y stays built through T.R), and T.D drops T.Spare. In round 1,
# T.D is not built: T.Y's removal took it out of the build, and is dropped; T.Z's, whose removed import T.Y is still
# built, is not, and T.Z and T.D verify in round 2
cut-bystander)
  mkdir -p T
  printf 'def base : Nat := 7\n' > T/Base.lean
  printf 'def spare : Nat := 11\n' > T/Spare.lean
  printf 'import T.Base\nimport T.Spare\ndef d : Nat := base\n' > T/D.lean
  printf 'import T.D\ndef y : Nat := 2\n' > T/Y.lean
  printf 'import T.Y\ndef z : Nat := 3\n' > T/Z.lean
  printf 'import T.Y\nimport T.Z\ndef r : Nat := y + z\n' > T/R.lean
  printf 'import T.R\ndef topVal : Nat := r\n' > T/Top.lean
  toml
  test_run build +T.Top
  MODS="T.Base T.D T.R T.Spare T.Top T.Y T.Z"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.D,T.Y,T.Z $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only || true
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
want = {('T', 'D'): [['T', 'Spare']], ('T', 'Y'): [['T', 'D']], ('T', 'Z'): [['T', 'Y']]}
for x in r['modules']:
    x['remove'] = want.get(tuple(x['name']), [])
    x['replace'] = None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  printf '+T.Top\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Top:T.R T.R:T.Y,T.Z T.Z:T.Y T.Y:T.D T.D:T.Base,T.Spare T.Base: T.Spare:
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json dropped 'T.Y remove=dropped' 'T.Z remove=verified' 'T.D remove=verified'
  rowReason verify.json T.Y 'round 1' 'T.D is no longer built' 'an import T.Y removes'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.D' T/Y.lean
  test_cmd_fails grep -F 'T.Y' T/Z.lean
  test_cmd_fails grep -F 'T.Spare' T/D.lean
  ;;

# Case 116, a round's repeat shows an output a verified proposal compared not to repeat: T.Edit and T.Other each drop
# T.Spare; T.M imports T.Edit (in T.Edit's cone, not T.Other's). A file no module owns differs in round 1 alone
# (splitLakefile), so round 1 splits; round 2 verifies [T.Edit]; round 3 tries [T.Other] on it. T.M's `.olean` differs
# between round 3's two builds (its 8th compile) and in pass 2's round 4 (its 9th). Round 3's repeat makes T.Edit, whose
# cone holds T.M, `invalid` (it was verified), which ends the pass; pass 2 tries [T.Other] again (round 4), whose two
# builds differ outside every cone that is not decided yet, so it is `invalid` too; `apply` writes nothing
round-repeat-verified)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  mkM Edit 'if n == 8 || n == 9 then 1 else 0'
  splitLakefile
  test_run build T
  MODS="T.Base T.Edit T.M T.Other T.Spare"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,T.Other $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  rm -f ../$NAME.M.count ../$NAME.split.count
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=invalid'
  rowReason verify.json T.Edit 'round 3' 'T.M' 'between two builds of the same sources'
  rexpect verify.json 'errors.0=null' 'rounds.0.split=true' 'rounds.1.tried.0.1=Edit' 'rounds.1.build#0' \
    'rounds.2.tried.0.1=Other' 'rounds.2.invalid.0.1=Edit' 'rounds.3.pass#2' 'rounds.3.tried.0.1=Other' \
    'determinism.differ.0.when=round 3' 'determinism.differ.0.name.1=M' 'determinism.differ.0.modules.0.1=M'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# Case 119, a round's repeat shows an output that a proposal still queued would compare: T.Edit, T.Other and T.Third
# each drop T.Spare; T.M imports T.Other (in T.Other's cone alone). Round 1 splits (splitLakefile) into [T.Edit] and
# [T.Other, T.Third]; round 2 tries [T.Edit], and T.M's `.olean` differs between its two builds (its 6th compile).
# T.Other, whose cone holds T.M, is `invalid` though no source of it was edited in that round, and leaves the queue;
# T.Edit, which nothing names, is tried again and verifies, and so does T.Third; `apply` writes their patches
round-repeat-queued)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  printf 'import T.Base\nimport T.Spare\ndef thirdVal : Nat := base\n' > T/Third.lean
  mkM Other 'if n == 6 then 1 else 0'
  splitLakefile
  test_run build T
  MODS="T.Base T.Edit T.M T.Other T.Spare T.Third"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,T.Other,T.Third $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  rm -f ../$NAME.M.count ../$NAME.split.count
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --log ../$NAME.vlog T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=verified' 'T.Other remove=invalid' \
    'T.Third remove=verified'
  rowReason verify.json T.Other 'round 2' 'T.M' 'between two builds of the same sources'
  rexpect verify.json 'errors.0=null' 'rounds.1.tried.0.1=Edit' 'rounds.1.invalid.0.1=Other' 'rounds.1.invalid.1=null' \
    'rounds.2.tried.0.1=Edit' 'determinism.differ.0.when=round 2' 'determinism.differ.0.name.1=M'
  # Each round's brief record is in the log as soon as the round ends: round 2's names T.M and what it made invalid
  # (the record's keys in their order)
  test_cmd grep -F 'round 2 record: ' ../$NAME.vlog
  test_cmd grep -E '^usage-imports verify: round 2 record: .*"invalidFirst":\[\["T","Other"\]\]' ../$NAME.vlog
  test_cmd grep -E \
    '^usage-imports verify: round 2 record: .*"nondeterministic":1,"nondeterministicFirst":\[\{"name":\["T","M"\]' \
    ../$NAME.vlog
  test_cmd grep -E '^usage-imports verify: round 1 record: .*"split":true' ../$NAME.vlog
  test_status 0 usage-imports apply --verification verify.json
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  test_cmd_fails grep -F 'T.Spare' T/Third.lean
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# Case 121, a replacement that only the fallback names: T.Edit's plain removal drops T.Spare, and its replacement drops
# T.Spare2 on top of it; T.Other's removal drops T.Base, which it reads, so round 1's build fails and drops it; round 2
# verifies T.Edit's plain removal. T.M imports T.Other, and its `.olean` differs between the replacement round's two
# builds (its 6th compile; it is not compiled while T.Other fails). No proposal not yet decided holds T.M, so the
# round's group, T.Edit's replacement, is `invalid`, and that alone: T.Edit's plain removal stays verified, and `apply`
# writes it
replace-fallback)
  mkdir -p T
  printf 'def base : Nat := 7\n' > T/Base.lean
  printf 'def spare : Nat := 11\n' > T/Spare.lean
  printf 'def spare2 : Nat := 13\n' > T/Spare2.lean
  printf 'import T.Base\nimport T.Spare\nimport T.Spare2\ndef editVal : Nat := base\n' > T/Edit.lean
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  mkM Other 'if n == 6 then 1 else 0'
  toml
  test_run build T
  MODS="T.Base T.Edit T.M T.Other T.Spare T.Spare2"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,T.Other $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only || true
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
for x in r['modules']:
    n = tuple(x['name'])
    x['remove'] = [['T', 'Spare']] if n == ('T', 'Edit') else [['T', 'Base']] if n == ('T', 'Other') else []
    x['replace'] = {'remove': [['T', 'Spare2']], 'add': []} if n == ('T', 'Edit') else None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  rm -f ../$NAME.M.count
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=verified replace=invalid' 'T.Other remove=dropped'
  rowReason verify.json T.Edit 'its two builds differ outside'
  rexpect verify.json 'errors.0=null' 'rounds.2.kind=replacements' 'rounds.2.invalid.0.1=Edit' 'rounds.3=null'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd_fails grep -Fx 'import T.Spare' T/Edit.lean
  test_cmd grep -Fx 'import T.Spare2' T/Edit.lean
  ;;

# Case 122, a module outside the round's cone whose message log alone differs from the baseline, by no edit:
# T.Noisy imports T.Base alone, and the lakefile's target `tamper` empties its log in round 1's builds (later builds
# replay it). A difference is not excepted for not being the edit's unless a build of the original sources gave the
# round's value (step 7): it is blamed on no candidate, so the group splits, and each proposal alone is dropped
log-outside)
  tamperCase Base log
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' 'T.Other remove=dropped'
  rexpect verify.json 'errors.0=null' 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Noisy' \
    'rounds.0.differ.0.outputs.0=log' 'rounds.0.split=true' 'determinism.differ.0.when=restored' \
    'determinism.differ.0.name.1=Noisy'
  ;;

# Case 123, the control of case 122 inside a cone: T.Noisy imports T.Edit, so round 1's edit reaches it, and its other
# log is blamed on T.Edit, which is dropped; T.Other verifies in round 2
log-inside)
  tamperCase Edit log
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' 'T.Other remove=verified'
  rexpect verify.json 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Noisy' 'rounds.0.differ.0.outputs.0=log' \
    'rounds.0.differ.0.blamed.0.1=Edit' 'rounds.0.dropped.0.1=Edit'
  ;;

# Case 124, the control of case 122 for another kind: T.Noisy imports T.Base alone, and round 1's builds leave its
# `.olean` overwritten. A difference outside the cone other than the log is not excepted: no candidate is named, and
# the group is split
olean-outside)
  tamperCase Base olean
  rexpect verify.json 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Noisy' 'rounds.0.differ.0.outputs.0=olean' \
    'rounds.0.differ.0.blamed.0=null' 'rounds.0.split=true'
  ;;

# Case 125, an edit that changes the log of a module outside its import cone: soCase `log`. T.Edit's drop relinks T's
# shared library, so Lake compiles V.Z again in round 1, and V.Z's log (the library's digest) changes with the edit.
# Compiled again on the round's sources, V.Z gives the same log: the difference is the edit's, not noise. It is not
# excepted; no candidate's cone holds V.Z, so the group of one is dropped, and `apply` writes nothing
so-log)
  soCase log
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped'
  rexpect verify.json 'errors.0=null' 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Z' \
    'rounds.0.differ.0.outputs.0=log' 'rounds.0.dropped.0.1=Edit' 'determinism.differ.0=null'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;
# Case 126, as case 125 with V.Z's log the import lines of T/Edit.lean, read as it compiles
so-src)
  soCase src
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped'
  rexpect verify.json 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Z' 'rounds.0.dropped.0.1=Edit'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;
# Case 127, as case 125 with the digest logged as a warning
so-warn)
  soCase warn
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped'
  rexpect verify.json 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Z' 'rounds.0.dropped.0.1=Edit'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;
# Case 128, noise outside the cone: soCase `noise`. V.Z, compiled again in round 1 for the relinked library, logs its
# count of compiles. Its log differs from the baseline's, and no build of the original sources gave the round's value:
# no proposal's cone holds V.Z, so T.Edit is dropped. An output that is not a function of the sources is removed (as
# a panic's backtrace is, case 130), not excepted: its difference cannot be told apart from the edit's (case 131)
so-noise)
  soCase noise
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped'
  rexpect verify.json 'errors.0=null' 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Z' \
    'rounds.0.dropped.0.1=Edit' 'determinism.differ.0.when=restored' 'determinism.differ.0.name.1=Z'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 130, a panic outside the cone (hfpkm's Linux.Model.Draft.ExecReceipt85, whose log held a panic's backtrace of
# absolute addresses, which differ from one process to the next): soLibs, and V.Z, which imports T.Y alone, evaluates a
# `panic!`. Lake compiles it again in round 1 for the relinked library. `verify` builds with LEAN_BACKTRACE=0, so the
# panic's message has no backtrace, and V.Z's log is the same bytes in every compile: nothing differs, nothing is
# excepted, and T.Edit verifies
panic-outside)
  soLibs
  printf 'import T.Y\ndef boom : Nat := panic! "boom"\n#eval boom\ndef zVal : Nat := 1\n' > V/Z.lean
  test_run build T V
  MODS="T T.Base T.Edit T.Spare T.Y V.Z"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T V
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified'
  rexpect verify.json 'errors.0=null' 'rounds.0.excepted.0=null' 'rounds.0.differ.0=null' 'determinism.differ.0=null'
  # V.Z's log, written by the restored build's compile of it: the panic's message, and no backtrace
  "$PY" - <<'EOF' || exit 1
import json
log = json.dumps(json.load(open('.lake/build/lib/lean/V/Z.trace')).get('log'))
ok = 'PANIC' in log and 'boom' in log and 'backtrace' not in log
print(('ok   ' if ok else 'FAILURE: ') + 'V.Z log: ' + log[:300])
raise SystemExit(0 if ok else 1)
EOF
  test_status 0 usage-imports apply --verification verify.json
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  ;;

# Case 129, an output seen to differ before, which an edit outside its module's import cone then changes: soLibs; V.W
# imports T.Y and V.Q, and its proposal drops V.Q, so every build compiles it. Its `.olean` holds its count of compiles
# under `verify` in the baseline's two builds (so they differ, V.W's proposal is `invalid`, and its `.olean` is seen to
# differ), and a digest of T's shared library afterwards. T.Edit's drop relinks the library: V.W's `.olean` differs from
# the baseline in round 1, and compiled again on the round's sources it is the same: the edit's difference, which the
# exception of outputs seen to differ does not cover. No candidate's cone holds V.W, so T.Edit is dropped
seen-olean)
  soLibs
  printf 'def q : Nat := 5\n' > V/Q.lean
  cat > V/W.lean <<EOF
import Lean
import T.Y
import V.Q
open Lean Elab Command in
run_cmd do
  let f := System.FilePath.mk "$PWD/../$NAME.W.count"
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    n := n + 1
    IO.FS.writeFile f (toString n)
$(soBody)
  let v := if n == 1 || n == 2 then toString n else toString acc
  elabCommand (← \`(def \$(mkIdent \`wVal) : String := \$(quote v)))
EOF
  test_run build T V
  MODS="T T.Base T.Edit T.Spare T.Y V.Q V.W"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,V.W $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only || true
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
want = {('T', 'Edit'): [['T', 'Spare']], ('V', 'W'): [['V', 'Q']]}
for x in r['modules']:
    x['remove'] = want.get(tuple(x['name']), [])
    x['replace'] = None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  rm -f ../$NAME.W.count
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T V
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=dropped' 'V.W remove=invalid'
  rexpect verify.json 'determinism.differ.0.when=baseline' 'determinism.differ.0.name.1=W' \
    'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=W' 'rounds.0.dropped.0.1=Edit'
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 131, noise and the edit's change in one output outside the cone (SpeedLead's rv7-noise-edit; rv7-noise-edit2 in
# two messages; rv7-coincide, so-log's log with a one-off message in a 3rd compile): V.Z (rv7Z), compiled again in round
# 1 for the relinked library. Its log differs from the baseline's, and no build of the original sources gave the
# round's value: the difference is compared, so T.Edit is dropped and `apply` writes nothing
rv7-noise-edit|rv7-noise-edit2|rv7-coincide)
  soLibs
  mode=${NAME%.*}; rv7Z "${mode#rv7-}"
  test_run build T V
  MODS="T T.Base T.Edit T.Spare T.Y V.Z"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  rm -f ../$NAME.Z.count
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T V
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped'
  rexpect verify.json 'errors.0=null' 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=Z' \
    'rounds.0.differ.0.outputs.0=log' 'rounds.0.dropped.0.1=Edit'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 132, an output seen to differ, and then changed by the edit and by a step between compiles (SpeedLead's
# rv7-step-olean): V.W (rv7W `step`) in the run's cone, `wVal` 1 and 2 in the baseline (seen to differ, V.W `invalid`),
# then the library's digest with "early" in round 1's builds and "late" after. No build of the original sources gave
# the round's value: the difference is compared, and T.Edit is dropped
rv7-step-olean)
  rv7WCase step
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=dropped' 'V.W remove=invalid'
  rexpect verify.json 'rounds.0.excepted.0=null' 'rounds.0.differ.0.name.1=W' 'rounds.0.dropped.0.1=Edit'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 133, an edit that moves a noisy output to a value the original sources also gave (SpeedLead's
# rv7-orig-coincide): V.W (rv7W `orig`) in the run's cone gives "A" and "B" in the baseline (seen to differ, V.W
# `invalid`), then "A" with T's original library and "B" with the edited one. Round 1's "B" is the edit's: compared as
# any difference outside the cone, it names no candidate, and T.Edit, a group of one, is dropped; `apply` writes nothing
rv7-orig-coincide)
  rv7WCase orig
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=dropped' 'V.W remove=invalid'
  rexpect verify.json 'rounds.0.excepted=null' 'rounds.0.differ.0.name.1=W' 'rounds.0.differ.0.outputs.0=olean' \
    'rounds.0.dropped.0.1=Edit'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 134, what `apply` accepts (SpeedLead's apply plants on a81c899a): T.Edit drops T.Spare (its plain removal) and
# T.Spare2 (its replacement), T.Other drops T.Spare; all three verify. A record whose T.Edit row keeps its patch but
# says its replacement is `dropped`, has no `replace`, or gives it an object, is refused naming T.Edit, as is one whose
# `proposal` lacks or changes the replacement, or whose patch drops an import no verified proposal drops: the patch must
# be exactly the row's verified proposals. A record whose `version`, `revision` or `githash` (or the toolchain's) is not
# this `apply`'s, or whose `environment.build` is not the environment this toolchain forces (`LEAN_BACKTRACE=1`, the
# array deleted, a variable added or missing), was not made by this toolchain's `verify`, and is refused. Nothing is
# written by any of these; the genuine record writes both
apply-ops)
  base
  printf 'def spare2 : Nat := 13\n' > T/Spare2.lean
  printf 'import Lean\nimport T.Base\nimport T.Spare\nimport T.Spare2\ndef editVal : Nat := base\n' > T/Edit.lean
  cp T/Edit.lean T/Twin.lean
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  toml
  test_run build T
  MODS="T.Base T.Edit T.Other T.Spare T.Spare2 T.Twin"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,T.Other $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only || true
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
for x in r['modules']:
    n = tuple(x['name'])
    x['remove'] = [['T', 'Spare']] if n in (('T', 'Edit'), ('T', 'Other')) else []
    x['replace'] = {'remove': [['T', 'Spare2']], 'add': []} if n == ('T', 'Edit') else None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified replace=verified' 'T.Other remove=verified'
  G=../$NAME
  E="e = [x for x in v['rows'] if x['name'] == nm('T.Edit')][0]"
  for plant in "e['replace'] = 'dropped'" "del e['replace']" "e['replace'] = {'verdict': 'verified'}" \
      "e['proposal']['replace'] = None" "del e['proposal']" \
      "e['proposal']['replace']['remove'] = [nm('T.Base')]" "e['patch']['remove'] = e['patch']['remove'][:1]"; do
    variant verify.json $G.ops.json "$E; $plant"
    applyRefused $G.ops.json "the row T.Edit"
  done
  for plant in "v['version'] = 1" "v['revision'] = v['revision'] - 1" "v['githash'] = '0' * 40" \
      "v['toolchain']['githash'] = '0' * 40" "del v['revision']"; do
    variant verify.json $G.rec.json "$plant"
    applyRefused $G.rec.json "was not made by this toolchain's verify"
  done
  B="b = [x for x in v['environment']['build'] if x['name'] == 'LEAN_BACKTRACE'][0]"
  for plant in "$B; b['value'] = '1'" "del v['environment']['build']" "v['environment']['build'].pop()" \
      "v['environment']['build'].append({'name': 'EXTRA', 'value': '1'})"; do
    variant verify.json $G.env.json "$plant"
    applyRefused $G.env.json "the environment this toolchain's verify forces"
  done
  # The complete edit set, each patch bound to its row's file and that file's digests before and after: a verified
  # row without its patch (absent or null), a row missing, a patch on T/Twin.lean (byte for byte T/Edit.lean, so its
  # digests hold), a digest changed, and the record's `edits` entry changed, are each refused by the row's name
  O="o = [x for x in v['rows'] if x['name'] == nm('T.Other')][0]"
  for plant in "$O; del o['patch']" "$O; o['patch'] = None" \
      "v['rows'] = [x for x in v['rows'] if x['name'] != nm('T.Other')]"; do
    variant verify.json $G.set.json "$plant"
    applyRefused $G.set.json "the row T.Other"
  done
  D="d = [x for x in v['edits'] if x['name'] == nm('T.Edit')][0]"
  for plant in "$E; e['patch']['file'] = 'T/Twin.lean'" "$E; e['patch']['after'] = e['patch']['before']" \
      "$E; e['patch']['before'] = e['patch']['after']" "$D; d['file'] = 'T/Twin.lean'" "$D; d['after'] = d['before']" \
      "$E; $D; e['patch']['file'] = d['file'] = 'T/Twin.lean'"; do
    variant verify.json $G.bind.json "$plant"
    applyRefused $G.bind.json "the row T.Edit"
  done
  test_cmd grep -Fx 'import T.Spare' T/Twin.lean
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  test_cmd grep -Fx 'import T.Spare2' T/Edit.lean
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  test_status 0 usage-imports apply --verification verify.json
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  test_cmd_fails grep -F 'T.Spare' T/Other.lean
  test_cmd grep -Fx 'import T.Spare' T/Twin.lean
  ;;

# Case 117, `apply`'s guards: T.Top imports T.Edit, whose drop of T.Spare verifies. A record that says a module or a
# file differs between two builds of the same sources, at any `when` (`baseline`, `round <n>`, `restored`), of T.Edit,
# of the downstream T.Top or of T.Spare, outside T.Edit's cone, is refused: such a module may depend on any edit
# through reads that no trace records. A patch on a row none of whose proposals is `verified` (the reviewer's
# capped-with-patch: `unverified`, and `dropped`, `invalid`, `none`) is refused by the row's name, and nothing is
# written, not even another row's verified patch. The record names the environment `verify` forced on its builds,
# under which its verdicts hold (`environment.build`)
apply-guard)
  base
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/Top.lean
  toml
  prepare T -- T.Base T.Edit T.Spare T.Top
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  rexpect verify.json 'determinism.differ.0=null' \
    'environment.build.0.name=LAKE_USAGE_CUTOFF' 'environment.build.0.value~false' \
    'environment.build.1.name=LAKE_ARTIFACT_CACHE' 'environment.build.1.value~false' \
    'environment.build.3.name=LEAN_BACKTRACE' 'environment.build.3.value~0' 'environment.build.4=null'
  G=../$NAME
  for verdict in unverified dropped invalid none; do
    variant verify.json $G.verdict.json "v['rows'][0]['remove'] = '$verdict'"
    applyRefused $G.verdict.json "gives the row T.Edit a patch, but no proposal of it is verified (remove $verdict"
  done
  variant verify.json $G.second.json \
    "v['rows'].append(dict(v['rows'][0], name=nm('T.Top'), remove='unverified', replace='none'))"
  applyRefused $G.second.json 'gives the row T.Top a patch, but no proposal of it is verified (remove unverified'
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  for m in T.Edit T.Top T.Spare; do
    for w in baseline 'round 1' restored; do
      variant verify.json $G.in.json "v['determinism']['differ'].append(ent('$m', '$w', ['$m']))"
      applyRefused $G.in.json "records that $m differs between two builds of the same sources ($w)"
    done
  done
  variant verify.json $G.file.json "v['determinism']['differ'].append(fil('.lake/build/x.bin', 'round 1', []))"
  applyRefused $G.file.json 'records that .lake/build/x.bin differs between two builds of the same sources (round 1)'
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  test_status 0 usage-imports apply --verification verify.json
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  ;;

# Case 118, the round cap in a later pass: case 104's workspace with `--max-rounds 1`. Round 1 verifies T.Edit and
# T.Other together; the restored build makes T.Edit invalid; pass 2 has no round left, so T.Other is `unverified`
# because pass 2 did not build it again (a round of pass 1 decided it), and no patch is written
restored-log-cap)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  noisyLog
  restoredPrepare T.Noisy
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json --max-rounds 1 T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=unverified'
  rowReason verify.json T.Other 'the round cap (--max-rounds 1) was reached before pass 2 built it again'
  rexpect verify.json 'errors.0=null' 'rounds.1=null' 'determinism.differ.0.when=restored'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# Case 107: T.Noisy's log differs between the baseline's two builds (its first compile under `verify` logs `first`, the
# others `later`), so T.Edit's proposal is `invalid`, and in round 1 T.Noisy's `later` differs from the baseline's
# `first`: nothing is excepted (step 7), and T.Other, a group of one, is dropped. Its fifth compile, the restored
# build's, also changes its definition: the restored build excepts only the outputs seen to differ, its log, so its
# `.olean` refuses the run (an error)
restored-olean-after-log)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  cat > T/Noisy.lean <<EOF
import T.Edit
open Lean Elab Command in
run_cmd do
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    let f : System.FilePath := "$PWD/../$NAME.count"
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    IO.FS.writeFile f (toString (n + 1))
  logInfo m!"{if n + 1 == 1 then "first" else "later"}"
  elabCommand (← \`(def noisyVal : Nat := \$(quote (if n + 1 ≥ 5 then 1 else 0))))
EOF
  restoredPrepare T.Noisy
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  rexpect verify.json 'determinism.differ.0.when=baseline' 'determinism.differ.0.outputs.0=log' \
    'errors.0.reason~the build without the proposals does not repeat after the rounds: 1 modules'
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'T.Other remove=dropped'
  test_status 2 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Other.lean
  ;;

# Case 108: a trace the restored build leaves missing, or not JSON,
# is not a message log (restoredTrace)
restored-trace-missing)
  restoredTrace missing
  ;;
restored-trace-malformed)
  restoredTrace malformed
  ;;

# Case 70: `apply` is killed right after its first rename (a library preloaded into it kills the process that renames a
# temporary file over T/Edit.lean). Run again, it puts the tree back to the originals, byte for byte, and says so; run
# once more, it applies both patches
apply-crash)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  toml
  test_run build T
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Other T.Spare
  test_cmd $FIX manifest manifest.json T.Edit,T.Other T.Base T.Edit T.Other T.Spare
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' 'T.Other remove=verified' determinism=ok
  mkdir -p ../crash
  cat > ../crash/crash.c <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>
int rename(const char *old, const char *next) {
  static int (*real_rename)(const char *, const char *);
  if (!real_rename) real_rename = dlsym(RTLD_NEXT, "rename");
  int r = real_rename(old, next);
  if (r == 0 && strstr(old, "usage-imports-apply") && strstr(next, "T/Edit.lean")) kill(getpid(), SIGKILL);
  return r;
}
EOF
  test_cmd cc -shared -fPIC -o ../crash/crash.so ../crash/crash.c -ldl
  sha256sum T/Edit.lean T/Other.lean > ../apply-crash.sums
  ls -a T > ../apply-crash.before.ls
  LD_PRELOAD="$(cd ../crash && pwd)/crash.so" $LAKE usage-imports apply --verification verify.json && exit 1
  test_status_out 2 'files back to their originals' usage-imports apply --verification verify.json
  test_cmd sha256sum -c ../apply-crash.sums
  ls -a T > ../apply-crash.after.ls
  test_cmd cmp ../apply-crash.before.ls ../apply-crash.after.ls
  test_cmd_fails test -e verify.json.journal
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  ;;

# Case 40: a custom target writes its own data file `foreign.trace`, JSON with a `log` field and a value the edit
# changes. Only the traces Lake writes for its own targets are read by their logs: this one differs
foreign-trace)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lean Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target foreignTrace pkg : Unit := do
  IO.FS.createDirAll pkg.buildDir
  let source ← IO.FS.readFile (pkg.dir / "T/Edit.lean")
  let n : Nat := if (source.splitOn "import T.Spare").length == 1 then 1 else 0
  let value := Json.mkObj [("log", .arr #[]), ("value", toJson n)]
  IO.FS.writeFile (pkg.buildDir / "foreign.trace") value.compress
  return .nil
EOF
  prepare T foreignTrace -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T foreignTrace
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'foreign.trace' verify.json
  ;;

# F0's generated modules (`.lake/gen`): G's source is written by the target `gen`, which G's library needs, and does
# not exist before a build of it. `verify` builds the root package's targets once, then reads the graph
generated)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target gen pkg : FilePath := do
  let out := pkg.dir / ".lake/gen/G.lean"
  Job.async do
    createParentDirs out
    IO.FS.writeFile out "import T.Edit\ndef g : Nat := editVal\n"
    return out
lean_lib G where
  srcDir := ".lake/gen"
  roots := #[`G]
  needs := #[gen]
EOF
  prepare T -- T.Base T.Edit T.Spare
  test_cmd_fails test -e .lake/gen/G.lean
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd test -e .lake/gen/G.lean
  ;;

# Case 95 (SpeedLead's deep review, M1): the target `gen` writes G's source, .lake/gen/G.lean, with an import of T.Spare
# it does not read, and the report removes it. As main's generators do (`buildFileUnlessUpToDate'`), it writes the file
# again only when its inputs change, so an edit survives `verify`'s builds; but a generated source is not the
# repository's, and the next generation restores the import. So G's proposal is `unverified`, never edited, with its
# source named relative to the workspace (N3), while T.Edit's is verified. A scope that holds everything reports no
# dependent outside it, G being unverified for its source (N2); `--plant G` is refused (N4); and `--coverage` names G
# apart instead of counting it verifiable
generated-edit)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target gen pkg : FilePath := do
  let out := pkg.dir / ".lake/gen/G.lean"
  Job.async do
    buildFileUnlessUpToDate' out (text := true) do
      createParentDirs out
      IO.FS.writeFile out "import T.Base\nimport T.Spare\ndef g : Nat := base\n"
    return out
lean_lib G where
  srcDir := ".lake/gen"
  roots := #[`G]
  needs := #[gen]
EOF
  test_run build T G
  test_cmd $FIX chunk chunk.json T.Base T.Edit T.Spare G
  FIXTURE_SRC=.:.lake/gen test_cmd $FIX manifest manifest.json T.Edit,G T.Base T.Edit T.Spare G
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_cmd $FIX expect report.json findings 2 'T.Edit remove=T.Spare keep=Lean/*/*,T.Base/T.Base/read' \
    'G remove=T.Spare keep=T.Base/T.Base/read'
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T G
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=verified' 'G remove=unverified' determinism=ok
  test_cmd grep -F 'its source .lake/gen/G.lean is generated' verify.json
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out scoped.json \
    --log ../$NAME.scoped.log --scope T --scope G
  test_cmd grep -E '^usage-imports verify: scope: .*; 0 of 2 edited modules unverified' ../$NAME.scoped.log
  refused '`verify` cannot edit' --manifest manifest.json --report report.json --out plant.json --plant G T G
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --coverage coverage.json
  rexpect coverage.json 'notEditable.0.0=G'
  test_cmd grep -Fx 'import T.Spare' .lake/gen/G.lean
  ;;

# Case 94 (ReviewRoots R2): the library G's source is written by the target `gen`, which fails, and no root reaches G.
# Under `--roots` the generator is never built: an unknown root is refused before it, and a run with the root T.Top
# verifies T.Edit's removal and lists G, whose imports are unknown, as outside
roots-gen-outside)
  base
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/Top.lean
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target gen pkg : FilePath := do
  let _ := pkg
  Job.async do
    error "gen fails"
lean_lib G where
  srcDir := ".lake/gen"
  roots := #[`G]
  needs := #[gen]
EOF
  prepare T -- T.Base T.Edit T.Spare T.Top
  graph ../$NAME.graph.json T.Top:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  printf '+X.Nope\n' > ../$NAME.roots
  refused 'not a module of the workspace' --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd_fails test -e .lake/gen/G.lean
  printf '+T.Top\n' > ../$NAME.roots
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  rexpect verify.json 'roots.outside.0.unread.0.0=G' 'roots.outside.0.kinds.module#1'
  test_cmd_fails test -e .lake/gen/G.lean
  ;;

# Case 35: a build step starts a watcher that rewrites a file right after `verify` reads it. Every process a build
# leaves running is killed before the workspace is read, and a build that leaves one is refused
late-watcher)
  base
  toml
  cat > late.py <<'EOF'
import ctypes, os, pathlib, select, subprocess, sys, time
here = pathlib.Path.cwd()
witness = here / '.lake/build/witness.txt'
ready = here.parent / f'{here.name}.ready'
if sys.argv[1] == 'launch':
    edited = 'import T.Spare' not in pathlib.Path('T/Edit.lean').read_text()
    witness.parent.mkdir(parents=True, exist_ok=True)
    witness.write_text('0')
    ready.unlink(missing_ok=True)
    p = subprocess.Popen([sys.executable, __file__, 'watch', str(int(edited))], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + 10
    while not ready.exists():
        if p.poll() is not None or time.monotonic() > deadline:
            raise SystemExit('the watcher did not arm')
        time.sleep(.005)
    raise SystemExit(0)
libc = ctypes.CDLL(None, use_errno=True)
fd = libc.inotify_init1(os.O_NONBLOCK)
wd = libc.inotify_add_watch(fd, os.fsencode(witness), 0x10)
ready.write_text(str(os.getpid()))
if select.select([fd], [], [], 120)[0] and sys.argv[2] == '1':
    witness.write_text('1')
EOF
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target observed : Unit := do
  let p ← IO.Process.output {cmd := "python3", args := #["late.py", "launch"]}
  unless p.exitCode == 0 do error p.stderr
  return .nil
EOF
  rm lakefile.toml
  prepare T observed -- T.Base T.Edit T.Spare
  refused 'left running' --manifest manifest.json --report report.json \
    --out verify.json T observed
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# A build step forks a writer that rewrites a file well after the build when the edit is in: a build that leaves a
# process running is refused
delayed-writer)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target delayed : Unit := do
  let cmd := "mkdir -p .lake/build; printf 0 > .lake/build/witness.txt; \
    if ! grep -q 'import T.Spare' T/Edit.lean; then \
    (sleep 30; printf 1 > .lake/build/witness.txt) < /dev/null > /dev/null 2>&1 & fi"
  let p ← IO.Process.output {cmd := "sh", args := #["-c", cmd]}
  unless p.exitCode == 0 do error p.stderr
  return .nil
EOF
  prepare T delayed -- T.Base T.Edit T.Spare
  refused 'left running' --manifest manifest.json --report report.json \
    --out verify.json T delayed
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# A file changes after `verify`'s last snapshot. The test hook USAGE_IMPORTS_TEST_BEFORE_FINAL_READ runs its command
# between the last snapshot and the final read of every file, as a writer the build did not start could; `verify`
# refuses the run, naming the file
outside-writer)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  printf 'notes\n' > notes.txt
  export USAGE_IMPORTS_TEST_BEFORE_FINAL_READ="printf changed > $PWD/notes.txt"
  refused 'changed outside the build' --manifest manifest.json \
    --report report.json --out verify.json T
  unset USAGE_IMPORTS_TEST_BEFORE_FINAL_READ
  rexpect verify.json status=incomplete
  test_status 2 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 38 (usage-imports-verify-r18-hardlink.json): T/A.lean and T/B.lean are one file under two names. A's proposal
# drops T.Base and T.Spare, B's T.Spare; written in place, B's edit replaces A's. A checkout has two files, so `verify`
# refuses a workspace where a source a proposal edits has another name
hardlink)
  base
  cat > T/A.lean <<'EOF'
import Lean
import T.Base
import T.Spare
open Lean Elab Command in
run_cmd do
  if (← getMainModule) == `T.A then
    unless (← getEnv).imports.any (·.module == `T.Base) do
      throwError "A requires its direct Base import"
  else
    discard <| getConstInfo `base
EOF
  ln T/A.lean T/B.lean
  toml
  test_run build T
  test_cmd $FIX chunk chunk.json T.A T.B T.Base T.Edit T.Spare
  test_cmd $FIX manifest manifest.json T.A,T.B T.A T.B T.Base T.Edit T.Spare
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  refused 'another name' --manifest manifest.json --report report.json \
    --out verify.json T
  rexpect verify.json status=incomplete
  test_status 2 usage-imports apply --verification verify.json
  ;;

# A build step puts T.Edit's import of T.Spare back while the edit is in. `verify` reads the edited sources back after
# writing them and after each build, and refuses the run when they are not the edit it wrote
source-rewrite)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target restore : Unit := do
  let s ← IO.FS.readFile "T/Edit.lean"
  unless (s.splitOn "import T.Spare").length > 1 do
    IO.FS.writeFile "T/Edit.lean" "import Lean\nimport T.Base\nimport T.Spare\ndef editVal : Nat := base\n"
  return .nil
EOF
  prepare T restore -- T.Base T.Edit T.Spare
  refused 'not the edit' --manifest manifest.json --report report.json \
    --out verify.json T restore
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 20 (usage-imports-verify-r19-replay39.json): the path dependency `dep` has srcDir "..", so Lake names D.Edit's
# source dep/../D/Edit.lean, which is D/Edit.lean of the workspace. T.Consumer, of the root package, counts the modules
# D.Edit brings: `verify` must take the two names for one file, build T.Consumer and drop D.Edit's proposal
cross-package)
  base
  mkdir -p dep D
  printf 'name = "dep"\nsrcDir = ".."\n[[lean_lib]]\nname = "D"\n' > dep/lakefile.toml
  printf 'def dbase : Nat := 7\n' > D/Base.lean
  printf 'def dspare : Nat := 11\n' > D/Spare.lean
  printf 'import Lean\nimport D.Base\nimport D.Spare\ndef dedit : Nat := dbase\n' > D/Edit.lean
  printf 'import D.Root\n' > D.lean
  printf 'import D.Edit\n' > D/Root.lean
  cat > T/Consumer.lean <<'EOF'
import Lean
import D.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
EOF
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[require]]\nname = "dep"\npath = "dep"\n' >> lakefile.toml
  test_run build T +D.Root +D
  MODS="D D.Base D.Edit D.Root D.Spare T.Base T.Consumer T.Edit T.Spare"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json D.Edit $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T +D.Root +D
  test_cmd $FIX vexpect verify.json dropped 'D.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Consumer differ' verify.json
  test_cmd grep -Fx 'import D.Spare' D/Edit.lean
  ;;

# Lake is given the workspace through a symbolic link to its directory (`lake -d`): every snapshot must name the files
# the same way, by their real paths, or the baseline's two builds differ in every file
symlinked-root)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  ln -s "$PWD" ../symlinked-root-link
  test_status 0 -d ../symlinked-root-link usage-imports verify --manifest manifest.json --report report.json \
    --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  ;;

# `verify` reports each build as it ends on its standard error, so that a long run shows its progress: the baseline's
# two builds, each round's builds and verdict, and the build of the restored sources
progress)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  $LAKE usage-imports verify --manifest manifest.json --report report.json --out verify.json T \
    2> ../progress.err > /dev/null
  cat ../progress.err
  test_cmd grep -E '^usage-imports verify: baseline build 1: exit 0 in [0-9]+ ms; snapshot of [0-9]+ files in [0-9]+ ms; cone 1 modules, 1 edited$' ../progress.err
  test_cmd grep -E '^usage-imports verify: baseline build 2: exit 0 in [0-9]+ ms; snapshot of [0-9]+ files in [0-9]+ ms$' ../progress.err
  test_cmd grep -E '^usage-imports verify: round 1 \(removals\): 1 tried, 1 edited, cone 1 modules: builds exit 0/0 in [0-9]+/[0-9]+ ms; snapshots in [0-9]+/[0-9]+ ms$' ../progress.err
  test_cmd grep -Fx 'usage-imports verify: round 1: passed' ../progress.err
  test_cmd grep -E '^usage-imports verify: restored build: exit 0 in [0-9]+ ms$' ../progress.err
  ;;

# The package's srcDir `src` is a symbolic link to the directory `real`, so Lake names T.Edit's source src/T/Edit.lean,
# a path the walk of the workspace, which follows no link, does not take: the file is real/T/Edit.lean. `verify` must
# take the two names for one file, verify the proposal, and give the patch the file's real path
symlinked-srcdir)
  mkdir -p real/T
  printf 'def base : Nat := 7\n' > real/T/Base.lean
  printf 'def spare : Nat := 11\n' > real/T/Spare.lean
  printf 'import Lean\nimport T.Base\nimport T.Spare\ndef editVal : Nat := base\n' > real/T/Edit.lean
  ln -s real src
  printf 'name = "p"\nsrcDir = "src"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' \
    > lakefile.toml
  export FIXTURE_SRC=src
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd grep -F '"file":"real/T/Edit.lean"' verify.json
  test_cmd grep -Fx 'import T.Spare' real/T/Edit.lean
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  test_cmd_fails grep -Fx 'import T.Spare' real/T/Edit.lean
  ;;

# A target that T's modules need writes T.Edit's original source before they compile, in every build: no build
# compiles the edit, and every build gives the baseline's outputs. Lake sees the source it compiles unchanged, and every
# build repeats; only the read of the edited source after each build sees that it is not the edit `verify` wrote
rewrite-before-compile)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
target pre : Unit := do
  IO.FS.writeFile "T/Edit.lean" "import Lean\nimport T.Base\nimport T.Spare\ndef editVal : Nat := base\n"
  return .nil
lean_lib T where
  globs := #[.submodules `T]
  needs := #[pre]
EOF
  prepare T -- T.Base T.Edit T.Spare
  refused 'not the edit' --manifest manifest.json --report report.json --out verify.json T
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 34 (usage-imports-verify-r18-env.json): the configuration imports a module that loads a native library, whose
# constructor sets R18_DYNAMIC_MODE in Lake's environment from T.Edit's source, so the compiles of the edited round
# run in another environment than the baseline's. `verify` records each compile's environment and refuses, naming the
# variable
dynamic-env)
  base
  mkdir -p ../envplugin
  cat > ../envplugin/setenv.c <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
__attribute__((constructor)) static void populate_environment(void) {
  char line[256];
  const char *mode = "red";
  FILE *f = fopen("T/Edit.lean", "r");
  if (!f) return;
  while (fgets(line, sizeof(line), f))
    if (strncmp(line, "import T.Spare", 14) == 0) mode = "blue";
  fclose(f);
  setenv("R18_DYNAMIC_MODE", mode, 1);
}
EOF
  test_cmd cc -shared -fPIC -o ../envplugin/libsetenv.so ../envplugin/setenv.c
  printf 'import Lean\ninitialize Lean.loadDynlib "%s/../envplugin/libsetenv.so"\n' "$PWD" > ../envplugin/EnvPlugin.lean
  test_cmd lean -R ../envplugin -o ../envplugin/EnvPlugin.olean ../envplugin/EnvPlugin.lean
  export LEAN_PATH="$(cd ../envplugin && pwd)${LEAN_PATH:+:$LEAN_PATH}"
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  let v := (← IO.getEnv "R18_DYNAMIC_MODE").getD "absent"
  elabCommand (← `(def $(mkIdent `dynamicSeen) : String := $(quote v)))
EOF
  cat > lakefile.lean <<'EOF'
import Lake
import EnvPlugin
open Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
EOF
  prepare T -- T.Base T.Edit T.Spare
  refused 'R18_DYNAMIC_MODE' --manifest manifest.json --report report.json \
    --out verify.json T
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 21: a custom target sets the modification time of every output to one stamp after building them. T.Consumer's
# `.olean` keeps its size and changes its bytes; `verify` must hash every output again in every build. In
# `mtime-nosha`, a `sha256sum` that fails comes first on PATH: `verify` hashes with its own SHA-256 and sees the same
mtime | mtime-nosha)
  base
  cat > T/Consumer.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := if (← getEnv).allImportedModuleNames.contains `T.Spare then 12345 else 12346
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
EOF
  cat > normalize.py <<'EOF'
import os, pathlib
stamp = pathlib.Path('T/Consumer.lean').stat().st_mtime_ns
for root in (pathlib.Path('.lake/build/lib/lean/T'), pathlib.Path('.lake/build/ir/T')):
    for p in root.glob('*'):
        if p.is_file():
            os.utime(p, ns=(stamp, stamp))
EOF
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target normalized pkg : Unit := do
  let some lib := pkg.findLeanLib? `T | error "missing T"
  (← lib.leanArts.fetch).mapM fun _ => do
    let p ← IO.Process.output {cmd := "python3", args := #["normalize.py"]}
    unless p.exitCode == 0 do error p.stderr
EOF
  prepare normalized -- T.Base T.Consumer T.Edit T.Spare
  if [ "$NAME" = mtime-nosha ]; then
    mkdir -p ../fakebin
    printf '#!/bin/sh\ntouch "%s/../sha256sum-called"\nexit 1\n' "$PWD" > ../fakebin/sha256sum
    chmod +x ../fakebin/sha256sum
    export PATH="$PWD/../fakebin:$PATH"
    rm -f ../sha256sum-called
  fi
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json normalized
  if [ "$NAME" = mtime-nosha ]; then test_cmd test -e ../sha256sum-called; fi
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Consumer differ' verify.json
  ;;

# Case 22: two rows of one module, one dropping its needed import of T.Base. `verify` refuses the report
duplicate-rows)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_cmd $FIX dup report.json T.Edit T.Base
  test_status_out 2 'two rows for T.Edit' usage-imports verify --manifest manifest.json --report report.json \
    --out verify.json T
  rexpect verify.json status=incomplete
  test_status 2 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Bisection: an executable links T.Edit, so dropping T.Edit's import of T.Spare changes its binary, a file no module
# owns; dropping T.Other's import of T.Spare changes nothing. The round of both fails on the binary; `verify` must
# split it and verify T.Other alone
bisect)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  printf 'import T.Edit\ndef main : IO Unit := IO.println editVal\n' > Main.lean
  toml
  printf '[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  test_run build T app
  test_cmd $FIX chunk chunk.json Main T.Base T.Edit T.Other T.Spare
  test_cmd $FIX manifest manifest.json T.Edit,T.Other Main T.Base T.Edit T.Other T.Spare
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_cmd $FIX expect report.json findings 2 'T.Edit remove=T.Spare keep=Lean/*/*,T.Base/T.Base/read' \
    'T.Other remove=T.Spare keep=T.Base/T.Base/read'
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' 'T.Other remove=verified' determinism=ok
  test_cmd grep -F 'bin/app' verify.json
  ;;

# Case 85: `verify` gets SIGTERM while round 1's first build compiles T.Slow, which imports T.Edit and sleeps while
# T.Spare is out of its closure and SLOW_BUILD is set. `verify` must stop the build (no compile of it left), put
# T.Edit's source back, exit 2, and leave a record marked incomplete that names the stage and the signal, sealed with
# its log
sigterm)
  base
  cat > T/Slow.lean <<'EOF'
import T.Edit
open Lean Elab Command in
run_cmd do
  unless (← getEnv).allImportedModuleNames.contains `T.Spare do
    if let some ms ← IO.getEnv "SLOW_BUILD" then IO.sleep ms.toNat!.toUInt32
EOF
  toml
  prepare T -- T.Base T.Edit T.Slow T.Spare
  cp T/Edit.lean ../sigterm-edit.orig
  echo '$ SLOW_BUILD=60000 lake usage-imports verify ... &, then SIGTERM in round 1 build 1'
  SLOW_BUILD=60000 $LAKE usage-imports verify --manifest manifest.json --report report.json \
    --out ../sigterm-run.json --log ../sigterm-run.log --progress-seconds 1 T > ../sigterm-run.out 2>&1 &
  pid=$!
  for _ in $(seq 360); do
    kill -0 "$pid" 2> /dev/null || break
    grep -q '^usage-imports verify: stage round 1 build 1 ' ../sigterm-run.log 2> /dev/null && slowRunning && break
    sleep 0.5
  done
  kill -TERM "$pid" 2> /dev/null
  rc=0
  wait "$pid" || rc=$?
  cat ../sigterm-run.out
  [ "$rc" = 2 ] || { echo "FAILURE: verify exited $rc after SIGTERM, not 2"; exit 1; }
  sleep 1
  if slowRunning; then echo "FAILURE: the build's compile of T.Slow still runs"; exit 1; fi
  test_cmd cmp T/Edit.lean ../sigterm-edit.orig
  rexpect ../sigterm-run.json status=incomplete 'run.stage=round 1 build 1' run.signal=SIGTERM \
    'errors.0.reason~SIGTERM'
  sealed ../sigterm-run.log ../sigterm-run.json incomplete
  ;;

# Case 86: the compile of T.Kill dies of SIGKILL in the first build, as when the kernel's OOM killer ends it (T.Kill
# kills its own process while KILL_COMPILE is set). `verify` exits 2 and leaves a record marked incomplete that names
# the stage, sealed with its log
killed-compile)
  base
  cat > T/Kill.lean <<'EOF'
#eval show IO Unit from do
  if (← IO.getEnv "KILL_COMPILE").isSome then
    discard <| IO.Process.output { cmd := "sh", args := #["-c", s!"kill -9 {← IO.Process.getPID}"] }
EOF
  toml
  prepare T -- T.Base T.Edit T.Kill T.Spare
  export KILL_COMPILE=1
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out ../killed-run.json \
    --log ../killed-run.log T
  unset KILL_COMPILE
  rexpect ../killed-run.json status=incomplete 'run.stage=baseline build 1' run.signal=null \
    'errors.0.reason~the build without the proposals fails'
  sealed ../killed-run.log ../killed-run.json incomplete
  ;;

# Case 87: `verify --log L --progress-seconds 1` writes each progress line to L too, and more: each stage as it begins,
# and the memory of the run (verify's resident set and peak, and its largest descendant's resident set) at each stage
# and every second, here while the first build compiles T.Slow for 3 s. The record and the log are in the workspace,
# and `verify` never compares its own files; the record names the log by its digest, and the log ends with its end line
memory-progress)
  base
  printf '#eval show IO Unit from do\n  if let some ms := (← IO.getEnv "SLOW_BUILD") then IO.sleep ms.toNat!.toUInt32\n' \
    > T/Slow.lean
  toml
  prepare T -- T.Base T.Edit T.Slow T.Spare
  export SLOW_BUILD=3000
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json --log verify.log \
    --progress-seconds 1 T
  unset SLOW_BUILD
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  for s in 'baseline build 1' 'baseline snapshot 1' 'baseline build 2' 'baseline snapshot 2' 'round 1 build 1' \
      'round 1 snapshot 1' 'round 1 build 2' 'round 1 snapshot 2' 'restored build' 'restored snapshot' 'final read'; do
    test_cmd grep -E "^usage-imports verify: stage $s at [0-9]+ ms$" verify.log
  done
  test_cmd grep -E '^usage-imports verify: memory in baseline build 1 at [0-9]+ ms: rss [1-9][0-9]* bytes, peak [1-9][0-9]* bytes; largest child [0-9]+ [^ ]+ rss [1-9][0-9]* bytes of [1-9][0-9]* descendants$' verify.log
  n=$(grep -c '^usage-imports verify: memory in baseline build 1 ' verify.log)
  [ "$n" -ge 3 ] || { echo "FAILURE: $n memory lines in the 3 s build, not one each second"; exit 1; }
  test_cmd grep -E '^usage-imports verify: restored build: exit 0 in [0-9]+ ms$' verify.log
  rexpect verify.json status=verified 'run.stage=done' run.signal=null 'run.peakChildRssBytes>0' 'run.peakRssBytes>0'
  sealed verify.log verify.json verified
  ;;

# Case 88: `--roots FILE` builds exactly the closure of the `+module` specs in FILE, never the package's other
# declared targets: library B, which no root reaches, fails to compile (and its compile leaves a mark outside the
# workspace). A run with `--roots` (the root T.Top, which imports T.Edit) verifies T.Edit's removal and never compiles
# B; a run without it compiles B, and stops in its first baseline build. The record names the roots file and the graph
# by their digests and gives the closure's size and the builds' specs
roots-other-target)
  base
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/Top.lean
  mkdir -p B
  printf '#eval IO.FS.writeFile "../%s.B-compiled" ""\ntheorem bad : 1 = 2 := rfl\n' "$NAME" > B/Bad.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "B"\nglobs = ["B.+"]\n' >> lakefile.toml
  prepare T -- T.Base T.Edit T.Spare T.Top
  printf '+T.Top\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Top:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  rexpect verify.json "roots.file=../$NAME.roots" "roots.digest~$(sha256sum < ../$NAME.roots | cut -c1-64):" \
    'roots.specs#1' 'roots.closure#4' "roots.graphs.0.digest~$(sha256sum < ../$NAME.graph.json | cut -c1-64):" \
    'specs.0=+T.Top'
  test_cmd_fails grep -F '"@' verify.json
  test_cmd_fails test -e ../$NAME.B-compiled
  refused 'the build without the proposals fails' --manifest manifest.json --report report.json --out verify.json
  test_cmd test -e ../$NAME.B-compiled
  ;;

# Case 89: U.Out imports T.Edit, and no root reaches it, nor does the CI graph name it: it is not built, the
# record lists it as outside (the module U.Out; no library, as CI's roots build modules, never a library, so a library
# would only repeat its modules: SpeedLead's deep review m1), and T.Edit's removal is verified
roots-outside-importer)
  base
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/Top.lean
  mkdir -p U
  printf 'import T.Edit\ndef outVal : Nat := editVal\n' > U/Out.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "U"\nglobs = ["U.+"]\n' >> lakefile.toml
  prepare T U -- T.Base T.Edit T.Spare T.Top U.Out
  printf '+T.Top\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Top:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  rexpect verify.json 'roots.outside.0.count#1' 'roots.outside.0.kinds.module#1' 'roots.outside.0.kinds.lean_lib=null' \
    'roots.outside.0.ci#0' 'roots.outside.0.first.module.0=U' 'roots.outside.0.first.module.1=Out'
  ;;

# Case 90: the CI graph names U.Ci, an importer of T.Edit, which the roots' closure lacks: the roots do not cover what
# CI builds, so T.Edit's proposal is `unverified`, its reason naming U.Ci, never verified
roots-graph-gap)
  rootsTop
  graph ../$NAME.graph.json T.Top:T.Edit U.Ci:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=unverified'
  test_cmd grep -F 'the CI importer U.Ci' verify.json
  rexpect verify.json 'roots.outside.0.ci#1'
  ;;

# Case 92 (ReviewRoots R1): a CI graph with no modules holds neither the root nor T.Edit, so its check of T.Edit's CI
# importers would pass on nothing. A root no graph holds is refused before any build: the graphs are not CI's graphs
# of these roots
roots-graph-empty)
  rootsTop
  printf '{"schema": "lean-closure-graph/2", "modules": {}}\n' > ../$NAME.graph.json
  refused 'which no --roots-graph holds' --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 93 (ReviewRoots R1): the CI graph holds the root T.Top, with its header's imports, but not T.Edit, so the
# importers CI builds of T.Edit are unknown: its proposal is `unverified`, never verified
roots-graph-lacks-edit)
  rootsTop
  graph ../$NAME.graph.json T.Top:T.Edit
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json unverified 'T.Edit remove=unverified'
  test_cmd grep -F 'no CI graph holds T.Edit' verify.json
  rexpect verify.json 'roots.outside.0.inGraphs=false'
  ;;

# Case 96 (SpeedLead's deep review m2): the CI graph is of another tree: it says T.Top imports T.Base, where T.Top's
# header imports T.Edit. A graph whose imports of a module of the roots' closure are not its header's is refused (exit
# 2) before any build, naming the module
roots-graph-stale)
  rootsTop
  graph ../$NAME.graph.json T.Top:T.Base T.Edit:T.Base,T.Spare T.Base: T.Spare:
  refused 'T.Top imports T.Base there' --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  ;;

# Case 99 (SpeedLead's deep review N1): the graph's row of U.Ci, outside the roots' closure, is stale: it says U.Ci
# imports T.Base, where U.Ci's header imports T.Edit. Every module the graph holds and the workspace read is checked,
# not only the closure's: the run is refused (exit 2), naming U.Ci
roots-graph-stale-outside)
  rootsTop
  graph ../$NAME.graph.json T.Top:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare: U.Ci:T.Base
  refused 'U.Ci imports T.Base there' --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  ;;

# Case 100 (SpeedLead's quality review Q3): the graph has the keys `T.Top` and `T.«Top»`, which name one module. Which
# row the checks read and which edges the lookups walk would depend on the order of the keys: the graph is refused
# (exit 2), naming both keys. Both rows give T.Top's true imports, so a reader that took either row would accept the
# graph and run: only the refusal of the two keys gives exit 2
roots-graph-aliased)
  rootsTop
  graph ../$NAME.graph.json T.Top:T.Edit 'T.«Top»:T.Edit' T.Edit:T.Base,T.Spare T.Base: T.Spare:
  refused 'both name T.Top' --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  ;;

# Case 101 (SpeedLead's quality review Q1): the root T.Hidden is a module Lake builds (`lake build +T.Hidden`), which no
# glob of T reaches and the manifest leaves out (case 02's workspace). `verify` resolves the roots as Lake does, so the
# run builds T.Hidden and verifies T.Edit's removal
roots-glob-root)
  base
  printf 'import T.Edit\n' > T.lean
  printf 'import T.Edit\ndef hiddenVal : Nat := editVal\n' > T/Hidden.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T", "T.Edit", "T.Base", "T.Spare"]\n' \
    > lakefile.toml
  prepare T +T.Hidden -- T T.Base T.Edit T.Spare
  printf '+T.Hidden\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Hidden:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  rexpect verify.json 'roots.closure#4' 'specs.0=+T.Hidden'
  ;;

# Case 102 (SpeedLead's final gate, with Q1): the root App is an executable's root, in no library. Lake builds
# `+App`, so `verify` resolves it as Lake does and verifies T.Edit's removal through it
roots-exe-root)
  base
  printf 'import T.Edit\ndef main : IO Unit := IO.println editVal\n' > App.lean
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_exe]]\nname = "app"\nroot = "App"\n' >> lakefile.toml
  prepare T +App -- T.Base T.Edit T.Spare
  printf '+App\n' > ../$NAME.roots
  graph ../$NAME.graph.json App:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  ;;

# Case 97 (SpeedLead's deep review m3): the roots file names T.«altr-juart» unescaped, `+T.altr-juart`, which Lake's
# target spec does not read as that module. `verify` builds the roots by the names it read and checked, escaped as Lake
# reads them back, so the run verifies T.Edit's removal
roots-unescaped)
  base
  printf 'import T.Edit\ndef topVal : Nat := editVal\n' > T/altr-juart.lean
  toml
  prepare T -- T.Base T.Edit T.Spare
  printf '+T.altr-juart\n' > ../$NAME.roots
  graph ../$NAME.graph.json 'T.«altr-juart»:T.Edit' T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd grep -F '"specs":["+T.«altr-juart»"' verify.json
  ;;

# Case 98 (SpeedLead's deep review m4): the root T.Top imports G, whose source the target `gen` writes; G imports
# T.Edit. Under `--roots`, the generator is in the closure, so `verify` builds it, and verifies T.Edit's removal through
# the generated importer
roots-gen-inside)
  base
  printf 'import G\ndef topVal : Nat := g\n' > T/Top.lean
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target gen pkg : FilePath := do
  let out := pkg.dir / ".lake/gen/G.lean"
  Job.async do
    buildFileUnlessUpToDate' out (text := true) do
      createParentDirs out
      IO.FS.writeFile out "import T.Edit\ndef g : Nat := editVal\n"
    return out
lean_lib G where
  srcDir := ".lake/gen"
  roots := #[`G]
  needs := #[gen]
EOF
  prepare G -- T.Base T.Edit T.Spare
  rm -rf .lake/gen
  printf '+T.Top\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Top:G G:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd test -e .lake/gen/G.lean
  ;;

# Case 103 (SpeedLead's deep review N4): as case 98, but the target `gen` writes nothing: the source of G, which the root
# R.Top imports, is still missing after a build of the targets its library needs, and the run is refused (exit 2). R.Top
# is in a library of its own, so that the fixture's build of T does not need G
roots-gen-missing)
  base
  mkdir -p R
  printf 'import G\ndef topVal : Nat := g\n' > R/Top.lean
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
lean_lib R where
  roots := #[`R.Top]
target gen pkg : FilePath := do
  Job.async do return pkg.dir / ".lake/gen/G.lean"
lean_lib G where
  srcDir := ".lake/gen"
  roots := #[`G]
  needs := #[gen]
EOF
  prepare T -- T.Base T.Edit T.Spare
  printf '+R.Top\n' > ../$NAME.roots
  graph ../$NAME.graph.json R.Top:G G:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  refused 'no source of G, even after a build' --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  ;;

# Case 91: a roots file or graph `verify` cannot take is refused (exit 2) before any build: a line without `+`, a
# facet, a name that is no module of the workspace, an empty file, a graph of another schema, `--roots` without a
# graph, a graph without `--roots`, and `--roots` with `--scope`, with targets or with `--coverage`
roots-malformed)
  rootsTop
  graph ../$NAME.graph.json T.Top:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  V='--manifest manifest.json --report report.json --out verify.json'
  printf 'T.Top\n' > ../$NAME.roots
  refused 'is not a `+module` spec' $V --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  printf '+T.Top:olean\n' > ../$NAME.roots
  refused 'is not a `+module` spec' $V --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  printf '+X.Nope\n' > ../$NAME.roots
  refused 'not a module of the workspace' $V --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  : > ../$NAME.roots
  refused 'names no root' $V --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  printf '+T.Top\n' > ../$NAME.roots
  printf '{"schema": "lean-closure-graph/1", "modules": {}}\n' > ../$NAME.bad.json
  refused 'lean-closure-graph/2' $V --roots ../$NAME.roots --roots-graph ../$NAME.bad.json
  refused 'needs `--roots-graph <graph.json>`' $V --roots ../$NAME.roots
  refused 'excludes' $V --roots ../$NAME.roots --roots-graph ../$NAME.graph.json --scope T
  refused 'excludes' $V --roots ../$NAME.roots --roots-graph ../$NAME.graph.json T
  refused 'needs `--roots <roots.txt>`' $V --roots-graph ../$NAME.graph.json
  refused 'excludes `--coverage`' --manifest manifest.json --report report.json --coverage cov.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  ;;

# Case 136 (SpeedLead's review of 2f12418a916a, finding 3): a file added after `verify` read the workspace.
# T/NewConsumer.lean, in T's glob, imports T.Edit and reads `spare`, which T.Edit's verified patch drops, and the tree
# builds with it; `apply` refuses it by its path, as it does a new file of any kind (NOTES.txt), and writes nothing.
# With the file gone, it applies
apply-new-file)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified'
  printf 'import T.Edit\ndef newConsumer : Nat := spare\n' > T/NewConsumer.lean
  test_run build T
  applyRefused verify.json 'T/NewConsumer.lean'
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  rm T/NewConsumer.lean
  printf 'notes\n' > NOTES.txt
  applyRefused verify.json 'NOTES.txt'
  rm NOTES.txt
  test_status 0 usage-imports apply --verification verify.json
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  ;;

# Case 137 (finding 2): every build `verify` runs is in the environment it forces, the generation of a source's
# included. G's source is generated by the target `gen`, which appends the values its build sees of LEAN_BACKTRACE and
# LAKE_COMPILE_ENV_DIR to a file. Under a caller with LEAN_BACKTRACE=1, every build of `gen` sees `0` and a directory
gen-env)
  base
  printf 'import G\ndef topVal : Nat := g\n' > T/Top.lean
  cat > lakefile.lean <<EOF
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules \`T]
target gen pkg : FilePath := do
  let out := pkg.dir / ".lake/gen/G.lean"
  Job.async do
    let flag ← IO.getEnv "LEAN_BACKTRACE"
    let dir ← IO.getEnv "LAKE_COMPILE_ENV_DIR"
    IO.FS.withFile "$PWD/../$NAME.genenv" .append fun h =>
      h.putStrLn s!"{flag.getD "unset"} {if dir.isSome then "set" else "unset"}"
    createParentDirs out
    IO.FS.writeFile out "import T.Edit\ndef g : Nat := editVal\n"
    return out
lean_lib G where
  srcDir := ".lake/gen"
  roots := #[\`G]
  needs := #[gen]
EOF
  prepare G -- T.Base T.Edit T.Spare
  rm -rf .lake/gen
  : > ../$NAME.genenv
  printf '+T.Top\n+T.Spare\n' > ../$NAME.roots
  graph ../$NAME.graph.json T.Top:G G:T.Edit T.Edit:T.Base,T.Spare T.Base: T.Spare:
  LEAN_BACKTRACE=1 test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json \
    --roots ../$NAME.roots --roots-graph ../$NAME.graph.json
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified'
  test_cmd cat ../$NAME.genenv
  test_cmd test "$(sort -u ../$NAME.genenv)" = '0 set'
  test_cmd test "$(wc -l < ../$NAME.genenv)" -ge 3
  ;;

# Case 138 (finding 2): the scope's traces are builds in the environment `verify` forces. The target `notes` fetches
# T.Edit's `.olean` when LEAN_BACKTRACE is 0 and T.Base's otherwise. Under a caller with LEAN_BACKTRACE=1 and with 0,
# `--scope T` traces `notes` to T.Edit alike, so T.Edit, on which `notes` (outside the scope) depends, is `unverified`
# in both, and the two records' traces agree. In a clean checkout the traces are cached by the toolchain too, and a
# cache of the earlier version (whose traces ran in the caller's environment) is not read
scope-env)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target notes pkg : Unit := do
  let full := (← IO.getEnv "LEAN_BACKTRACE") == some "0"
  let name := if full then `T.Edit else `T.Base
  let some m ← findModule? name | error s!"no module {name}"
  (← m.olean.fetch).mapM fun _ => do
    IO.FS.createDirAll pkg.buildDir
    IO.FS.writeFile (pkg.buildDir / "notes.out") (if full then "full" else "quiet")
EOF
  prepare T -- T.Base T.Edit T.Spare
  printf '.lake\n' > .gitignore
  init_git
  C=.lake/usage-imports/fetch-trace/$(git rev-parse HEAD)-$(sha256sum lakefile.lean | cut -c1-16).v2.json
  mkdir -p "$(dirname "$C")"
  printf '{"version": 2, "traces": {"@p/notes": {"modules": [["T", "Base"]]}}}\n' > "$C"
  for b in 1 0; do
    LEAN_BACKTRACE=$b test_status 1 usage-imports verify --manifest manifest.json --report report.json \
      --out ../$NAME.$b.json --scope T
    test_cmd $FIX vexpect ../$NAME.$b.json unverified 'T.Edit remove=unverified'
  done
  "$PY" - ../$NAME.1.json ../$NAME.0.json <<'EOF' || exit 1
import json, sys
a, b = (json.load(open(p))['scope']['traces'] for p in sys.argv[1:3])
key = lambda ts: [(t['spec'], t['modules'], t['error']) for t in ts]
print('TRACES', a, b)
assert key(a) == key(b), (a, b)
n = [t for t in a if t['spec'] == '@p/notes']
assert n and n[0]['error'] is None and not n[0]['cached'], a
assert [t for t in b if t['spec'] == '@p/notes'][0]['cached'], b
EOF
  ;;

# Case 139: T.Rand, which imports T.Base alone (outside T.Edit's cone), defines a random number. Its outputs differ
# between the baseline's two builds, every module being compiled in every build: a module whose outputs are not a
# function of its sources may depend on any edit through reads that no trace records, so T.Edit's proposal is
# `invalid` too, no round is built, and `apply` refuses the record
determinism-outside)
  base
  cat > T/Rand.lean <<'EOF'
import Lean
import T.Base
open Lean Elab Command in
run_cmd do
  let n ← IO.rand 0 1000000
  elabCommand (← `(def observed : Nat := $(quote n)))
EOF
  toml
  prepare T -- T.Base T.Edit T.Rand T.Spare
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid'
  rowReason verify.json T.Edit 'the outputs of T.Rand differ between two builds of the same sources'
  rexpect verify.json 'errors.0=null' 'rounds.0=null' 'determinism.differ.0.when=baseline' \
    'determinism.differ.0.name.1=Rand'
  applyRefused verify.json 'records that T.Rand differs between two builds of the same sources'
  ;;

# Case 140 (SpeedLead's review of 2f12418a916a, the sampling probe): V.W, outside T.Edit's import cone, links T's
# shared library (through T.Y) and reads T/Edit.lean as it compiles; its value is A, but B in its second compile and C
# from its sixth on once T.Edit's patch is written. The baseline's two builds differ in V.W (A, B), so every proposal
# is `invalid`, T.Edit's too, and `apply` refuses the record: a fresh build after it would have given C
sampling-noise)
  soLibs
  printf 'def q : Nat := 5\n' > V/Q.lean
  cat > V/W.lean <<EOF
import Lean
import T.Y
import V.Q
open Lean Elab Command in
run_cmd do
  let f : System.FilePath := "$PWD/../$NAME.count"
  let mut n := 0
  if (← IO.getEnv "LAKE_USAGE_CUTOFF") == some "false" then
    if ← f.pathExists then
      n := (← IO.FS.readFile f).trimAscii.copy.toNat!
    n := n + 1
    IO.FS.writeFile f (toString n)
  let s ← IO.FS.readFile "T/Edit.lean"
  let edit := !(s.splitOn "\n").contains "import T.Spare"
  let v := if n == 2 then "B" else if n ≥ 6 && edit then "C" else "A"
  elabCommand (← \`(def \$(mkIdent \`wVal) : String := \$(quote v)))
EOF
  test_run build T V
  MODS="T T.Base T.Edit T.Spare T.Y V.Q V.W"
  test_cmd $FIX chunk chunk.json $MODS
  test_cmd $FIX manifest manifest.json T.Edit,V.W $MODS
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  $LAKE usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json --report-only || true
  "$PY" - <<'EOF'
import json
r = json.load(open('report.json'))
for x in r['modules']:
    x['remove'] = {('T', 'Edit'): [['T', 'Spare']], ('V', 'W'): [['V', 'Q']]}.get(tuple(x['name']), [])
    x['replace'] = None
r['status'] = 'findings'
json.dump(r, open('report.json', 'w'), indent=1)
EOF
  rm -f ../$NAME.count
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T V
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid' 'V.W remove=invalid'
  rowReason verify.json T.Edit 'the outputs of V.W differ between two builds of the same sources'
  rexpect verify.json 'errors.0=null' 'determinism.differ.0.when=baseline' 'determinism.differ.0.name.1=W'
  applyRefused verify.json 'records that V.W differs between two builds of the same sources'
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Case 141, the sampling probe with V.W deterministic: V.W imports V.Q alone (outside T.Edit's import cone, and linked
# to no library of T) and reads T/Edit.lean as it compiles; its value is C once T.Edit's patch is written, else A.
# Lake's trace of V.W does not hold that read, so only a build that compiles every module of the build compiles V.W
# again in round 1: its `.olean` differs from the baseline's, names no candidate, and T.Edit, a group of one, is
# dropped. Each build compiles all five modules, and the record says so
sampling-reader)
  base
  mkdir -p V
  printf 'name = "p"\ndefaultTargets = ["T", "V"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
  printf '[[lean_lib]]\nname = "V"\nglobs = ["V.+"]\n' >> lakefile.toml
  printf 'def q : Nat := 5\n' > V/Q.lean
  cat > V/W.lean <<'EOF'
import Lean
import V.Q
open Lean Elab Command in
run_cmd do
  let s ← IO.FS.readFile "T/Edit.lean"
  let v := if (s.splitOn "\n").contains "import T.Spare" then "A" else "C"
  elabCommand (← `(def $(mkIdent `wVal) : String := $(quote v)))
EOF
  prepare T V -- T.Base T.Edit T.Spare V.Q V.W
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T V
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped'
  rowReason verify.json T.Edit 'round 1' 'the outputs of V.W differ'
  rexpect verify.json 'errors.0=null' 'determinism.differ.0=null' 'rounds.0.differ.0.name.1=W' \
    'baseline.compiled.0#5' 'baseline.compiled.1#5' 'rounds.0.compiled.0#5' 'rounds.0.compiled.1#5'
  test_status 0 usage-imports apply --verification verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

*)
  echo "unknown case $NAME"
  exit 1
  ;;
esac
