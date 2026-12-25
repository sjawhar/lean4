#!/usr/bin/env bash
# `lake usage audit sample` audits the kept outputs as it finds them and writes nothing of the workspace: it compiles
# only in its scratch directory, and its build of the sampled modules' setups runs under `--no-build`. Package `aud`:
# A, B (imports A), C (imports B); a new module N, which A imports, keeps B and C (the question-trace demo's step 2).
# Untampered, the audit finds both the same. With one byte appended to B's kept `.ilean` (S5h's scenario 4,
# LINUX-2693): B differs in its `.ilean` alone; C, whose setup would need B built again, is not compared (UNKNOWN); the
# audit exits 1; and every output part under the build directory keeps its inode, modification time and size, B's
# `.ilean` its tampered bytes.
source ../common.sh
here=$(pwd)
rm -rf work
mkdir -p work/ws
ws=$here/work/ws
# With AUDIT_CACHE=1 (tests/lake/tests/usageAuditCache) the same rows run with Lake's artifact cache on, so the
# audit's `--no-build` builds meet outputs the cache could restore: they still write nothing of the workspace.
if [ "${AUDIT_CACHE:-}" = 1 ]; then
  mkdir -p "$here/work/cache"
  export LAKE_CACHE_DIR=$here/work/cache LAKE_ARTIFACT_CACHE=true
else
  export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
fi
fails=0
fail() {
  echo "FAILURE: $*"
  fails=$((fails + 1))
}
w() {
  local f=$ws/$1
  shift
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$@" > "$f"
}
build() {
  (cd "$ws" && "$LAKE" build -v) > "work/build$1.log" 2>&1 || { fail "build $1 exits non-zero"; tail -n 40 "work/build$1.log"; }
  sed -nE 's/^(trace: )?((Kept|Compiling) .*)/\2/p' "work/build$1.log"
}
# audit N [ARGS]: `lake usage audit sample --n 3 --seed 1 [ARGS]`, its output in work/auditN.out, its exit code in $rc
audit() {
  local n=$1
  shift
  rc=0
  (cd "$ws" && "$LAKE" usage audit sample --n 3 --seed 1 "$@") > "work/audit$n.out" 2>&1 || rc=$?
  echo "-- audit $n (exit $rc):"
  cat "work/audit$n.out"
}
# Every output part under the build directory, by inode, modification time (ns) and size
parts_stat() {
  (cd "$ws/.lake/build" && find . -path ./audit -prune -o -type f \( -name '*.olean' -o -name '*.olean.server' \
    -o -name '*.olean.private' -o -name '*.ilean' -o -name '*.ir' -o -name '*.ir.sig' -o -name '*.c' \) \
    -printf '%i %T@ %s %p\n' | LC_ALL=C sort)
}

w lakefile.toml 'name = "aud"' 'defaultTargets = ["Aud"]' '[[lean_lib]]' 'name = "Aud"' 'globs = ["Aud.+"]'
w Aud/A.lean 'module' 'public def Aud.twice (n : Nat) : Nat := n + n'
w Aud/B.lean 'module' 'public import Aud.A' 'public def Aud.b : Nat := Aud.twice 2'
w Aud/C.lean 'import Aud.B' 'def c : Nat := Aud.b + 1'
build 1
w Aud/N.lean 'module' 'public def Aud.unrelated : Nat := 7'
w Aud/A.lean 'module' 'public import Aud.N' 'public def Aud.twice (n : Nat) : Nat := n + n'
build 2
for m in B C; do
  if grep -qE "^(trace: )?Kept Aud\.$m " work/build2.log; then echo "PREMISE ok: build 2 kept Aud.$m"
  else fail "premise: build 2 did not keep Aud.$m"; fi
done

audit 0
[ "$rc" = 0 ] || fail "untampered: the audit exits $rc, not 0"
for m in B C; do grep -qx "audit: Aud.$m: same" work/audit0.out || fail "untampered: Aud.$m is not 'same'"; done
grep -qx 'audit: sampled 2 of 2 kept modules; 0 differ' work/audit0.out || fail "untampered: no '0 differ' summary"

ilean=$ws/.lake/build/lib/lean/Aud/B.ilean
if [ -f "$ilean" ]; then
  # a new file in its place: with the artifact cache on, the build's copy is read-only, and appending to a hard link
  # would change the cache's entry too
  { cat "$ilean"; printf 'x'; } > "$ilean.new" && rm -f "$ilean" && mv "$ilean.new" "$ilean"
  echo "planted: one byte appended to $ilean"
else
  fail "premise: no $ilean"
fi
tampered=$(sha256sum "$ilean" | cut -d' ' -f1)
before=$(parts_stat)
audit 1
after=$(parts_stat)
[ "$rc" = 1 ] || fail "tampered: the audit exits $rc, not 1"
grep -qx 'audit: Aud.B: differs: ilean' work/audit1.out || fail "tampered: Aud.B is not reported as differing in its ilean alone"
grep -qE '^audit: Aud\.C: UNKNOWN: ' work/audit1.out || fail "tampered: Aud.C, whose setup needs Aud.B built again, is not UNKNOWN"
grep -qx 'audit: sampled 2 of 2 kept modules; 1 differ; 1 not compared' work/audit1.out ||
  fail "tampered: no '1 differ; 1 not compared' summary"
if grep -q 'removed it' work/audit1.out; then fail "tampered: the audit's build removed an output of the workspace"; fi
if [ "$(sha256sum "$ilean" | cut -d' ' -f1)" = "$tampered" ]; then echo "EXPECT ok: B's .ilean holds the bytes the audit found"
else fail "tampered: B's .ilean no longer holds the bytes the audit found"; fi
if [ -z "$before" ]; then fail "UNKNOWN: no output part under .lake/build"
elif [ "$before" != "$after" ]; then
  fail "tampered: the audit changed output parts of the workspace:"
  diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | head -n 20
else echo "EXPECT ok: the audit left every output part untouched"; fi

audit 2 --json
[ "$rc" = 1 ] || fail "tampered, --json: the audit exits $rc, not 1"
if python3 -c 'import json, sys; a = json.load(open(sys.argv[1])); sys.exit(0 if (a["kept"], a["sampled"], a["differ"], a["unknown"]) == (2, 2, 1, 1) else 1)' \
  <(tail -n 1 work/audit2.out); then echo "EXPECT ok: --json gives kept 2, sampled 2, differ 1, unknown 1"
else fail "tampered, --json: not kept 2, sampled 2, differ 1, unknown 1"; fi

if [ $fails -gt 0 ]; then
  echo "FAILURE: $fails checks failed"
  exit 1
fi
echo "the audit compares the outputs it finds and writes nothing of the workspace"
