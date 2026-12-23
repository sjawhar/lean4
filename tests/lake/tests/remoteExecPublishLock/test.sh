#!/usr/bin/env bash
# A service result's publication holds the module's publication lock through its save to the Lake cache
# (`Module.cacheRemoteOutputs`, LINUX-2693's architect, decision 1), and never across a request to the build service: a
# service that does not answer must not hold another build's publication of the same module. Service mode against the
# fake service. The package `P` holds the library `T`, whose `T.B` imports `T.A` (`../remoteExecStamp/fixture.sh`);
# two root packages, `R1` and `R2`, require it by path, so their builds share P's build directory but not a workspace
# lock (`.lake/build.lock`, which one tree's two builds would wait on first). Build 1 builds `T.A` from R1 on the service
# and is held at a step; build 2 compiles `T.A` from R2 here with the usage cutoff on (another trace), so it publishes
# the same module into the same build directory. Cases (CASES, default all):
#   cache-fetch  build 1 is held as `cacheRemoteOutputs` starts, after `fetchRemote`'s run wrote T.A's trace
#                (`LAKE_TEST_HOLD_DIR`, point `cache`): build 2 must still be waiting after HOLD_S seconds, and must end
#                once build 1 goes on (LOCKED), else NOT-LOCKED
#   hang         build 1's materialize of T.A's outputs does not answer (`FAKE_MATERIALIZE_HOLD`, which waits at most
#                30 s): build 2 must end within HOLD_S seconds while build 1 waits (FREE), else BLOCKED
#   hang-refetch build 1 is held as `cacheRemoteOutputs` starts (under the lock), T.A's `.olean` is replaced with other
#                bytes, and the fetch again that the save then makes does not answer: build 1 must fail within
#                `LAKE_REMOTE_EXEC_REFETCH_TIMEOUT` (5 s here) naming it, and build 2 must end within HOLD_S seconds of
#                the release (BOUNDED), else UNBOUNDED. Build 1 also builds `T.C`, which imports nothing, and whose run
#                is in flight (`FAKE_ANSWER_BARRIER`) while the fetch again times out: it must end `executed` with no
#                retry (the deadline is the request's alone, not the bridge's)
#   refetch-exit build 1 is held as `cacheRemoteOutputs` starts, T.A's `.olean` is replaced with other bytes, and the
#                save's fetch again answers at once: build 1 must succeed and end within 30 s of the release, though
#                its fetch again's deadline is 60 s (the deadline's watch keeps no process alive), else LINGERS
#   refetch-lost the same, with T.A's `.olean` blob gone from the service first: build 1 must fail with the integrity
#                error of the fetch again (no producer rerun under the lock), and the next build must run T.A again
#   stage-race   build 1 (on the service) is held in `Module.newStage` once its compile directory is made, before its
#                lock (point `stage`); build 2 compiles T.A here and sweeps the module's stale compile directories under
#                the publication lock, held if it finds one with no lock file (point `sweep`). If build 2 finds build
#                1's directory, build 1 goes on (takes its lock, fetches into it) before build 2's sweep acts: build 1's
#                live directory must survive and build 1 must publish T.A whole (SURVIVED), else REMOVED
#   nobuild-keep a local build with the usage cutoff on builds T.B, an unused edit of T.A and a build of T.A follow, and
#                T.B's lock file is removed; then `lake build --no-build T.B` keeps T.B by its usage and publishes
#                nothing: it must leave no `stage/T.B.lock` (LINUX-2371's architect: no build makes a module's lock
#                file unless it publishes that module)
#   nobuild-rejected the same, with T.B's `.ilean` changed, so that the keep's check of the outputs rejects it and the
#                `--no-build` build fails: it must leave no `stage/T.B.lock` either
#   promoted-miss T.A is built here (no service record) and its lock file removed; a build of T.B on the service then
#                promotes T.A, finds no other process's promotion of it in the Lake cache (`Module.restorePromoted?`),
#                and the promotion's materialize does not answer, so T.B compiles here: nothing publishes T.A, and the
#                build must leave no `stage/T.A.lock`
# After each case a build in service mode must succeed, so the two builds left a tree whose trace describes its
# outputs. A line `PUBLISH-LOCK[CASE]: OK|BAD|INVALID: ...` per case; the test fails unless each is OK.
source ../common.sh
./clean.sh
trap ./clean.sh EXIT
: "${CASES=cache-fetch hang hang-refetch refetch-exit refetch-lost stage-race nobuild-keep nobuild-rejected promoted-miss}" "${HOLD_S=20}"
if [ -z "${CASES// /}" ]; then echo "PUBLISH-LOCK-SUMMARY: FAIL: no case to run"; exit 2; fi

source ../remoteExecStamp/fixture.sh
export FAKE_CAS="$W/cas"

failed=()
result() {
  echo "PUBLISH-LOCK[$1]: $2"
  case $2 in OK*) ;; *) failed+=("$1") ;; esac
}

# ended PID SECONDS: whether the process PID ends within SECONDS
ended() {
  local n=0
  while [ $n -lt $(($2 * 10)) ]; do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

# second LABEL TREE: build 2, T.A compiled here with the usage cutoff on, in the background (pid in SECOND)
second() {
  echo "\$ lake -d $2 build T.A (here, the usage cutoff on)"
  env -u LAKE_REMOTE_EXEC LAKE_USAGE_CUTOFF=1 "$LAKE" -d "$2" build T.A > "$W/$1.out" 2>&1 &
  SECOND=$!
}

# shared DIR: the package DIR/P and its two roots DIR/R1 and DIR/R2 (`R1`, `R2`)
shared() {
  make_tree "$1/P"
  for r in R1 R2; do
    mkdir -p "$1/$r"
    printf 'name = "%s"\n[[require]]\nname = "stamp"\npath = "../P"\n' "$r" > "$1/$r/lakefile.toml"
  done
  R1="$1/R1" R2="$1/R2"
}

# settle LABEL TREE: a build in service mode after the case; returns its status
settle() {
  local rc=0
  build "$1" "$2" T.A || rc=$?
  return $rc
}

cache_fetch() {
  local c=cache-fetch T="$W/cache-fetch" hold="$W/cache-fetch.hold" first rc1=0 rc2=0 waited
  export LAKE_CACHE_DIR="$W/$c.cache"
  shared "$T"
  mkdir -p "$hold"
  touch "$hold/T.A.cache-hold"
  echo "\$ lake -d $R1 build T.A (on the service, held as its cacheRemoteOutputs starts)"
  LAKE_TEST_HOLD_DIR="$hold" FAKE_LOG="$W/$c-1.requests" "$LAKE" -d "$R1" build T.A > "$W/$c-1.out" 2>&1 &
  first=$!
  local n=0
  until [ -e "$hold/T.A.cache-held" ]; do
    if ! kill -0 "$first" 2>/dev/null || [ $n -ge 3000 ]; then break; fi
    sleep 0.1
    n=$((n + 1))
  done
  if [ ! -e "$hold/T.A.cache-held" ]; then
    touch "$hold/T.A.cache-go"
    wait "$first" 2>/dev/null || true
    cat "$W/$c-1.out"
    result "$c" "INVALID: build 1 did not reach cacheRemoteOutputs"
    return
  fi
  second "$c-2" "$R2"
  if ended "$SECOND" "$HOLD_S"; then waited=0; else waited=1; fi
  touch "$hold/T.A.cache-go"
  wait "$first" || rc1=$?
  wait "$SECOND" || rc2=$?
  echo "== build 1 (exit $rc1)"; cat "$W/$c-1.out"
  echo "== build 2 (exit $rc2)"; cat "$W/$c-2.out"
  local src=0
  settle "$c-after" "$R1" || src=$?
  if grep -q 'waiting for another Lake process building this workspace' "$W/$c-2.out"; then
    result "$c" "INVALID: build 2 waited on a workspace lock, not on the module's publication lock"
  elif [ "$rc1" -ne 0 ] || [ "$rc2" -ne 0 ]; then
    result "$c" "INVALID: build 1 exit $rc1, build 2 exit $rc2"
  elif [ "$waited" = 0 ]; then
    result "$c" "BAD: NOT-LOCKED: build 2 published T.A while build 1 was saving T.A's service outputs to the cache"
  elif [ "$src" -ne 0 ]; then
    result "$c" "BAD: the build after the case failed ($src)"
  else result "$c" "OK: LOCKED: build 2 waited for build 1's save to the cache, then published"
  fi
}

hang() {
  local c=hang T="$W/hang" first rc1=0 rc2=0 free
  export LAKE_CACHE_DIR="$W/$c.cache"
  shared "$T"
  rm -f "$W/$c.go" "$W/$c.go.held"
  echo "\$ lake -d $R1 build T.A (on the service, its materialize of T/A.olean does not answer)"
  FAKE_MATERIALIZE_HOLD="T/A.olean:$W/$c.go" FAKE_LOG="$W/$c-1.requests" "$LAKE" -d "$R1" build T.A \
    > "$W/$c-1.out" 2>&1 &
  first=$!
  local n=0
  until [ -e "$W/$c.go.held" ]; do
    if ! kill -0 "$first" 2>/dev/null || [ $n -ge 3000 ]; then break; fi
    sleep 0.1
    n=$((n + 1))
  done
  if [ ! -e "$W/$c.go.held" ]; then
    touch "$W/$c.go"
    wait "$first" 2>/dev/null || true
    cat "$W/$c-1.out"
    result "$c" "INVALID: build 1's materialize was not held"
    return
  fi
  second "$c-2" "$R2"
  if ended "$SECOND" "$HOLD_S"; then free=1; else free=0; fi
  touch "$W/$c.go"
  wait "$first" || rc1=$?
  wait "$SECOND" || rc2=$?
  echo "== build 1 (exit $rc1)"; cat "$W/$c-1.out"
  echo "== build 2 (exit $rc2)"; cat "$W/$c-2.out"
  local src=0
  settle "$c-after" "$R1" || src=$?
  if grep -q 'waiting for another Lake process building this workspace' "$W/$c-2.out"; then
    result "$c" "INVALID: build 2 waited on a workspace lock, not on the module's publication lock"
  elif [ "$free" = 0 ]; then
    result "$c" "BAD: BLOCKED: build 2 could not publish T.A while build 1's materialize did not answer"
  elif [ "$rc2" -ne 0 ]; then
    result "$c" "INVALID: build 2 failed ($rc2)"
  elif [ "$src" -ne 0 ]; then
    result "$c" "BAD: the build after the case failed ($src)"
  else result "$c" "OK: FREE: build 2 published T.A while build 1's materialize waited (build 1: exit $rc1)"
  fi
}

hang_refetch() {
  local c=hang-refetch T="$W/hang-refetch" hold="$W/hang-refetch.hold" first rc1=0 rc2=0 bounded
  export LAKE_CACHE_DIR="$W/$c.cache"
  shared "$T"
  printf '/-! A module that imports nothing. -/\ndef c : Nat := 3\n' > "$T/P/T/C.lean"
  mkdir -p "$hold"
  touch "$hold/T.A.cache-hold" "$W/$c.go"
  rm -f "$W/$c.barrier.ran" "$W/$c.barrier.answer"
  echo "\$ lake -d $R1 build T.A (on the service, held as its cacheRemoteOutputs starts; its fetch again hangs)"
  # The fake answers each request in a thread of its own (`FAKE_CONCURRENT`), as the bridge does: in order, T.C's
  # held answer would hold every later request of the connection, T.A's own included
  LAKE_TEST_HOLD_DIR="$hold" LAKE_REMOTE_EXEC_REFETCH_TIMEOUT=5 FAKE_MATERIALIZE_HOLD="T/A.olean:$W/$c.go" \
    FAKE_ANSWER_BARRIER="$W/$c.barrier" FAKE_ANSWER_BARRIER_TARGET=T.C LAKE_REMOTE_EXEC_LOG="$W/$c-1.jsonl" \
    FAKE_CONCURRENT=1 FAKE_LOG="$W/$c-1.requests" "$LAKE" -d "$R1" build T.A T.C > "$W/$c-1.out" 2>&1 &
  first=$!
  local n=0
  until [ -e "$hold/T.A.cache-held" ] && [ -e "$W/$c.barrier.ran" ]; do
    if ! kill -0 "$first" 2>/dev/null || [ $n -ge 3000 ]; then break; fi
    sleep 0.1
    n=$((n + 1))
  done
  if [ ! -e "$hold/T.A.cache-held" ] || [ ! -e "$W/$c.barrier.ran" ]; then
    touch "$hold/T.A.cache-go" "$W/$c.barrier.answer"
    wait "$first" 2>/dev/null || true
    cat "$W/$c-1.out"
    result "$c" "INVALID: build 1 did not reach cacheRemoteOutputs with T.C's run in flight"
    return
  fi
  # The fetch again of T.A's .olean waits for a marker that never comes (the fake waits at most 30 s)
  rm -f "$W/$c.go"
  chmod u+w "$T/P/$OUT/A.olean" 2>/dev/null || true
  printf 'other bytes' > "$T/P/$OUT/A.olean.other" && mv -f "$T/P/$OUT/A.olean.other" "$T/P/$OUT/A.olean"
  second "$c-2" "$R2"
  touch "$hold/T.A.cache-go"
  # T.C's run answers once the fetch again's deadline passed: when build 1 reports it, or 10 s after the release at
  # the latest (twice the deadline), well inside the fake's 30 s barrier limit
  n=0
  until grep -q 'LAKE_REMOTE_EXEC_REFETCH_TIMEOUT' "$W/$c-1.out" 2>/dev/null || [ $n -ge 100 ]; do
    sleep 0.1
    n=$((n + 1))
  done
  touch "$W/$c.barrier.answer"
  if ended "$SECOND" $((5 + HOLD_S)); then bounded=1; else bounded=0; fi
  wait "$first" || rc1=$?
  touch "$W/$c.go"
  wait "$SECOND" || rc2=$?
  echo "== build 1 (exit $rc1)"; cat "$W/$c-1.out"
  echo "== build 2 (exit $rc2)"; cat "$W/$c-2.out"
  local src=0
  settle "$c-after" "$R1" || src=$?
  if grep -q 'waiting for another Lake process building this workspace' "$W/$c-2.out"; then
    result "$c" "INVALID: build 2 waited on a workspace lock, not on the module's publication lock"
  elif [ "$bounded" = 0 ]; then
    result "$c" "BAD: UNBOUNDED: build 2 still waited $((5 + HOLD_S)) s after build 1's fetch again started"
  elif [ "$rc1" -eq 0 ] || ! grep -q 'within 5 s (LAKE_REMOTE_EXEC_REFETCH_TIMEOUT)' "$W/$c-1.out"; then
    result "$c" "INVALID: build 1 did not fail on the bound of its fetch again (exit $rc1)"
  elif ! "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$c-1.jsonl" --expect 'T.C:kind=lean,result=executed' \
      || ! grep -q 'lake: retries: 0' "$W/$c-1.out"; then
    result "$c" "BAD: T.C's run, in flight while the fetch again timed out, did not end executed with no retry"
  elif [ "$rc2" -ne 0 ]; then
    result "$c" "INVALID: build 2 failed ($rc2)"
  elif [ "$src" -ne 0 ]; then
    result "$c" "BAD: the build after the case failed ($src)"
  else result "$c" "OK: BOUNDED: build 1 failed on its fetch again's bound, T.C's run in flight ended executed, and build 2 then published T.A"
  fi
}

# refetch_quick CASE MODE: build 1 held at cacheRemoteOutputs' start, T.A's .olean replaced, then its fetch again either
# answers at once (exit) or finds the blob lost (lost)
refetch_quick() {
  local c=$1 mode=$2 T="$W/$1" hold="$W/$1.hold" first rc1=0 start elapsed
  export LAKE_CACHE_DIR="$W/$c.cache" FAKE_CAS="$W/$c-cas"
  shared "$T"
  mkdir -p "$hold"
  touch "$hold/T.A.cache-hold"
  echo "\$ lake -d $R1 build T.A (on the service, held as its cacheRemoteOutputs starts; fetch again: $mode)"
  LAKE_TEST_HOLD_DIR="$hold" LAKE_REMOTE_EXEC_REFETCH_TIMEOUT=60 FAKE_LOG="$W/$c-1.requests" \
    "$LAKE" -d "$R1" build T.A > "$W/$c-1.out" 2>&1 &
  first=$!
  local n=0
  until [ -e "$hold/T.A.cache-held" ]; do
    if ! kill -0 "$first" 2>/dev/null || [ $n -ge 3000 ]; then break; fi
    sleep 0.1
    n=$((n + 1))
  done
  if [ ! -e "$hold/T.A.cache-held" ]; then
    touch "$hold/T.A.cache-go"
    wait "$first" 2>/dev/null || true
    cat "$W/$c-1.out"
    result "$c" "INVALID: build 1 did not reach cacheRemoteOutputs"
    return
  fi
  if [ "$mode" = lost ]; then
    local sha
    sha=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["remote"]["outputs"]["olean"]["digest"].split("/")[0])' \
      "$T/P/$OUT/A.trace")
    rm -f "$FAKE_CAS/$sha"
  fi
  chmod u+w "$T/P/$OUT/A.olean" 2>/dev/null || true
  printf 'other bytes' > "$T/P/$OUT/A.olean.other" && mv -f "$T/P/$OUT/A.olean.other" "$T/P/$OUT/A.olean"
  start=$(date +%s)
  touch "$hold/T.A.cache-go"
  wait "$first" || rc1=$?
  elapsed=$(($(date +%s) - start))
  echo "== build 1 (exit $rc1, ${elapsed} s after the release)"; cat "$W/$c-1.out"
  local src=0
  settle "$c-after" "$R1" || src=$?
  if [ "$mode" = exit ]; then
    if [ "$rc1" -ne 0 ]; then result "$c" "INVALID: build 1 failed ($rc1)"
    elif [ "$elapsed" -ge 30 ]; then
      result "$c" "BAD: LINGERS: build 1 ended ${elapsed} s after the release, though its fetch again answered at once"
    elif [ "$src" -ne 0 ]; then result "$c" "BAD: the build after the case failed ($src)"
    else result "$c" "OK: build 1 ended ${elapsed} s after the release"
    fi
  else
    if [ "$rc1" -eq 0 ] || ! grep -q 'Lake could not fetch them again from the build service' "$W/$c-1.out"; then
      result "$c" "BAD: build 1 did not fail on the fetch again of a lost blob (exit $rc1)"
    elif [ "$src" -ne 0 ]; then result "$c" "BAD: the next build failed ($src)"
    elif ! grep -q '"target": "T.A"' "$W/$c-after.requests"; then
      result "$c" "BAD: the next build did not run T.A again"
    else result "$c" "OK: build 1 failed on the lost blob in ${elapsed} s, and the next build ran T.A again"
    fi
  fi
}

stage_race() {
  local c=stage-race T="$W/stage-race" h1="$W/stage-race.hold1" h2="$W/stage-race.hold2" first rc1=0 rc2=0 found=0
  export LAKE_CACHE_DIR="$W/$c.cache" FAKE_CAS="$W/$c-cas"
  shared "$T"
  mkdir -p "$h1" "$h2"
  touch "$h1/T.A.stage-hold" "$h2/T.A.sweep-hold"
  echo "\$ lake -d $R1 build T.A (on the service, held once its compile directory is made)"
  LAKE_TEST_HOLD_DIR="$h1" FAKE_LOG="$W/$c-1.requests" "$LAKE" -d "$R1" build T.A > "$W/$c-1.out" 2>&1 &
  first=$!
  local n=0
  until [ -e "$h1/T.A.stage-held" ]; do
    if ! kill -0 "$first" 2>/dev/null || [ $n -ge 3000 ]; then break; fi
    sleep 0.1
    n=$((n + 1))
  done
  if [ ! -e "$h1/T.A.stage-held" ]; then
    touch "$h1/T.A.stage-go"
    wait "$first" 2>/dev/null || true
    cat "$W/$c-1.out"
    result "$c" "INVALID: build 1 did not reach its compile directory"
    return
  fi
  echo "\$ lake -d $R2 build T.A (here, the usage cutoff on; held if its sweep finds a directory with no lock)"
  LAKE_TEST_HOLD_DIR="$h2" env -u LAKE_REMOTE_EXEC LAKE_USAGE_CUTOFF=1 "$LAKE" -d "$R2" build T.A > "$W/$c-2.out" 2>&1 &
  SECOND=$!
  n=0
  until [ -e "$h2/T.A.sweep-held" ]; do
    if ! kill -0 "$SECOND" 2>/dev/null || [ $n -ge 600 ]; then break; fi
    sleep 0.1
    n=$((n + 1))
  done
  [ -e "$h2/T.A.sweep-held" ] && found=1
  # Build 1 takes its lock and goes on; once its lock is in its directory, build 2's sweep acts
  touch "$h1/T.A.stage-go"
  n=0
  until ls "$T"/P/.lake/build/stage/T.A.*.tmp/.lock > /dev/null 2>&1 || [ $n -ge 300 ]; do sleep 0.1; n=$((n + 1)); done
  touch "$h2/T.A.sweep-go"
  wait "$first" || rc1=$?
  wait "$SECOND" || rc2=$?
  echo "== build 1 (exit $rc1)"; cat "$W/$c-1.out"
  echo "== build 2 (exit $rc2)"; cat "$W/$c-2.out"
  local src=0
  settle "$c-after" "$R1" || src=$?
  if [ "$found" = 1 ] && [ "$rc1" -ne 0 ]; then
    result "$c" "BAD: REMOVED: build 2's sweep took build 1's directory before its lock, and build 1 failed ($rc1)"
  elif [ "$found" = 1 ]; then
    result "$c" "BAD: REMOVED: build 2's sweep took build 1's directory, which had no lock yet, for a stale one"
  elif [ "$rc1" -ne 0 ] || [ "$rc2" -ne 0 ]; then
    result "$c" "INVALID: build 1 exit $rc1, build 2 exit $rc2"
  elif [ "$src" -ne 0 ]; then
    result "$c" "BAD: the build after the case failed ($src)"
  else result "$c" "OK: SURVIVED: build 2's sweep never saw build 1's directory without its lock, and build 1 published T.A"
  fi
}

# local_build LABEL TREE ARGS...: `lake ARGS` in TREE, here (no service), the usage cutoff on, no artifact cache (so no
# usage index restore); returns Lake's status
local_build() {
  local label=$1 tree=$2 rc=0
  shift 2
  echo "\$ lake -d $tree $* (here, the usage cutoff on)"
  env -u LAKE_REMOTE_EXEC LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=false "$LAKE" -d "$tree" "$@" > "$W/$label.out" 2>&1 \
    || rc=$?
  return $rc
}

# nobuild_keep CASE REJECT: the --no-build keep of T.B (REJECT 1: with T.B's .ilean changed, so the keep is rejected)
nobuild_keep() {
  local c=$1 reject=$2 T="$W/$1" rc=0
  export LAKE_CACHE_DIR="$W/$c.cache"
  make_tree "$T"
  if ! local_build "$c-1" "$T" build T.B; then cat "$W/$c-1.out"; result "$c" "INVALID: the first build failed"; return; fi
  printf '\n/-! Not used by `T.B`. -/\ndef unused : Nat := 7\n' >> "$T/T/A.lean"
  if ! local_build "$c-2" "$T" build T.A; then cat "$W/$c-2.out"; result "$c" "INVALID: the build of T.A failed"; return; fi
  rm -f "$T/.lake/build/stage/T.B.lock"
  if [ "$reject" = 1 ]; then
    # Not the .olean, whose bytes the decision binds (it would decide to compile before any keep): the keep's own check
    # of the outputs against the trace (`Module.keepOutputs?`) rejects the changed .ilean
    chmod u+w "$T/$OUT/B.ilean"
    printf 'x' >> "$T/$OUT/B.ilean"
  fi
  local_build "$c-3" "$T" build --no-build T.B || rc=$?
  cat "$W/$c-3.out"
  if [ "$reject" = 0 ] && [ "$rc" -ne 0 ]; then
    result "$c" "INVALID: the --no-build build did not keep T.B (exit $rc)"
  elif [ "$reject" = 1 ] && [ "$rc" -eq 0 ]; then
    result "$c" "INVALID: the --no-build build succeeded with T.B's changed .ilean"
  elif [ -e "$T/.lake/build/stage/T.B.lock" ]; then
    result "$c" "BAD: the --no-build build (exit $rc), which published nothing, made stage/T.B.lock"
  else result "$c" "OK: the --no-build build (exit $rc) made no stage/T.B.lock"
  fi
}

promoted_miss() {
  local c=promoted-miss T="$W/promoted-miss" rc=0
  export LAKE_CACHE_DIR="$W/$c.cache" FAKE_CAS="$W/$c-cas"
  make_tree "$T"
  # T.A built here, with the settings of the build after it (the usage cutoff off, the artifact cache on), so that its
  # trace, which holds no service record, is current then and T.A is not built again
  echo "\$ lake -d $T build T.A (here, the usage cutoff off)"
  if ! env -u LAKE_REMOTE_EXEC LAKE_ARTIFACT_CACHE=true LAKE_USAGE_CUTOFF=0 "$LAKE" -d "$T" build T.A > "$W/$c-1.out" 2>&1; then
    cat "$W/$c-1.out"; result "$c" "INVALID: the first build failed"; return
  fi
  rm -f "$T/.lake/build/stage/T.A.lock"
  echo "\$ lake -d $T build T.B (on the service; T.A's promotion's materialize does not answer)"
  LAKE_ARTIFACT_CACHE=true LAKE_USAGE_CUTOFF=0 LAKE_REMOTE_EXEC_FALLBACK=local \
    FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/T/A.olean FAKE_LOG="$W/$c-2.requests" \
    "$LAKE" -d "$T" build T.B > "$W/$c-2.out" 2>&1 || rc=$?
  cat "$W/$c-2.out"
  if [ "$rc" -ne 0 ]; then
    result "$c" "INVALID: the build of T.B failed ($rc)"
  elif ! grep -q '"target": "T.A"' "$W/$c-2.requests"; then
    result "$c" "INVALID: T.A was not promoted (no run of T.A)"
  elif grep -q 'Built T.A' "$W/$c-2.out" || ! grep -q '0 executed, 1 local;' "$W/$c-2.out"; then
    result "$c" "INVALID: T.A was built again (its run was its own compile, not a promotion)"
  elif [ -e "$T/.lake/build/stage/T.A.lock" ]; then
    result "$c" "BAD: the build, which published nothing of T.A, made stage/T.A.lock"
  else result "$c" "OK: T.A's promotion found nothing and published nothing, and made no stage/T.A.lock"
  fi
}

n=0
for c in $CASES; do
  case $c in
    cache-fetch) cache_fetch ;;
    hang) hang ;;
    hang-refetch) hang_refetch ;;
    refetch-exit) refetch_quick refetch-exit exit ;;
    refetch-lost) refetch_quick refetch-lost lost ;;
    stage-race) stage_race ;;
    nobuild-keep) nobuild_keep nobuild-keep 0 ;;
    nobuild-rejected) nobuild_keep nobuild-rejected 1 ;;
    promoted-miss) promoted_miss ;;
    *) result "$c" "INVALID: no such case"; continue ;;
  esac
  n=$((n + 1))
done
if [ "$n" -eq 0 ]; then echo "PUBLISH-LOCK-SUMMARY: FAIL: no case ran"; exit 2; fi
if [ "${#failed[@]}" -gt 0 ]; then echo "PUBLISH-LOCK-SUMMARY: FAIL: ${failed[*]} (of $n)"; exit 1; fi
echo "PUBLISH-LOCK-SUMMARY: PASS: $n cases"
