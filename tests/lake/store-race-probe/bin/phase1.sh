#!/usr/bin/env bash
# phase1: on each fixture, the instrumented Lake with the window forced open (30 ms between miss and creation), then
# the same with the window closed (single flight), cache off. N reps each.
set -u
cd /work/storerace-scratch
N=${N:-5}
for f in diamond twolibs precompile needsdyn; do
  echo "== $(date -u +%H:%M:%SZ) $f delay30"
  python3 -I bin/run.py --tc tc-instr --fixture $f --n $N --cache off --tag p1-delay30-$f --env LAKE_STORE_RACE_DELAY_MS=30 2>&1 | grep -E '^(REF|rep|TOTALS|  tail)'
  echo "== $(date -u +%H:%M:%SZ) $f delay30+singleflight"
  python3 -I bin/run.py --tc tc-instr --fixture $f --n $N --cache off --tag p1-delay30sf-$f \
    --env LAKE_STORE_RACE_DELAY_MS=30 --env LAKE_STORE_RACE_SINGLE_FLIGHT=1 --timeout 300 2>&1 | grep -E '^(REF|rep|TOTALS|  tail)'
done
echo "== $(date -u +%H:%M:%SZ) done"
