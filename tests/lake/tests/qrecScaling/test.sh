#!/usr/bin/env bash
# A recording compile's question records (the `.qtrace` and `.qcontrib` writers) scale near-linearly with the module:
# KI-shaped modules of N and 4N image-data definitions, recording on, spend at most 5 times as long in `question
# records` for 4N (quadratic writer work gives about 16 times).
source ../common.sh
./clean.sh
mkdir -p work
cd work
identity=$(printf '0%.0s' $(seq 64))
# qrec MOD N: MOD.lean with N definitions, compiled with recording on; prints its `question records` time in ms
qrec() {
  python3 -c 'import sys; n = int(sys.argv[1]); print("\n".join(f"def img_{k} : UInt64 := {k * 2654435761 % 2**64}" for k in range(n)))' "$2" > "$1.lean"
  LEAN_PATH="$PWD" lean --root=. -o "$1.olean" --qtrace="$1.qtrace" --qcontrib="$1.qcontrib" \
    "--qtrace-identity=$identity" -Dprofiler=true -Dprofiler.threshold=0 "$1.lean" > "$1.log" 2>&1 ||
    { tail -n 20 "$1.log"; return 1; }
  python3 - "$1.log" <<'EOF'
import re, sys
m = None
for line in open(sys.argv[1]):
    mm = re.match(r'\s*question records ([0-9.]+)(ms|s)\s*$', line)
    if mm:
        m = mm
if not m:
    print("UNKNOWN: no cumulative question records line", file=sys.stderr)
    sys.exit(1)
print(float(m.group(1)) * (1000 if m.group(2) == "s" else 1))
EOF
}
N=${QREC_SCALING_N:-5000}
small=$(qrec KIs "$N") || exit 1
big=$(qrec KIb $((4 * N))) || exit 1
python3 - "$N" "$small" "$big" <<'EOF'
import sys
n, small, big = int(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
r = big / small
print(f"question records: {n} definitions {small:.0f} ms, {4 * n} definitions {big:.0f} ms, ratio {r:.2f} (fails above 5)")
sys.exit(0 if r <= 5 else 1)
EOF
