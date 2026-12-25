#!/usr/bin/env bash
# The closure readers cost O(1) per step of a loop over the closure (R8), and record what they recorded.
# Each reader module runs R passes of one accessor over every module of its closure, in one that imports Init (closure
# n1) and one that imports Lean (n2 > n1), with recording on, and logs the closure size, the reads, the time and the
# allocations (heartbeats). s = n2 / n1 is the ratio of the reads.
#  1. moduleIdxs[i]!: the time ratio is below 2s (about s when a read costs O(1), about s^2 when each read builds the
#     handles of the whole closure again), and the allocations per read do not grow with the closure (the handles are
#     built once per header and thread, lean_environment_module_idxs).
#  3. The modules question of a module that reads moduleIdxs once, of one that reads moduleIdxs[i]! for every module
#     three times, and of one that reads moduleNames once is one and the same row (recorded once, the first observation
#     kept); a module that reads importAllModules, and one that reads no module list, ask others (the controls that the
#     comparison can differ, and that the row comes from the read).
source ../common.sh
./clean.sh
mkdir -p work
cd work
identity=$(printf '0%.0s' $(seq 64))
# compile MOD: compiles MOD.lean with recording on, its messages to MOD.log
compile() {
  rm -f "$1.olean" "$1.qtrace" "$1.qcontrib"
  LEAN_PATH="$PWD" lean --root=. -o "$1.olean" --qtrace="$1.qtrace" --qcontrib="$1.qcontrib" \
    "--qtrace-identity=$identity" "$1.lean" > "$1.log" 2>&1 || { cat "$1.log"; return 1; }
}
# reader MOD IMPORT R EXPR: MOD.lean, which imports IMPORT and adds EXPR (of the module at position i) up over R passes
# of every module of its closure, and logs `COST n=<closure> reads=<reads> ns=<time> allocs=<heartbeats>`
reader() {
  cat > "$1.lean" <<EOF
import $2
open Lean Elab Command
#eval show CommandElabM Unit from do
  let env ← getEnv
  let n := env.header.moduleNames.size
  let h0 ← IO.getNumHeartbeats
  let t0 ← IO.monoNanosNow
  let mut acc := 0
  for _ in [0:$3] do
    for i in [0:n] do
      acc := acc + $4
  let t1 ← IO.monoNanosNow
  let h1 ← IO.getNumHeartbeats
  logInfo m!"COST n={n} reads={$3 * n} ns={t1 - t0} allocs={h1 - h0} acc={acc}"
EOF
}
# cost MOD: the COST fields of MOD.log as `n reads ns allocs`
cost() {
  local line
  line=$(grep -o 'COST n=[0-9]* reads=[0-9]* ns=[0-9]* allocs=[0-9]*' "$1.log" | tail -n 1)
  if [ -z "$line" ]; then
    echo "UNKNOWN: no COST line in $1.log" >&2
    cat "$1.log" >&2
    return 1
  fi
  echo "$line" | sed 's/[a-zA-Z]*=//g; s/COST //'
}
# row NAME R EXPR [ALLOCS]: the two readers of EXPR and their ratios; with ALLOCS, the allocations per read too
row() {
  local name=$1 r=$2 expr=$3 small big
  reader "${name}Init" Init "$r" "$expr" && compile "${name}Init" || return 1
  reader "${name}Lean" Lean "$r" "$expr" && compile "${name}Lean" || return 1
  small=$(cost "${name}Init") || return 1
  big=$(cost "${name}Lean") || return 1
  python3 - "$name" "${4:-}" $small $big <<'EOF'
import sys
name, allocs = sys.argv[1], sys.argv[2] == "allocs"
n1, r1, t1, a1, n2, r2, t2, a2 = map(int, sys.argv[3:])
if n2 <= n1 or t1 <= 0:
    print(f"UNKNOWN: {name}: closures {n1} and {n2}, time {t1} ns: no ratio")
    sys.exit(1)
s, ratio = r2 / r1, t2 / t1
print(f"{name}: closure {n1}: {r1} reads in {t1 / 1e6:.1f} ms, {a1} allocations; closure {n2}: {r2} reads in "
      f"{t2 / 1e6:.1f} ms, {a2} allocations; reads ratio {s:.2f}, time ratio {ratio:.2f} (fails at {2 * s:.2f})")
ok = ratio < 2 * s
if allocs:
    p1, p2 = a1 / r1, a2 / r2
    print(f"{name}: allocations per read {p1:.3f} and {p2:.3f} (fails at {p1 + 1:.3f}, a closure's handles being "
          f"{n1} or more)")
    ok = ok and p2 < p1 + 1
sys.exit(0 if ok else 1)
EOF
}
rc=0
row moduleIdxs "${MODULE_LIST_COST_R_IDXS:-200}" \
  '(if (env.header.moduleIdxs[i]!).module.isAnonymous then 0 else 1)' allocs || rc=1
row moduleData "${MODULE_LIST_COST_R_DATA:-1000}" '(env.header.moduleData[i]!).imports.size' || rc=1

# Row 3: the modules question's rows. These modules read nothing of the closure but what each names.
evalmod() {
  printf 'import Lean\nopen Lean Elab Command\n#eval show CommandElabM Unit from do\n  let env ← getEnv\n%s\n' "$2" \
    > "$1.lean"
}
evalmod once '  logInfo m!"{env.header.moduleIdxs.size}"'
evalmod loop '  let mut acc := 0
  for _ in [0:3] do
    let mut i := 0
    while i < env.header.moduleIdxs.size do
      acc := acc + (if (env.header.moduleIdxs[i]!).module.isAnonymous then 0 else 1)
      i := i + 1
  logInfo m!"{acc}"'
evalmod names '  logInfo m!"{env.header.moduleNames.size}"'
evalmod importAll '  logInfo m!"{env.header.importAllModules.size}"'
evalmod none '  logInfo m!"{env.mainModule}"'
for m in once loop names importAll none; do compile "$m" || rc=1; done
lean --run ../traces.lean once.qtrace loop.qtrace names.qtrace -- importAll.qtrace none.qtrace || rc=1
exit $rc
