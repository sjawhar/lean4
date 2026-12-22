#!/usr/bin/env bash
# The heartbeat parity of the construct markers (LINUX-4034), outside ctest's glob of `test.sh`, because it needs an
# input a CI run does not have: BASE_TOOLCHAIN, a toolchain of the tree without the markers (a directory whose
# `bin/lean` is that toolchain's `lean`). `lean` on PATH is the toolchain under test, as for a test (ctest's
# `export ${TEST_VARS}`, or the toolchain's `bin` first on PATH). `probe.lean`'s five commands, elaborated with usage
# recording on (`probe.sh`), must count the same heartbeats under both: a marker that allocated a Lean object, or
# changed the code around it to allocate one, would change them. Without BASE_TOOLCHAIN, or with one that has no
# runnable `bin/lean` or whose probe prints no five counts, the comparison is UNKNOWN and the driver fails: a parity
# check that compared nothing is no pass. The instrument's controls, which need no base, are `test.sh`'s.
set -u
cd "$(dirname "$0")"
if [ -z "${BASE_TOOLCHAIN:-}" ]; then
  echo "CASE heartbeat_parity: UNKNOWN (no BASE_TOOLCHAIN to compare with)"; exit 1
fi
if ! "$BASE_TOOLCHAIN/bin/lean" --githash > /dev/null 2>&1; then
  echo "CASE heartbeat_parity: UNKNOWN (BASE_TOOLCHAIN=$BASE_TOOLCHAIN has no runnable bin/lean)"; exit 1
fi
echo "lean $(lean --githash), base $("$BASE_TOOLCHAIN/bin/lean" --githash)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
source ./probe.sh
probe lean new || { echo "CASE heartbeat_parity: UNKNOWN ($why)"; exit 1; }
probe "$BASE_TOOLCHAIN/bin/lean" base || { echo "CASE heartbeat_parity: UNKNOWN ($why)"; exit 1; }
if cmp -s "$work/new.txt" "$work/base.txt"; then
  echo "CASE heartbeat_parity: PASS"
else
  echo "CASE heartbeat_parity: FAIL"; diff "$work/base.txt" "$work/new.txt"; exit 1
fi
