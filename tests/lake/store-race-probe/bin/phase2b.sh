#!/usr/bin/env bash
# phase2b (B): plain projects, plain `lake build`, at the release line's own timing. The unmodified Lake with the
# cache off (20), cold cache on (10) and warm cache (10, restores from a primed cache); the instrumented Lake with
# no delay and the cache off (10) for its store-level detector.
set -u
cd /work/storerace-scratch
run () { echo "== $(date -u +%H:%M:%SZ) $*"; python3 -I bin/run.py "$@" 2>&1 | grep -E '^(REF|PRIME|rep|TOTALS|  tail)'; }
for f in ${FIXTURES:-diamond twolibs precompile needsdyn}; do
  run --tc tc-plain --fixture $f --n 20 --cache off --tag p2b-plain-off-$f
  run --tc tc-plain --fixture $f --n 10 --cache on --tag p2b-plain-on-$f
  run --tc tc-plain --fixture $f --n 10 --cache warm --tag p2b-plain-warm-$f
  run --tc tc-instr --fixture $f --n 10 --cache off --tag p2b-instr-off-$f --no-ref
done
echo "== $(date -u +%H:%M:%SZ) done"
