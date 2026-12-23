#!/usr/bin/env bash
# A compile whose usage recorders' heap could not be reserved (LINUX-2693, LINUX-4034's c-heartbeats): `lean` records no
# reads, writes a `noskip` usage record whose `recorderHeapFailure` names the failure, and marks its sealed reads
# incomplete; the cutoff then keeps neither that module nor any module that imports it, directly or not, and each
# decision names the failure. The test-only `LEAN_USAGE_HEAP_RESERVE_TEST=4611686018427387904` (2^62 bytes, which the
# kernel refuses) forces the failure, set only for A's compiles. T.C imports T.B, which imports T.A, which imports T.Z;
# the edit changes a definition of Z that nothing reads, which the cutoff keeps A, B and C for when the reservation
# succeeds.
#
# Cases (CASES, default all):
#   failed    the knob on A's compiles in both builds: after the edit, A compiles (rule `noskip`, artifact `.usage`),
#             B and C compile (rule `sealed-reads-closure`, module A), each reason names the failure, and B's and C's
#             own records hold `recorderHeapFailure` null
#   reserved  control: the same without the knob keeps A, B and C
#   cache     `failed` once more in a fresh workspace that restores A from Lake's artifact cache: the restored `.usage`
#             still names the failure and is `noskip`, and after the edit B and C compile as in `failed`
#   silent    with recording off (no `--usage`, with `--reads`), a failed reservation changes nothing: no standard
#             error, and the `.olean`, `.ilean` and read record are those of a compile without the knob
#   reserve   (Linux) `lean` reserves the heap with recording on and off; Lake and an executable built by Lake reserve
#             nothing (their `VmSize`)
#   shifted   the reservation case on a test of the shifted list (LINUX-2693's heartbeat-shifted-46-md v1): T.S is
#             tests/elab/simpAutoUnfold.lean, whose commands 22:0, 25:0 and 32:0 shifted before the heap fix, with
#             `import T.Z ` put before its first line so that each command keeps its position, and T.I imports T.S.
#             In `hbon` (cutoff on) T.S compiles with the knob in both builds and T.I without it; `shok` builds the same
#             without the knob; `hbof` (cutoff off) compiles T.S with the knob and without it. Each compile gets
#             `LEAN_HEARTBEAT_REPORT=1` (`LAKE_LEAN_ENV`) and `-DElab.async=false`, and Lake holds each compile of T.S
#             before it publishes (`LAKE_TEST_HOLD_PUBLISH`) while the test keeps its `.hbreport`. Rows:
#               stderr      T.S's compile after the edit logs the failure on its standard error (its trace's log)
#               record      T.S's `.usage` has the version of `shok`'s, no reads (`shok`'s has some), `noskip`, the
#                           failure as `recorderHeapFailure`, and `sealedReadsComplete` false
#               reads       T.S's read record (`.reads.json`, Lake's verdict on it) is that of `shok`'s compile
#               heartbeats  c-heartbeats' rule (`hbrule.py`, as tests/elab/usageHeartbeatExact.lean has it) over that
#                           compile and two more in `hbon` against three with the knob in `hbof`, then twelve and
#                           twenty-four a side for a command that differs: each shifted command is compared and none
#                           differs
#               decision    after the edit T.S compiles (rule `noskip`, artifact `.usage`) and T.I compiles (rule
#                           `sealed-reads-closure`, module T.S), each reason naming the failure; T.I's record names none
#               verdict     `decidePure`, from the decision's answers (LAKE_USAGE_DECIDE_REPLAY) and from the gate's
#                           input (LAKE_USAGE_DECIDE_EAGER=buck), decides as Lake does, in `hbon` and in `shok`
#               keep        in `shok` the edit keeps T.S and T.I, so it is one that a keep passes (INVALID otherwise)
#               cutoff-off  in `hbof` the compile with the knob writes the `.olean`, `.ilean`, `.c`, read record and log
#                           (its messages and standard error) of the compile without it
# PLANT=complete (a control of the test): after A's second compile, the importer views of A's key are rewritten to say
# that its sealed reads are complete and no reservation failed (`plant_complete`); B and C are then kept, and `failed`
# must fail. In `shifted` it rewrites T.S's the same way, and T.I is then kept.
# HB_ARM (controls of `shifted`'s heartbeat row): `prefix` adds `LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1` and
# `LEAN_USAGE_HEAP_COMPILE_HEAP_TEST=1` to the knob on both sides, the pre-fix recorder kept on after the failure, and the
# row must fail on a shifted command; `heaponly` adds the fallback alone, today's recorder in the compile's arenas, and
# the row is reported with no required outcome. The recorders then run, so the record row reports T.S's reads.
source ../common.sh
./clean.sh
: "${CASES=failed reserved cache silent reserve shifted}"
: "${PLANT=}"
: "${HB_ARM=}"
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LEAN_USAGE_HEAP_RESERVE_TEST \
  LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST LEAN_USAGE_HEAP_COMPILE_HEAP_TEST LAKE_LEAN_ENV LEAN_HEARTBEAT_REPORT \
  LAKE_USAGE_DECIDE_REPLAY LAKE_USAGE_DECIDE_EAGER LAKE_TEST_HOLD_PUBLISH
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
REFUSE=4611686018427387904
WHY='recorder heap not reserved: '
LIB=.lake/build/lib/lean/T
# `shifted`: the test of the shifted list, its shifted commands by `.hbreport` key, and c-heartbeats' rule
SHIFTED_SRC=$(cd ../../../elab && pwd)/simpAutoUnfold.lean
SHIFTED_CMDS=("22:0 Lean.Parser.Command.declaration" "25:0 Lean.Parser.Command.declaration"
  "32:0 Lean.Parser.Command.declaration")
HBRULE=$PWD/hbrule.py
# the knob of `shifted`'s compiles of T.S, with the heartbeat row's control arm
KNOB=(LEAN_USAGE_HEAP_RESERVE_TEST=$REFUSE)
case $HB_ARM in
  '') ;;
  prefix) KNOB+=(LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1 LEAN_USAGE_HEAP_COMPILE_HEAP_TEST=1) ;;
  heaponly) KNOB+=(LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1) ;;
  *) echo "unknown HB_ARM $HB_ARM"; exit 1 ;;
esac
mkdir -p work && cd work
fails=0
fail() { echo "FAILURE: $*"; fails=$((fails + 1)); }

# pkg DIR: the package, state 0
pkg() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n\n[[lean_exe]]\nname = "vm"\nroot = "Vm"\n' \
    > "$1/lakefile.toml"
  printf 'def T.z := 1\ndef T.zUnused := 0\n' > "$1/T/Z.lean"
  printf 'import T.Z\ndef T.a := T.z + 1\n' > "$1/T/A.lean"
  printf 'import T.A\ndef T.b := T.a + 1\n' > "$1/T/B.lean"
  printf 'import T.B\ndef T.c := T.b + 1\n' > "$1/T/C.lean"
  # the size of the process's mappings, from /proc/self/status
  printf 'def main : IO Unit := do\n  for l in (← IO.FS.readFile "/proc/self/status").splitOn "\\n" do\n    if l.startsWith "VmSize:" then IO.println l\n' \
    > "$1/Vm.lean"
}
# edit DIR N: a new value of Z's unread definition
edit() { printf 'def T.z := 1\ndef T.zUnused := %s\n' "$2" > "$1/T/Z.lean"; }
# build DIR KNOB LOG: Z, then A (with the knob if KNOB), then the rest, the decisions of each step in LOG.decisions
build() {
  local knob=$2
  (cd "$1" && LAKE_USAGE_DECISIONS="$PWD/$3.d1" LAKE_USAGE_CUTOFF_TRACE=1 "$LAKE" build -v T.Z > "$3.1" 2>&1) || return 1
  (cd "$1" && if [ -n "$knob" ]; then export LEAN_USAGE_HEAP_RESERVE_TEST=$REFUSE; fi &&
    LAKE_USAGE_DECISIONS="$PWD/$3.d2" LAKE_USAGE_CUTOFF_TRACE=1 "$LAKE" build -v T.A > "$3.2" 2>&1) || return 1
  if [ "$PLANT" = complete ] && [ -n "$knob" ] && [ "${4:-}" = edited ]; then plant_complete "$1" A || return 1; fi
  (cd "$1" && LAKE_USAGE_DECISIONS="$PWD/$3.d3" LAKE_USAGE_CUTOFF_TRACE=1 "$LAKE" build -v T.C > "$3.3" 2>&1) || return 1
  cat "$1/$3.1" "$1/$3.2" "$1/$3.3" > "$1/$3"
  cat "$1/$3.d1" "$1/$3.d2" "$1/$3.d3" > "$1/$3.decisions" 2>/dev/null || true
}
# plant_complete DIR MOD: the importer views of MOD's key (the pack's part `w`, `doc/dev/usekey.md`) say that its sealed
# reads are complete and no reservation failed, and the key's `views` gives the digest and sizes of the views so written;
# INVALID if the views say neither
plant_complete() {
  local pack=$1/$LIB/$2.usepack
  if { usepack_part "$pack" k > "$1/$2.k.plant" && usepack_part "$pack" w > "$1/$2.w.plant"; } &&
    python3 - "$1/$2.k.plant" "$1/$2.w.plant" <<'PY' &&
import hashlib, json, re, sys
kf, wf = sys.argv[1], sys.argv[2]
key, views = open(kf, encoding='utf-8').read(), open(wf, 'rb').read()
ref = json.loads(key)['views']
n, m = ref['importer'], ref['importerE']
parts = [views[:n].decode()] + ([views[n:n + m].decode()] if m is not None else [])
if not all('"recorderHeapFailure":"' in p and '"sealedReadsComplete":false' in p for p in parts):
    sys.exit(f'{wf}: a view names no failed reservation, or marks its sealed reads complete')
parts = [re.sub(r',"recorderHeapFailure":"[^"]*"', '', p)
         .replace('"sealedReadsComplete":false', '"sealedReadsComplete":true').encode() for p in parts]
new = b''.join(parts)
ref = {'digest': hashlib.sha256(new).hexdigest()[:32], 'importer': len(parts[0]),
       'importerE': len(parts[1]) if m is not None else None}
key, k = re.subn(r'"views":\{[^}]*\}', lambda _: '"views":' + json.dumps(ref, separators=(',', ':')), key)
if k != 1: sys.exit(f'{kf}: no views reference')
open(kf, 'w', encoding='utf-8').write(key)
open(wf, 'wb').write(new)
PY
    usepack_set "$pack" w "$1/$2.w.plant" > /dev/null && usepack_set "$pack" k "$1/$2.k.plant" > /dev/null; then
    echo "PLANT=complete: $1's $2 key and views rewritten"
  else
    echo "INVALID: PLANT=complete did not apply to $1's $2"; fails=$((fails + 1)); return 1
  fi
}
# decision DIR LOG MOD: MOD's verdict records in LOG.decisions, one compact JSON object a line
decision() {
  python3 - "$1/$2.decisions" "$3" <<'PY'
import json, sys
path, mod = sys.argv[1], sys.argv[2]
for line in open(path):
    j = json.loads(line)
    if j.get('module') == mod.split('.'):
        s = json.dumps(j, separators=(',', ':'))
        if '"rule"' in s or 'upToDate' in s or '"keep"' in s:
            print(s)
PY
}
# compiled DIR LOG MOD / kept DIR LOG MOD: whether the build compiled MOD again or the cutoff kept it
compiled() { grep -qE "usage cutoff: decision $3: compile: " "$1/$2"; }
kept() { grep -qE "usage cutoff: decision $3: upToDate" "$1/$2"; }
reason() { grep -E "usage cutoff: decision $3: " "$1/$2" | tail -n 1; }
usage_field() { usepack_part "$1/$LIB/$2.usepack" u | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get(sys.argv[1])))' "$3"; }

# failed_checks DIR LOG: A compiled for its noskip record, B and C for A's incomplete record, each naming the failure
failed_checks() {
  local d=$1 log=$2 m
  for m in A B C; do echo "decision of T.$m: $(reason "$d" "$log" "T.$m")"; decision "$d" "$log" "T.$m"; done
  echo "A's builds on the recorder heap: $(grep -h "recorder heap" "$d"/*.log.2 | head -n 4 || echo none)"
  compiled "$d" "$log" T.A || fail "$log: T.A was not compiled again"
  reason "$d" "$log" T.A | grep -qF "its usage record is incomplete: $WHY" || fail "$log: T.A's reason does not name the failure"
  decision "$d" "$log" T.A | grep -q '"rule":"noskip"' || fail "$log: T.A's rule is not noskip"
  decision "$d" "$log" T.A | grep -q '"artifact":".usage"' || fail "$log: T.A's artifact is not .usage"
  for m in B C; do
    compiled "$d" "$log" "T.$m" || fail "$log: T.$m was not compiled again"
    reason "$d" "$log" "T.$m" | grep -qF "T.A, of its closure, has an incomplete usage record ($WHY" ||
      fail "$log: T.$m's reason does not name T.A's failure"
    decision "$d" "$log" "T.$m" | grep -q '"rule":"sealed-reads-closure"' || fail "$log: T.$m's rule is not sealed-reads-closure"
    decision "$d" "$log" "T.$m" | grep -q '"module":\["T","A"\]' || fail "$log: T.$m's refusal does not name T.A"
    [ "$(usage_field "$d" "$m" recorderHeapFailure)" = null ] || fail "$log: T.$m's own record names a failure"
  done
  case "$(usage_field "$d" A recorderHeapFailure)" in
    "\"$WHY"*) ;;
    *) fail "$log: T.A's record does not name the failure: $(usage_field "$d" A recorderHeapFailure)" ;;
  esac
  [ "$(usage_field "$d" A noskip)" = true ] || fail "$log: T.A's record is not noskip"
  [ "$(usage_field "$d" A sealedReadsComplete)" = false ] || fail "$log: T.A's sealed reads are marked complete"
}

# spkg DIR: `shifted`'s package, state 0: T.Z, T.S (the shifted test with `import T.Z ` before its first line), T.I
spkg() {
  rm -rf "$1"; mkdir -p "$1/T" "$1/hb"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nmoreLeanArgs = ["-DElab.async=false"]\n' \
    > "$1/lakefile.toml"
  printf 'def T.z := 1\ndef T.zUnused := 0\n' > "$1/T/Z.lean"
  { printf 'import T.Z '; cat "$SHIFTED_SRC"; } > "$1/T/S.lean"
  printf 'import T.S\ndef T.i := append [1] [2]\n' > "$1/T/I.lean"
}
# slake DIR CUTOFF LOG KNOB TARGET [KEEP]: `lake build -v TARGET` in DIR with the cutoff CUTOFF (1 or 0), its output in
# DIR/LOG and its decisions in DIR/LOG.d, with `KNOB` if KNOB is 1; with KEEP, T.S's compile is held before it publishes
# while its `.hbreport`, which `lean` writes beside the staged `.olean`, is copied to KEEP
slake() {
  local dir=$1 log=$3 target=$5 keep=${6:-} hold= pid staged= i
  local -a env=(LAKE_USAGE_CUTOFF="$2" LAKE_USAGE_DECISIONS="$PWD/$1/$3.d" LAKE_USAGE_CUTOFF_TRACE=1
    LAKE_USAGE_DECIDE_REPLAY=1 LAKE_USAGE_DECIDE_EAGER=buck LAKE_LEAN_ENV=LEAN_HEARTBEAT_REPORT LEAN_HEARTBEAT_REPORT=1)
  if [ "$4" = 1 ]; then env+=("${KNOB[@]}"); fi
  if [ -n "$keep" ]; then
    hold=$(mktemp -d "$PWD/hold.XXXXXX"); : > "$hold/T.S.hold"; env+=(LAKE_TEST_HOLD_PUBLISH="$hold")
  fi
  (cd "$dir" && env "${env[@]}" "$LAKE" build -v "$target" > "$log" 2>&1) &
  pid=$!
  if [ -n "$keep" ]; then
    for i in $(seq 3000); do
      staged=$(cat "$hold/T.S.staged" 2>/dev/null) || staged=
      case $staged in *.olean) break ;; esac
      kill -0 $pid 2>/dev/null || break
      sleep 0.1
    done
    case $staged in /*) ;; ?*) staged=$dir/$staged ;; esac
    case $staged in *.olean) cp "${staged%.olean}.hbreport" "$keep" || true ;; esac
    : > "$hold/T.S.go"
  fi
  wait $pid
}
# sbuild DIR KNOB LOG [edited [KEEP]]: in DIR with the cutoff on, Z, then T.S (with the knob if KNOB is 1, its
# `.hbreport` kept as KEEP), then T.I without it; the decisions of each step in LOG.decisions
sbuild() {
  slake "$1" 1 "$3.1" '' T.Z || return 1
  slake "$1" 1 "$3.2" "$2" T.S "${5:-}" || return 1
  if [ "$PLANT" = complete ] && [ "$2" = 1 ] && [ "${4:-}" = edited ]; then plant_complete "$1" S || return 1; fi
  slake "$1" 1 "$3.3" '' T.I || return 1
  cat "$1/$3.1" "$1/$3.2" "$1/$3.3" > "$1/$3"
  cat "$1/$3.1.d" "$1/$3.2.d" "$1/$3.3.d" > "$1/$3.decisions" 2>/dev/null || true
}
# hbcount DIR: the number of `.hbreport`s kept in DIR/hb
hbcount() { local f n=0; for f in "$1"/hb/*.hbreport; do if [ -e "$f" ]; then n=$((n + 1)); fi; done; echo $n; }
# hbcompile DIR CUTOFF: T.S compiled once more in DIR with the knob (its trace removed, so that Lake compiles it), its
# `.hbreport` kept as the next DIR/hb/N.hbreport
hbcompile() {
  local n
  n=$(( $(hbcount "$1") + 1 ))
  rm -f "$1/$LIB/S.trace"
  slake "$1" "$2" "hb$n.log" 1 T.S "$1/hb/$n.hbreport" && [ -s "$1/hb/$n.hbreport" ]
}
# usage_reads DIR MOD: the imported-read lists of MOD's `.usage` that are not empty, with their lengths
usage_reads() {
  usepack_part "$1/$LIB/$2.usepack" u | python3 -c 'import json, sys
j = json.load(sys.stdin)
keys = ["found", "foundE", "readDecls", "readDeclsE", "readHeaders", "readHeadersE", "readInstances", "readModules",
        "readModulesE", "readScopes", "readStates", "sealedReads", "specLookups", "used", "usedE"]
print(" ".join(f"{k}={len(j[k])}" for k in keys if j.get(k)))'
}
# trace_log FILE: the entries of a trace's log at level info and above, one JSON object a line
trace_log() {
  python3 -c 'import json, sys
for e in json.load(open(sys.argv[1])).get("log", []):
    if e.get("level") != "trace": print(json.dumps(e, sort_keys=True))' "$1"
}
# keep_outs DIR TO: T.S's outputs, read record and trace in DIR, copied to TO
keep_outs() {
  mkdir -p "$2"
  cp "$1/$LIB/S.olean" "$1/$LIB/S.ilean" "$1/$LIB/S.reads.json" "$1/$LIB/S.trace" "$1/.lake/build/ir/T/S.c" "$2/"
}
sfail() { fail "shifted $*"; }
sinvalid() { echo "INVALID: shifted $*"; fails=$((fails + 1)); }
# row_ok ROW BEFORE: ROW passed if no failure came after BEFORE
row_ok() { if [ "$fails" = "$2" ]; then echo "shifted $1: ok"; fi; }
# fields TAG N [SEP]: field N of each line of `$out` (`hbrule.py`'s output) whose first field is TAG; fields are
# separated by tabs, or by SEP
fields() { local sep=${3:-$'\t'}; printf '%s\n' "$out" | awk -F"$sep" -v t="$1" -v n="$2" '$1 == t {print $n}'; }

for case in $CASES; do
  echo "== case $case"
  case $case in
    failed|reserved)
      knob=; [ $case = failed ] && knob=1
      pkg $case
      build $case "$knob" s0.log || fail "$case: the first build failed"
      edit $case 1
      build $case "$knob" s1.log edited || fail "$case: the build after the edit failed"
      if [ $case = failed ]; then
        failed_checks $case s1.log
      else
        for m in A B C; do
          kept $case s1.log "T.$m" || fail "reserved: T.$m was not kept ($(reason $case s1.log "T.$m"))"
          [ "$(usage_field $case $m recorderHeapFailure)" = null ] || fail "reserved: T.$m's record names a failure"
        done
      fi ;;
    cache)
      export LAKE_CACHE_DIR="$PWD/cache-dir" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
      rm -rf cache-dir
      pkg cache1
      build cache1 1 s0.log || fail "cache: the first build failed"
      pkg cache
      build cache 1 r0.log || fail "cache: the restoring build failed"
      echo "restoring build of T.A:"; grep -E 'T\.A( |$|:)' cache/r0.log | grep -v '^\$' | head -n 8 || true
      if grep -qE '(Built|Building|Compiling) T\.A( |$)' cache/r0.log; then fail "cache: T.A was compiled, not restored"; fi
      case "$(usage_field cache A recorderHeapFailure)" in
        "\"$WHY"*) ;;
        *) fail "cache: the restored record of T.A does not name the failure" ;;
      esac
      [ "$(usage_field cache A noskip)" = true ] || fail "cache: the restored record of T.A is not noskip"
      edit cache 1
      build cache 1 s1.log edited || fail "cache: the build after the edit failed"
      failed_checks cache s1.log
      export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false ;;
    silent)
      # both compiles write the same paths, moved aside after each; a read record's `create` rows then differ only in
      # the created file's fingerprint (its time and inode), which the comparison leaves out
      # `knob` refuses the reservation; `both` also sets the test-only fallback, which acts only after a refusal and
      # only where recording is on
      rm -rf silent; mkdir -p silent/off silent/knob silent/both
      printf 'def s := 1\n' > silent/S.lean
      for v in off knob both; do
        (cd silent && rm -f S.olean S.ilean S.reads &&
          if [ $v != off ]; then export LEAN_USAGE_HEAP_RESERVE_TEST=$REFUSE; fi &&
          if [ $v = both ]; then export LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST=1; fi &&
          lean -o S.olean -i S.ilean --reads=S.reads S.lean > $v/out 2> $v/err && mv S.olean S.ilean S.reads $v/) ||
          fail "silent: lean failed ($v)"
      done
      for v in knob both; do
        [ ! -s silent/$v/err ] || fail "silent: standard error with recording off ($v): $(cat silent/$v/err)"
        [ ! -s silent/$v/out ] || fail "silent: standard output with recording off ($v)"
        for f in S.olean S.ilean; do
          cmp -s silent/off/$f silent/$v/$f || fail "silent: $f differs with recording off ($v)"
        done
        python3 - silent/off/S.reads silent/$v/S.reads <<'PY' || fail "silent: the read record differs with recording off ($v)"
import json, sys
def rows(p):
    j = json.load(open(p))
    j['reads'] = [r[:3] + ['', '', ''] + r[6:] if r[1] == 'create' else r for r in j['reads']]
    return j
a, b = rows(sys.argv[1]), rows(sys.argv[2])
if a != b:
    ra, rb = {tuple(r) for r in a['reads']}, {tuple(r) for r in b['reads']}
    print('only without the switches:', sorted(ra - rb)[:5]); print('only with them:', sorted(rb - ra)[:5])
    sys.exit(1)
PY
      done
      # the same compile with `--usage`: the line on standard error, and the record names the failure
      (cd silent && LEAN_USAGE_HEAP_RESERVE_TEST=$REFUSE lean -o U.olean --usage=U.usage S.lean > uout 2> uerr) ||
        fail "silent: lean --usage failed with the knob"
      echo "with --usage, standard error: $(cat silent/uerr)"
      grep -qF "$WHY" silent/uerr || fail "silent: no line on standard error with --usage and the knob"
      python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print("usage record:", j.get("recorderHeapFailure"), "noskip", j.get("noskip"))' \
        silent/U.usage || fail "silent: no usage record with --usage and the knob"
      grep -qF "\"recorderHeapFailure\":\"$WHY" silent/U.usage || fail "silent: the usage record does not name the failure" ;;
    reserve)
      if [ ! -r /proc/self/status ]; then echo "reserve: no /proc/self/status, skipped"; continue; fi
      big=$((60 * 1024 * 1024))  # kB: the heap's reservation is 64 GiB
      kib() { grep -o '[0-9]\+' | head -n 1; }
      pkg reserve
      printf '#eval do\n  for l in (← IO.FS.readFile "/proc/self/status").splitOn "\\n" do\n    if l.startsWith "VmSize:" then IO.println l\n' \
        > reserve/V.lean
      for v in on off; do
        u=; [ $v = on ] && u=--usage=V.usage
        n=$(cd reserve && lean -o V.olean $u V.lean | kib)
        echo "lean, recording $v: VmSize $n kB"
        [ -n "$n" ] && [ "$n" -ge $big ] || fail "reserve: lean with recording $v reserved no heap ($n kB)"
      done
      out=$(cd reserve && "$LAKE" env sh -c 'cat /proc/$PPID/comm; grep VmSize /proc/$PPID/status')
      echo "lake env: $out"
      echo "$out" | head -n 1 | grep -q lake || fail "reserve: the parent of the command is not lake ($out)"
      n=$(echo "$out" | tail -n 1 | kib)
      [ -n "$n" ] && [ "$n" -lt $big ] || fail "reserve: Lake reserved the heap ($n kB)"
      (cd reserve && "$LAKE" build vm > vm.log 2>&1) || fail "reserve: lake build vm failed"
      n=$(cd reserve && .lake/build/bin/vm | kib)
      echo "built executable: VmSize $n kB"
      [ -n "$n" ] && [ "$n" -lt $big ] || fail "reserve: the built executable reserved the heap ($n kB)" ;;
    shifted)
      echo "the test: $SHIFTED_SRC; its shifted commands: ${SHIFTED_CMDS[*]}; the knob: ${KNOB[*]}"
      # with the reservation working, the edit keeps T.S and T.I
      b=$fails
      spkg shok
      { sbuild shok '' s0.log && edit shok 1 && sbuild shok '' s1.log edited; } || sinvalid "keep: a build failed"
      for m in S I; do
        kept shok s1.log "T.$m" ||
          sinvalid "keep: with its reservation working, T.$m is not kept after the edit ($(reason shok s1.log "T.$m"))"
      done
      row_ok keep $b
      # the case: T.S with the knob in both builds, its compile after the edit held while its `.hbreport` is kept
      spkg hbon
      { sbuild hbon 1 s0.log && edit hbon 1 && sbuild hbon 1 s1.log edited hbon/hb/1.hbreport; } ||
        sinvalid "a build of the case failed"
      b=$fails
      for m in S I; do echo "decision of T.$m: $(reason hbon s1.log "T.$m")"; decision hbon s1.log "T.$m"; done
      if kept hbon s1.log T.S; then sfail "decision: T.S was kept after the import edit"
      elif ! compiled hbon s1.log T.S; then sinvalid "decision: after the edit T.S was neither compiled nor kept"
      else
        reason hbon s1.log T.S | grep -qF "its usage record is incomplete: $WHY" ||
          sfail "decision: T.S's reason does not name the failure"
        decision hbon s1.log T.S | grep -q '"rule":"noskip"' || sfail "decision: T.S's rule is not noskip"
        decision hbon s1.log T.S | grep -q '"artifact":".usage"' || sfail "decision: T.S's artifact is not .usage"
      fi
      if kept hbon s1.log T.I; then sfail "decision: T.I was kept after the import edit"
      elif ! compiled hbon s1.log T.I; then sinvalid "decision: after the edit T.I was neither compiled nor kept"
      else
        reason hbon s1.log T.I | grep -qF "T.S, of its closure, has an incomplete usage record ($WHY" ||
          sfail "decision: T.I's reason does not name T.S's failure"
        decision hbon s1.log T.I | grep -q '"rule":"sealed-reads-closure"' ||
          sfail "decision: T.I's rule is not sealed-reads-closure"
        decision hbon s1.log T.I | grep -q '"module":\["T","S"\]' || sfail "decision: T.I's refusal does not name T.S"
      fi
      [ "$(usage_field hbon I recorderHeapFailure)" = null ] || sfail "decision: T.I's own record names a failure"
      row_ok decision $b
      b=$fails
      for d in hbon shok; do
        for m in S I; do
          for c in replay eager eagerbare; do
            grep -qF "usage decide $c: T.$m: same" "$d/s1.log" || sfail "verdict: $d: decidePure ($c) does not decide \
T.$m as Lake does: $(grep -F "usage decide $c: T.$m:" "$d/s1.log" || echo 'no line')"
          done
        done
      done
      row_ok verdict $b
      b=$fails
      if [ -f hbon/$LIB/S.trace ]; then trace_log hbon/$LIB/S.trace > hbon/S.log.json; else : > hbon/S.log.json; fi
      echo "T.S's log after the edit: $(cat hbon/S.log.json)"
      grep -F 'stderr:' hbon/S.log.json | grep -qF "$WHY" || sfail "stderr: T.S's compile logged no failure on its standard error"
      row_ok stderr $b
      b=$fails
      echo "T.S's record: version $(usage_field hbon S version), noskip $(usage_field hbon S noskip), recorderHeapFailure \
$(usage_field hbon S recorderHeapFailure), sealedReadsComplete $(usage_field hbon S sealedReadsComplete), reads: \
'$(usage_reads hbon S)'; the record of shok's T.S: version $(usage_field shok S version), reads: '$(usage_reads shok S)'"
      v=$(usage_field hbon S version)
      { [ "$v" != null ] && [ "$v" = "$(usage_field shok S version)" ]; } ||
        sfail "record: T.S's record has version $v, not that of shok's"
      [ -n "$(usage_reads shok S)" ] || sinvalid "record: shok's record of T.S has no reads, so none here proves nothing"
      if [ -n "$(usage_reads hbon S)" ]; then
        if [ -n "$HB_ARM" ]; then echo "record: HB_ARM=$HB_ARM keeps the recorders on: T.S's reads $(usage_reads hbon S)"
        else sfail "record: T.S's record has reads: $(usage_reads hbon S)"; fi
      fi
      case "$(usage_field hbon S recorderHeapFailure)" in
        "\"$WHY"*) ;;
        *) sfail "record: T.S's record does not name the failure" ;;
      esac
      [ "$(usage_field hbon S noskip)" = true ] || sfail "record: T.S's record is not noskip"
      [ "$(usage_field hbon S sealedReadsComplete)" = false ] || sfail "record: T.S's sealed reads are marked complete"
      row_ok record $b
      b=$fails
      echo "T.S's read record: $(cat hbon/$LIB/S.reads.json); shok's: $(cat shok/$LIB/S.reads.json)"
      cmp -s hbon/$LIB/S.reads.json shok/$LIB/S.reads.json || sfail "reads: T.S's read record is not that of shok's T.S"
      row_ok reads $b
      # the side with recording off: T.S compiled with the knob and the cutoff off, then once without the knob
      b=$fails
      spkg hbof; edit hbof 1
      { slake hbof 0 z.log '' T.Z && slake hbof 0 hb1.log 1 T.S hbof/hb/1.hbreport && [ -s hbof/hb/1.hbreport ] &&
        keep_outs hbof hbof/knob; } || sinvalid "cutoff-off: the compile with the knob failed"
      while [ "$(hbcount hbof)" -lt 3 ]; do hbcompile hbof 0 || { sinvalid "heartbeats: a compile in hbof failed"; break; }; done
      { rm -f hbof/$LIB/S.trace && slake hbof 0 plain.log '' T.S && keep_outs hbof hbof/plain; } ||
        sinvalid "cutoff-off: the compile without the knob failed"
      for f in S.olean S.ilean S.c S.reads.json; do
        cmp -s hbof/knob/$f hbof/plain/$f || sfail "cutoff-off: T.S's $f differs with the knob"
      done
      trace_log hbof/knob/S.trace > hbof/knob.log.json || true
      trace_log hbof/plain/S.trace > hbof/plain.log.json || true
      echo "with the cutoff off, T.S's log with the knob: $(cat hbof/knob.log.json); without it: $(cat hbof/plain.log.json)"
      cmp -s hbof/knob.log.json hbof/plain.log.json || sfail "cutoff-off: T.S's log differs with the knob"
      row_ok cutoff-off $b
      # c-heartbeats' rule: T.S's compile after the edit and two more against three with recording off, then twelve and
      # twenty-four a side for a command that differs
      b=$fails
      python3 "$HBRULE" selftest || sinvalid "heartbeats: the rule's judgement fails its own check"
      if [ ! -s hbon/hb/1.hbreport ]; then sinvalid "heartbeats: no .hbreport of T.S's compile after the edit"
      else
        while [ "$(hbcount hbon)" -lt 3 ]; do
          hbcompile hbon 1 || { sinvalid "heartbeats: a compile in hbon failed"; break; }
        done
        args=(); for k in "${SHIFTED_CMDS[@]}"; do args+=("--shifted=$k"); done
        out=$(python3 "$HBRULE" judge hbof/hb hbon/hb 3 "${args[@]}") || sinvalid "heartbeats: the reports cannot be read"
        echo "$out"
        compared=$(fields COMPARED 2 ' ')
        unjudged=()
        while IFS=$'\t' read -r tag k off on; do
          if [ "$tag" = SHIFTED ] && { [ "$off" = - ] || [ "$on" = - ]; }; then unjudged+=("$k"); fi
        done <<< "$out"
        for k in ${unjudged[@]+"${unjudged[@]}"}; do
          sinvalid "heartbeats: the shifted command $k is not the same in each side's three compiles"
        done
        pending=(); while IFS= read -r k; do pending+=("$k"); done < <(fields PENDING 2)
        differ=()
        for m in 12 24; do
          [ ${#pending[@]} -gt 0 ] || break
          while [ "$(hbcount hbon)" -lt $m ]; do hbcompile hbon 1 || break; done
          while [ "$(hbcount hbof)" -lt $m ]; do hbcompile hbof 0 || break; done
          out=$(python3 "$HBRULE" judge hbof/hb hbon/hb $m "${pending[@]}") || sinvalid "heartbeats: $m reports cannot be read"
          echo "$out"
          while IFS= read -r t; do differ+=("$t"); done < <(fields DIFFER 3)
          pending=(); while IFS= read -r k; do pending+=("$k"); done < <(fields PENDING 2)
        done
        among=()
        for t in ${differ[@]+"${differ[@]}"}; do
          for k in "${SHIFTED_CMDS[@]}"; do case $t in "$k: "*) among+=("$t") ;; esac; done
        done
        text="${#differ[@]} differ: [$(IFS=';'; echo ${differ[@]+"${differ[*]}"})]; shifted among them: \
[$(IFS=';'; echo ${among[@]+"${among[*]}"})]"
        if [ ${#differ[@]} = 0 ]; then echo "heartbeats: $compared commands compared, each the same"
        elif [ "$HB_ARM" = heaponly ]; then echo "heartbeats, HB_ARM=heaponly (no required outcome): $text"
        else sfail "heartbeats: with the reservation refused alike, commands differ from recording off (HB_ARM=$HB_ARM): $text"
        fi
      fi
      if [ "$HB_ARM" != heaponly ]; then row_ok heartbeats $b; fi ;;
    *) fail "unknown case $case" ;;
  esac
done
[ $fails = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all cases passed: $CASES"
