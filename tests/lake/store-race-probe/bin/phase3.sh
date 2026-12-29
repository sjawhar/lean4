#!/usr/bin/env bash
# phase3: tc-instr2 (logs the thread of each creation). (1) which threads create keys in plain builds;
# (2) the remote path against the release line's fake service; (3) warm cache restores; (4) a build after an edit.
set -u
cd /work/storerace-scratch
run () { echo "== $(date -u +%H:%M:%SZ) $*"; python3 -I bin/run.py "$@" 2>&1 | grep -E '^(REF|PRIME|rep|TOTALS|  tail|  prime)'; }
D30="--env LAKE_STORE_RACE_DELAY_MS=30"
SF="--env LAKE_STORE_RACE_SINGLE_FLIGHT=1"
# (1) threads
for f in diamond twolibs precompile needsdyn; do run --tc tc-instr2 --fixture $f --n 3 --cache off --no-ref --tag p3-tids-$f; done
run --tc tc-instr2 --fixture racefix --target facetFetches --n 3 --cache off --no-ref --tag p3-tids-racefix
# (2) remote path
for f in diamond-nl twolibs-nl; do
  run --tc tc-instr2 --fixture $f --remote --n 5 --cache off --tag p3-remote-d30-$f $D30
  run --tc tc-instr2 --fixture $f --remote --n 5 --cache off --no-ref --tag p3-remote-d30sf-$f $D30 $SF
  run --tc tc-instr2 --fixture $f --remote --n 10 --cache off --no-ref --tag p3-remote-nodelay-$f
  run --tc tc-plain --fixture $f --remote --n 10 --cache off --tag p3-remote-plain-$f
  run --tc tc-instr2 --fixture $f --remote --n 3 --cache warm --tag p3-remote-warm-d30-$f $D30
done
# (3) warm cache, local, window forced
for f in diamond twolibs precompile; do run --tc tc-instr2 --fixture $f --n 3 --cache warm --tag p3-warm-d30-$f $D30; done
# (4) a build after an edit of the base module, window forced, cache off and on
run --tc tc-instr2 --fixture diamond --n 3 --cache off --no-ref --incr D/Base.lean --tag p3-incr-d30-diamond $D30
run --tc tc-instr2 --fixture diamond --n 3 --cache on --no-ref --incr D/Base.lean --tag p3-incr-d30on-diamond $D30
run --tc tc-instr2 --fixture twolibs --n 3 --cache off --no-ref --incr Shared/Core.lean --tag p3-incr-d30-twolibs $D30
run --tc tc-instr2 --fixture precompile --n 3 --cache off --no-ref --incr P/Base.lean --tag p3-incr-d30-precompile $D30
run --tc tc-instr2 --fixture diamond-nl --remote --n 3 --cache off --no-ref --incr D/Base.lean --tag p3-incr-d30-remote-diamond $D30
echo "== $(date -u +%H:%M:%SZ) done"
