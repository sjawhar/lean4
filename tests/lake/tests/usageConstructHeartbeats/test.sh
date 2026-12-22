#!/usr/bin/env bash
# The instrument of the construct markers' heartbeat parity (LINUX-4034), the cases that need no other toolchain. The
# parity itself, the probe's counts against those of a toolchain of the tree without the markers, is `driver.sh`
# beside this file: it needs BASE_TOOLCHAIN, which a CI run does not have, so it is outside ctest's glob of `test.sh`.
# First, the instrument's absolute controls, from LINUX-2693's getter microprobe hbprobe-r4 (control/HbControl.lean, the
# probe LINUX-4034's c-heartbeats check names): compiled natively, `control.empty` must cost exactly 0 heartbeats per
# call and `control.small` (one constructor) exactly 1, so that the heartbeat counter this test reads counts one
# allocation as one; the per-call slope is the least-squares fit of the warm repeats (1 and 2) over N = 0 ... 10000.
# Then the probe control: `probe.lean`'s five commands, elaborated with usage recording on (`probe.sh`), print five
# counts, not all equal, so the instrument sees the work of each command.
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
source ./probe.sh
probe lean new || { echo "CASE heartbeat_probe_control: FAIL ($why)"; exit 1; }
echo "CASE heartbeat_probe_control: PASS"
