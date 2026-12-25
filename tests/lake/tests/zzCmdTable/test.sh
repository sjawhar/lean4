#!/usr/bin/env bash
# Probe (never merged): the command table's digest step (commandInfosOf) of a recording compile of a KI-shaped module
# of 20000 definitions, three times.
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d)
cd "$d"
python3 -c 'print("\n".join(f"def img_{k} : UInt64 := {k * 2654435761 % 2**64}" for k in range(20000)))' > KI.lean
for k in 1 2 3; do
  lean --root=. -o KI.olean --qtrace=KI.qtrace --qcontrib=KI.qcontrib "--qtrace-identity=$(printf '0%.0s' $(seq 64))" \
    KI.lean 2>&1 | grep -E '^QREC command table' || echo "no QREC line"
done
