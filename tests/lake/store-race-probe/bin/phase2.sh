#!/usr/bin/env bash
# phase2 (A): the detector's controls on racefix (LINUX-2856's fetch-everything lakefile, its program removed), and
# the same fixture at the release line's own timing, with the unmodified and the instrumented Lake.
set -u
cd /work/storerace-scratch
run () { echo "== $(date -u +%H:%M:%SZ) $*"; python3 -I bin/run.py "$@" 2>&1 | grep -E '^(REF|PRIME|rep|TOTALS|  tail)'; }
T="--fixture racefix --target facetFetches --cache off"
run --tc tc-instr $T --n 5 --tag p2-racefix-delay30 --env LAKE_STORE_RACE_DELAY_MS=30
run --tc tc-instr $T --n 5 --tag p2-racefix-delay30sf --env LAKE_STORE_RACE_DELAY_MS=30 --env LAKE_STORE_RACE_SINGLE_FLIGHT=1
run --tc tc-instr $T --n 20 --tag p2-racefix-nodelay
run --tc tc-instr $T --n 5 --tag p2-racefix-nodelaysf --env LAKE_STORE_RACE_SINGLE_FLIGHT=1
run --tc tc-plain $T --n 20 --tag p2-racefix-plain
echo "== $(date -u +%H:%M:%SZ) done"
