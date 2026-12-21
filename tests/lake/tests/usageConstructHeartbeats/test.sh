#!/usr/bin/env bash
# The heartbeat parity of the construct markers (LINUX-4034): `probe.lean` elaborates fixed commands and prints the
# heartbeats of each, with usage recording on (`--usage`), so that the markers run. The counts must equal those of the
# base toolchain (BASE_TOOLCHAIN, a toolchain of the tree without the markers): a marker that allocated a Lean object,
# or changed the code around it to allocate one, would change them. The control: the probe's counts are not all equal
# to one another, so the instrument sees the work of each command, and a toolchain whose counts differ is reported.
# Without BASE_TOOLCHAIN the comparison is UNKNOWN and the test fails: a parity check that compared nothing is no pass.
set -u
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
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
