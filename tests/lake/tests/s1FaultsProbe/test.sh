#!/usr/bin/env bash
# Probe for S1Faults (LINUX-2693), never merged. vw_exported's fixture in state 0 and state 1: P's contribution rows of
# `pub`, P's parts (`probe.lean`), the questions IA2 and IA3 asked about `pub` and IA2's flags. Then seal_breach's IA
# with a body that touches nothing sealed: its record's `sealedRead`.
source ../common.sh
source ../usageFaults/cases.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export LAKE_ARTIFACT_CACHE=false
unset LAKE_USAGE_DECISIONS
rm -rf work
mkdir -p work/vw work/seal
cd work/vw
probe_state() {
  local l=$1
  LAKE_CACHE_DIR=$PWD/.probe-cache "$LAKE" build -v > "../build.$l.log" 2>&1 || { cat "../build.$l.log"; echo "PROBE $l: build failed"; }
  echo "== PROBE $l: P.qcontrib rows of pub"
  "$LAKE" usage dump .lake/build/lib/lean/T/P.qcontrib | grep -E ' pub ' || echo "UNKNOWN: no pub row in P.qcontrib"
  echo "== PROBE $l: P's parts"
  "$LAKE" env lean --run "$here/probe.lean" .lake/build/lib/lean/T/P.olean || echo "UNKNOWN: probe.lean failed"
  local m
  for m in IA2 IA3 IP; do
    echo "== PROBE $l: $m.qtrace"
    "$LAKE" usage dump ".lake/build/lib/lean/T/$m.qtrace" | grep -E '^flag|(const|resolve) pub( |$)' ||
      echo "UNKNOWN: no flag or pub question in $m.qtrace"
  done
}
vw_exported_s0
probe_state 0
vw_b_p '@[expose] '
vw_touch
probe_state 1
cd ../seal
jr_package; jr_a; jr_x ''
uf_w T/IA.lean 'module' 'public import Lean' 'import all Lean.Environment' 'public def ia : Nat := 1'
jr_b $'import T.IA\ndef b0 : Nat := x0'; jr_c
LAKE_CACHE_DIR=$PWD/.probe-cache LAKE_USAGE_DECISIONS=$PWD/../seal.dec "$LAKE" build -v > ../build.seal.log 2>&1 ||
  { cat ../build.seal.log; echo "PROBE seal: build failed"; }
echo "== PROBE seal: IA.qcontrib"
"$LAKE" usage dump .lake/build/lib/lean/T/IA.qcontrib | grep -E '^(sealedRead|sealedInternals|complete)' ||
  echo "UNKNOWN: no seal fields in IA.qcontrib"
echo "== PROBE seal: decisions"
python3 -c 'import json, sys
for l in open(sys.argv[1]):
    r = json.loads(l)
    print(r.get("module"), r.get("verdict"), r.get("rule"), r.get("provider"), r.get("detail"))' ../seal.dec ||
  echo "UNKNOWN: no decision lines"
echo "PROBE done"
