#!/usr/bin/env bash
# Measurement only (never merged): where the time of a machcsl-shaped compile goes, with recording on and off.
#  KernelImage-shaped: KI.lean, N image-data definitions (each a UInt64 literal), and KIc.lean, N/4 definitions each
#  naming the one before (a reducible chain, so each command asks about an own declaration's entries).
#  EciReach-shaped: L.lean, N reducible definitions (compiled first, recording off); Eci.lean imports L and in a few
#  lines asks every one of L's definitions for its reducibility (N entry questions about one imported module's entries)
#  and elaborates a few terms over them.
# Each module is compiled with recording off and on (`--qtrace`, `--qcontrib`), with `-Dprofiler=true`; the log lines
# kept are the profiler's categories (`question records` is the trace writer) and the wall time.
source ../common.sh
./clean.sh
mkdir -p work
cd work
N=${MACH_PROFILE_N:-20000}
identity=$(printf '0%.0s' $(seq 64))
# prof MOD MODE: compiles MOD.lean with recording MODE (off or on) and prints its profile
prof() {
  local rec=() start end
  rm -f "$1.olean" "$1.ilean" "$1.qtrace" "$1.qcontrib"
  [ "$2" = on ] && rec=(--qtrace="$1.qtrace" --qcontrib="$1.qcontrib" "--qtrace-identity=$identity")
  start=$(date +%s%N)
  LEAN_PATH="$PWD" lean --root=. -o "$1.olean" "${rec[@]}" -Dprofiler=true -Dprofiler.threshold=0 "$1.lean" \
    > "$1.$2.log" 2>&1 || { tail -n 30 "$1.$2.log"; echo "PROFILE $1 $2: the compile failed"; return 1; }
  end=$(date +%s%N)
  echo "PROFILE $1 recording $2: wall $(( (end - start) / 1000000 )) ms"
  # the profiler's cumulative lines (`cumulative profiling times:` then `\t<category> <time>`), else every `took` line
  if grep -q 'cumulative profiling times' "$1.$2.log"; then
    sed -n '/cumulative profiling times/,$p' "$1.$2.log" | sed 's/^/  /'
  else
    grep -E ' took ' "$1.$2.log" | awk '{c[$1" "$2]++} END {for (k in c) print "  " k ": " c[k] " lines"}'
    grep -E '^question records took' "$1.$2.log" | sed 's/^/  /' | tail -n 3
  fi
}
gen() { python3 - "$@" <<'EOF'
import sys
kind, n = sys.argv[1], int(sys.argv[2])
if kind == "KI":
    print("\n".join(f"def img_{k} : UInt64 := 0x{(k * 0x9E3779B97F4A7C15) % 2**64:016x}" for k in range(n)))
elif kind == "KIc":
    print("@[reducible] def c_0 : Nat := 0")
    print("\n".join(f"@[reducible] def c_{k} : Nat := c_{k - 1} + 1" for k in range(1, n)))
elif kind == "L":
    print("\n".join(f"@[reducible] def r_{k} : Nat := {k}" for k in range(n)))
elif kind == "Eci":
    print("import L\nimport Lean\nopen Lean Elab Command Meta")
    print(f"""#eval show CommandElabM Unit from do
  let env ← getEnv
  let mut reducible := 0
  for k in [0:{n}] do
    if getReducibilityStatusCore env (Name.mkSimple s!"r_{{k}}") == .reducible then reducible := reducible + 1
  logInfo m!"reducible: {{reducible}}"
example : r_{n - 1} + r_0 = {n - 1} := rfl
example : r_{n // 2} = {n // 2} := by decide""")
EOF
}
gen KI "$N" > KI.lean
gen KIc $((N / 4)) > KIc.lean
gen L "$N" > L.lean
gen Eci "$N" > Eci.lean
rc=0
for m in KI KIc; do prof "$m" off || rc=1; prof "$m" on || rc=1; done
LEAN_PATH="$PWD" lean --root=. -o L.olean L.lean > L.log 2>&1 || { tail -n 30 L.log; exit 1; }
prof Eci off || rc=1
prof Eci on || rc=1
exit $rc
