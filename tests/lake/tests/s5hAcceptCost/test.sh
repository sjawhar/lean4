#!/usr/bin/env bash
source ../common.sh

# D9 (the trace writer costs time per question asked) for the local part of a statement question (C1 R4, field
# `sig`): module X declares N reducible definitions (each an own-table entry of `reducibilityCore`) and then N theorems,
# the k-th of which names the k-th definition, so each theorem's command asks one `const d<k> sig` question with a
# local part. The writer's time (`question records`, `-Dprofiler`) for N and for 4N: work that grows with the questions
# asked grows about 4 times; work that groups every own-table entry once per question grows about 16 times. The check
# fails at a ratio of 8 or more. Each size is compiled once, after one warm-up compile of the small size.

rm -rf work
mkdir -p work
cd work

# gen N: X.lean with N reducible definitions, then N theorems, each naming one of them.
gen() {
  local n=$1 i
  : > X.lean
  for ((i = 0; i < n; i++)); do echo "@[reducible] def d$i : Nat := $i" >> X.lean; done
  for ((i = 0; i < n; i++)); do echo "theorem t$i : d$i = d$i := rfl" >> X.lean; done
}

identity=$(printf '0%.0s' $(seq 64))

# writer_ms N: the milliseconds `lean` reports for `question records` compiling X.lean of size N with records on.
writer_ms() {
  gen "$1"
  rm -f X.olean X.qtrace X.qcontrib
  lean --root=. -o X.olean --qtrace=X.qtrace --qcontrib=X.qcontrib "--qtrace-identity=$identity" \
    -Dprofiler=true -Dprofiler.threshold=0 X.lean > "prof-$1.log" 2>&1 || { cat "prof-$1.log"; return 1; }
  local line
  line=$(grep -E '^question records took ' "prof-$1.log" | tail -n 1)
  if [ -z "$line" ]; then
    echo "UNKNOWN: no 'question records' line for N=$1" >&2
    cat "prof-$1.log" >&2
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

N=${S5H_COST_N:-500}
writer_ms "$N" > /dev/null  # warm-up
small=$(writer_ms "$N")
big=$(writer_ms $((4 * N)))
echo "question records: N=$N ${small} ms, N=$((4 * N)) ${big} ms"
python3 - "$small" "$big" <<'EOF'
import sys
small, big = map(float, sys.argv[1:3])
if small <= 0:
    print(f"UNKNOWN: the small size took {small} ms, no ratio")
    sys.exit(1)
r = big / small
print(f"ratio {r:.2f} (linear about 4, one pass of the own entries per question about 16; fails at 8)")
sys.exit(0 if r < 8 else 1)
EOF
