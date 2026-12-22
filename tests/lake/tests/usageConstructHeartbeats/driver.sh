#!/usr/bin/env bash
# The heartbeat rule of usage recording (LINUX-4034), outside ctest's glob of `test.sh` because its report needs an
# input a CI run does not have. `lean` on PATH is the toolchain under test, as for a test (ctest's
# `export ${TEST_VARS}`, or the toolchain's `bin` first on PATH).
#
# The gate (`probe.sh`'s `gate`, which `test.sh` also runs): `probe.lean`'s five commands count the same heartbeats with
# usage recording on and off under the toolchain under test, with the instrument's control at exactly +1.
#
# The report, not gated: with BASE_TOOLCHAIN, a toolchain of the release before (a directory whose `bin/lean` is its
# `lean`), each command's heartbeats with recording on under it and under the toolchain under test, and the difference.
# Any change to the code a command runs (simp's, say) moves that figure, so it is a release-to-release figure, not a
# verdict. Without BASE_TOOLCHAIN, or with one whose probe prints no five counts, the report says so.
#
# HB_HEAD_PLANT=1 (a test switch) plants one counted allocation in each command under the toolchain under test alone,
# with recording on and off (`probe.lean`'s HB_PROBE_PLANT): a cost of the commands' own code, which the report must show
# and the gate must pass. The last line is `CASE heartbeat_parity: PASS ...` (exit 0), `... FAIL ...` or
# `... UNKNOWN ...` (exit 1).
set -u
cd "$(dirname "$0")"
echo "lean $(lean --githash)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
source ./probe.sh
head_env=()
[ "${HB_HEAD_PLANT:-}" = 1 ] && head_env=(HB_PROBE_PLANT=1)
if [ -z "${BASE_TOOLCHAIN:-}" ]; then
  echo "REPORT release-to-release: not reported (no BASE_TOOLCHAIN)"
elif ! "$BASE_TOOLCHAIN/bin/lean" --githash > /dev/null 2>&1; then
  echo "REPORT release-to-release: not reported (BASE_TOOLCHAIN=$BASE_TOOLCHAIN has no runnable bin/lean)"
elif ! probe "$BASE_TOOLCHAIN/bin/lean" base on || ! probe lean head on "${head_env[@]}"; then
  echo "REPORT release-to-release: not reported ($why)"
else
  # the heads' counts minus the base's, per command: a figure for the release notes, not a verdict
  echo "REPORT release-to-release (base $("$BASE_TOOLCHAIN/bin/lean" --githash)): base $(tr '\n' ' ' < "$work/base.txt")\
head $(tr '\n' ' ' < "$work/head.txt")difference $(paste "$work/head.txt" "$work/base.txt" | awk '{printf "%+d ", $1 - $2}')"
fi
gate lean "${head_env[@]}"
