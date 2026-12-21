#!/usr/bin/env bash
# The heartbeat parity of the construct markers (LINUX-4034): `probe.lean` elaborates fixed commands and prints the
# heartbeats of each, with usage recording on (`--usage`), so that the markers run. The counts must equal those of the
# base toolchain (BASE_TOOLCHAIN, a toolchain of the tree without the markers): a marker that allocated a Lean object,
# or changed the code around it to allocate one, would change them. The control: the probe's counts are not all equal
# to one another, so the instrument sees the work of each command, and a toolchain whose counts differ is reported.
# Without BASE_TOOLCHAIN the comparison is UNKNOWN and the test fails: a parity check that compared nothing is no pass.
# First, the instrument's absolute controls, from LINUX-2693's getter microprobe hbprobe-r4 (control/HbControl.lean, the
# probe LINUX-4034's c-heartbeats check names): compiled natively, `control.empty` must cost exactly 0 heartbeats per
# call and `control.small` (one constructor) exactly 1, so that the heartbeat counter this test reads counts one
# allocation as one; the per-call slope is the least-squares fit of the warm repeats (1 and 2) over N = 0 ... 10000.
set -u
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -r control "$work/control"
(cd "$work/control" && "${LAKE:-lake}" build hbcontrol > build.out 2>&1 && .lake/build/bin/hbcontrol > rows.txt) || {
  echo "CASE heartbeat_absolute_controls: FAIL (the control probe did not build or run)"
  cat "$work/control/build.out"; exit 1
}
python3 - "$work/control/rows.txt" <<'EOF' || exit 1
import sys
from fractions import Fraction
rows = [l.split() for l in open(sys.argv[1]) if l.strip()]
slopes, ok = {}, True
for path, want_slope, unit in (('control.empty', 0, 1), ('control.small', 1, 3)):
    pts = [(int(n), int(after) - int(before)) for p, n, r, before, after, chk in rows if p == path and r in ('1', '2')]
    # the checksum the probe's loop must return: sum over i = 1..n of (unit * i), 0 + i for empty, (i + i) + i for small
    bad = [l for l in rows if l[0] == path and int(l[5]) != unit * int(l[1]) * (int(l[1]) + 1) // 2]
    if len(pts) != 12 or bad:
        print(f"CASE heartbeat_absolute_controls: FAIL ({path}: {len(pts)} warm rows, checksum mismatches {bad[:2]})")
        sys.exit(1)
    mx = Fraction(sum(x for x, _ in pts), len(pts)); my = Fraction(sum(y for _, y in pts), len(pts))
    slope = sum((x - mx) * (y - my) for x, y in pts) / sum((x - mx) ** 2 for x, _ in pts)
    slopes[path] = slope
    print(f"{path}: {slope} heartbeats per call (wanted {want_slope})")
    ok = ok and slope == want_slope
diff = slopes['control.small'] - slopes['control.empty']
print(f"control.small - control.empty: {diff} heartbeats per call (stated: exactly 1)")
if ok and diff == 1:
    print("CASE heartbeat_absolute_controls: PASS")
else:
    print("CASE heartbeat_absolute_controls: FAIL"); sys.exit(1)
EOF
cp probe.lean "$work/Probe.lean"
probe() { # LEAN OUT: the heartbeat lines of the probe under LEAN, its whole output in OUT.out
  (cd "$work" && "$1" --root=. -o "Probe-$2.olean" --usage="Probe-$2.usage" Probe.lean) > "$work/$2.out" 2>&1
  grep -oE 'heartbeats [0-9]+' "$work/$2.out" > "$work/$2.txt"
}
probe lean new
echo "new:"; cat "$work/new.txt"
if [ "$(wc -l < "$work/new.txt")" -ne 5 ]; then
  echo "CASE heartbeat_probe: FAIL (the probe printed $(wc -l < "$work/new.txt") counts, not 5)"; cat "$work/new.out"
  exit 1
fi
if [ "$(sort -u "$work/new.txt" | wc -l)" -lt 2 ]; then
  echo "CASE heartbeat_probe_control: FAIL (every command counted the same)"; exit 1
fi
echo "CASE heartbeat_probe_control: PASS"
if [ -z "${BASE_TOOLCHAIN:-}" ]; then
  echo "CASE heartbeat_parity: UNKNOWN (no BASE_TOOLCHAIN to compare with)"; exit 1
fi
probe "$BASE_TOOLCHAIN/bin/lean" base
echo "base:"; cat "$work/base.txt"
if cmp -s "$work/new.txt" "$work/base.txt"; then
  echo "CASE heartbeat_parity: PASS"
else
  echo "CASE heartbeat_parity: FAIL"; diff "$work/base.txt" "$work/new.txt"; exit 1
fi
