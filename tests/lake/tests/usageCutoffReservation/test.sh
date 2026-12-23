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
# PLANT=complete (a control of the test): after A's second compile, the importer views of A's key are rewritten to say
# that its sealed reads are complete and no reservation failed (`plant_complete`); B and C are then kept, and `failed`
# must fail.
source ../common.sh
./clean.sh
: "${CASES=failed reserved cache silent reserve}"
: "${PLANT=}"
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LEAN_USAGE_HEAP_RESERVE_TEST \
  LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
REFUSE=4611686018427387904
WHY='recorder heap not reserved: '
LIB=.lake/build/lib/lean/T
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
    *) fail "unknown case $case" ;;
  esac
done
[ $fails = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all cases passed: $CASES"
