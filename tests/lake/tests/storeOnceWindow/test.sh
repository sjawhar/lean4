#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

# LINUX-3839: each trial runs `run` (lakefile.lean) in a fresh build. The window that it probes, from a
# publication's release of the table's lock to its insert into the store, holds only runtime code, so no
# lakefile can stop a thread inside it. A trial orders the threads up to the last step; then an insert made
# outside the lock and the second request's read of the store under the lock race for the store's slot when
# the slot's hold ends, and nothing orders them (a ref's take and get spin and yield with no queue). The
# second request wins about half the trials, so `STORE_ONCE_WINDOW_TRIALS` trials (20 by default) miss such
# an insert with probability about 2^-trials. With the insert in the lock, no trial's outcome depends on
# that race. Each trial waits about 0.9 s in `run` besides Lake's start, and has 60 s.
trials=${STORE_ONCE_WINDOW_TRIALS:-20}

rm -rf work
copy_to_work lakefile.lean
failed=0
for i in $(seq 1 "$trials"); do
  export STORE_ONCE_GATE_DIR="$PWD/trial-$i"
  mkdir -p "$STORE_ONCE_GATE_DIR"
  log="produced.trial-$i.log"
  timeout 60 "$LAKE" build run >"$log" 2>&1
  rc=$?
  if [ "$rc" != 0 ] || ! grep -q 'window creations=1 ' "$log"; then
    cat "$log"
    echo "storeOnceWindow trial $i: fail (exit $rc)"
    failed=1
    break
  fi
done
[ "$failed" = 0 ] && echo "storeOnceWindow: $trials trials passed"
exit "$failed"
