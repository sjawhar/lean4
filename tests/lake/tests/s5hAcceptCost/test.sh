#!/usr/bin/env bash
source ../common.sh

# D9 (the trace writer costs time per question asked), two rows. Own entries, the local part of a declaration entry
# (C1 R4): module X declares N reducible definitions (each an own entry of `reducibilityCore`) and then N theorems, the
# k-th of which names the k-th definition, so each theorem's command asks its definition's questions, among them its
# `reducibilityCore` entry, whose local part the writer computes from the module's own entries (`localPart`). Imported
# entries: module L declares the N definitions and module M, which imports L, the N theorems, so each of M's commands
# asks about one of L's entries, which the writer answers from L's entries (`Closure.entryAnswer`). For each row the
# writer's time (`question records`, `-Dprofiler`) for N and for 4N: work that grows with the questions asked grows about
# 4 times; work that exports or groups every entry once per command or per question grows about 16 times. A row fails at
# a ratio of 8 or more. Each size is compiled once, after one warm-up compile of the small size. (S5h's version of this
# probe asks a `const d<k> sig` question, which S1 does not ask.)

rm -rf work
mkdir -p work
cd work

identity=$(printf '0%.0s' $(seq 64))

# ms_of LOG N: the milliseconds `lean` reported in LOG for `question records`.
ms_of() {
  local line
  line=$(grep -E '^question records took ' "$1" | tail -n 1)
  if [ -z "$line" ]; then
    echo "UNKNOWN: no 'question records' line in $1 (N=$2)" >&2
    cat "$1" >&2
    return 1
  fi
  # `took 1.23s` or `took 456ms`
  python3 - "$line" <<'EOF'
import re, sys
m = re.search(r'took ([0-9.]+)(ms|s)', sys.argv[1])
if not m:
    print(f"UNKNOWN: cannot read a time in {sys.argv[1]!r}", file=sys.stderr)
    sys.exit(1)
v = float(m.group(1)) * (1000 if m.group(2) == 's' else 1)
print(f"{v:.1f}")
EOF
}

# record MOD N: compiles MOD.lean with records on and prints its question-records time.
record() {
  rm -f "$1.olean" "$1.qtrace" "$1.qcontrib"
  LEAN_PATH="$PWD" lean --root=. -o "$1.olean" --qtrace="$1.qtrace" --qcontrib="$1.qcontrib" \
    "--qtrace-identity=$identity" -Dprofiler=true -Dprofiler.threshold=0 "$1.lean" > "prof-$1-$2.log" 2>&1 ||
    { cat "prof-$1-$2.log"; return 1; }
  ms_of "prof-$1-$2.log" "$2"
}

# Row 1, own entries: X.lean with N reducible definitions, then N theorems, each naming one of them.
own_ms() {
  local n=$1 i
  : > X.lean
  for ((i = 0; i < n; i++)); do echo "@[reducible] def d$i : Nat := $i" >> X.lean; done
  for ((i = 0; i < n; i++)); do echo "theorem t$i : d$i = d$i := rfl" >> X.lean; done
  record X "$n"
}

# Row 2, an imported module's entries: L.lean with N reducible definitions, compiled first; M.lean imports it and has
# N theorems, each naming one of them, so each of M's commands asks about one of L's `reducibilityCore` entries, whose
# answer the writer reads from L's entries (`Closure.entryAnswer`). Only M's time is measured.
import_ms() {
  local n=$1 i
  : > L.lean
  for ((i = 0; i < n; i++)); do echo "@[reducible] def d$i : Nat := $i" >> L.lean; done
  rm -f L.olean
  lean --root=. -o L.olean L.lean > "L-$n.log" 2>&1 || { cat "L-$n.log"; return 1; }
  echo "import L" > M.lean
  for ((i = 0; i < n; i++)); do echo "theorem t$i : d$i = d$i := rfl" >> M.lean; done
  record M "$n"
}

# row NAME FN: FN's time for N and for 4N, after one warm-up compile of N, and their ratio; 1 when it is 8 or more.
row() {
  local small big
  "$2" "$N" > /dev/null || return 1  # warm-up
  small=$("$2" "$N") || return 1
  big=$("$2" $((4 * N))) || return 1
  echo "$1: question records N=$N ${small} ms, N=$((4 * N)) ${big} ms"
  python3 - "$1" "$small" "$big" <<'EOF'
import sys
name, small, big = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
if small <= 0:
    print(f"UNKNOWN: {name}: the small size took {small} ms, no ratio")
    sys.exit(1)
r = big / small
print(f"{name}: ratio {r:.2f} (linear about 4, one pass of the entries per question about 16; fails at 8)")
sys.exit(0 if r < 8 else 1)
EOF
}

N=${S5H_COST_N:-500}
rc=0
row "own entries" own_ms || rc=1
row "imported entries" import_ms || rc=1
exit $rc
