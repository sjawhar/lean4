#!/usr/bin/env bash
# The removal controls of the index keys (LINUX-4034, c-index items (1) and (7)), run by each `sN/test.sh`: every
# SLICES-th control of `SLICED_CASES` (cases.sh) from the SLICEth, or those `CASES` names. Each is a case of
# ../usageCutoffCompiled/treekeys.sh with test switches, run in that directory's harness, and `tk_ctl_expect` names what
# its run must show:
#   pass   the harness's line `CASE NAME: PASS` (its check names the layer that caught the change);
#   stale  the line `CASE NAME: FAIL`, with B kept (`Replayed T.B` in its state-1 build) and the harness's report that
#          the kept outputs differ from a fresh compile (its messages, a C file, or an `.olean`, `.ilean` or `.ir` file
#          against the clean build): the switches removed what keeps B correct.
# Ends with a line `CONTROL NAME: PASS ...` or `CONTROL NAME: FAIL ...` per control, and fails unless each met its
# expectation.
set -euo pipefail
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$dir/cases.sh"
source "$dir/../usageCutoffCompiled/treekeys.sh"

controls=${CASES:-}
if [ -z "$controls" ]; then
  i=0
  for c in $SLICED_CASES; do
    if [ -z "${SLICE:-}" ] || [ $((i % SLICES)) = $((SLICE - 1)) ]; then controls+=" $c"; fi
    i=$((i + 1))
  done
  # each control treekeys.sh defines is listed, so that a slice run covers it
  for c in "${!tk_ctl_expect[@]}"; do
    if [[ " $(echo $SLICED_CASES) " != *" $c "* ]]; then
      echo "FAILURE: control $c of treekeys.sh is not in cases.sh"
      exit 1
    fi
  done
fi
if [ -z "${controls// /}" ]; then
  echo "usageCutoffRemovalControls: UNKNOWN: no control to run"
  exit 1
fi

log=$PWD/controls.log
rc=0
(
  export CASES="$controls"
  source "$dir/../usageCutoffCompiled/harness.sh"
) > "$log" 2>&1 || rc=$?
echo "-- the harness's run of the controls (exit $rc); a stale control's FAILURE lines are its expected result:"
cat "$log"
echo "-- the controls:"
work=$PWD/work
n=0 bad=0
for c in $controls; do
  n=$((n + 1))
  expect=${tk_ctl_expect[$c]:-}
  verdict=$(sed -n "s/^CASE $c: \([A-Z]*\).*/\1/p" "$log")
  if [ -z "$expect" ]; then
    echo "CONTROL $c: FAIL: no control of treekeys.sh has this name"
    bad=1
  elif [ -z "$verdict" ]; then
    echo "CONTROL $c: FAIL: UNKNOWN, the harness printed no verdict for it"
    bad=1
  elif [ "$expect" = pass ] && [ "$verdict" = PASS ]; then
    echo "CONTROL $c: PASS (the case passes)"
  elif [ "$expect" = stale ] && [ "$verdict" = FAIL ]; then
    b1=$work/cut/$c.1.log
    if grep -q "^FAILURE: $c: state 0 does not build" "$log"; then
      echo "CONTROL $c: FAIL: state 0 does not build"
      bad=1
    elif ! [ -f "$b1" ] || ! grep -qE 'Replayed T\.B( |$)' "$b1" || grep -qE '(Building|Built) T\.B( |$)' "$b1"; then
      echo "CONTROL $c: FAIL: the case failed, but B was not kept ($b1)"
      bad=1
    elif ! grep -qE "^FAILURE: $c: .*(differs from a fresh build|differs from the fresh build's|differs from the clean cutoff-on build's)" "$log"; then
      echo "CONTROL $c: FAIL: B was kept, but its outputs equal a fresh compile's"
      bad=1
    else
      echo "CONTROL $c: PASS (B kept, stale: $(grep -cE "^FAILURE: $c: .*differs from" "$log") differences from the fresh compile)"
    fi
  else
    echo "CONTROL $c: FAIL: the run must show $expect, and the case ran $verdict"
    bad=1
  fi
done
if [ $bad = 0 ]; then
  echo "usageCutoffRemovalControls: PASS $n of $n controls"
else
  echo "usageCutoffRemovalControls: FAIL"
  exit 1
fi
