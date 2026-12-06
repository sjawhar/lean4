#!/usr/bin/env bash
source ../common.sh
# LINUX-2683, row D, form D1: in service mode, a module's waits for its `run` answer, for its `materialize` answer and
# for a build slot to hash and cache the answer hold no worker of Lean's task pool. A wait that lends its worker
# (`IO.wait`) makes the pool start a thread that stays to the end of the build with its allocator heap, so Lake's
# threads and anonymous memory grow with the modules that wait at once.
#
# Each case (`run`, `materialize`, `slot`) makes every module of a package of N independent modules wait in one of the
# three places, in a service-mode build against ../remoteExec/fake_lean_remote.py run under peak_rss.py. Per build it
# prints (a) Lake's highest thread count and checks (e) that count, (c) the fake's highest count in flight of the case's
# wait (the fix must not narrow it) and (d) the wall time; from N1 to N2 modules, (b) the slope of Lake's peak anonymous
# memory. Each case runs again at N2 with the usage cutoff on and with a writable artifact cache, which add per-module
# work and waits; to keep within the suite's time these variants check only the per-build bounds (e) and (c), and the
# slope is read in the base variant. The `failfast` case checks that a failure under --fail-fast, while the other
# modules wait, ends the build in time and leaves the package buildable.
#
# The read broker's wait has no case here: form D1 leaves that wait as it is, still lending its worker.

if [ "$(uname)" != Linux ]; then
  echo "SKIP: remoteExecMemory reads /proc"
  exit 0
fi

./clean.sh
PYTHON="${PYTHON:-python3}"
TEST_DIR=$(pwd)
WORK="$TEST_DIR/work"; mkdir -p "$WORK"
# No __pycache__ in the source tree
export PYTHONDONTWRITEBYTECODE=1
# Settings that change what is measured; `LAKE_REMOTE_EXEC_SKIP_CACHE` would make the fake run every action at once
unset LAKE_USAGE_CUTOFF LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_REMOTE_EXEC_SKIP_CACHE \
  LAKE_TASK_POOL_SPAWN_DELAY_US

# The two workers and two build slots of an issue pod
export LEAN_NUM_THREADS=2
N1=128 N2=512
# (e), from the plan: the pool's workers, a few threads of Lake's own, and the workers that Lake's other blocking
# waits start when no worker is idle (a worker never exits)
THREADS_BOUND=$((LEAN_NUM_THREADS + 16))
# Bounds and references, each read from the environment if set there. A case's slope bound (KiB per module) is the
# geometric mean of the medians of its slope over six pool-Job runs without the change and six with it; a reference
# is the median of the six runs without the change.
RUN_SLOPE_BOUND_KIB=${RUN_SLOPE_BOUND_KIB:-90.4}
RUN_INFLIGHT_REF_128=${RUN_INFLIGHT_REF_128:-128}
RUN_INFLIGHT_REF_512=${RUN_INFLIGHT_REF_512:-298}
RUN_WALL_REF_S_128=${RUN_WALL_REF_S_128:-1.572}
RUN_WALL_REF_S_512=${RUN_WALL_REF_S_512:-2.902}
RUN_CUTOFF_INFLIGHT_REF_512=${RUN_CUTOFF_INFLIGHT_REF_512:-296}
RUN_CACHE_INFLIGHT_REF_512=${RUN_CACHE_INFLIGHT_REF_512:-298}
MATERIALIZE_SLOPE_BOUND_KIB=${MATERIALIZE_SLOPE_BOUND_KIB:-100.0}
MATERIALIZE_INFLIGHT_REF_128=${MATERIALIZE_INFLIGHT_REF_128:-128}
MATERIALIZE_INFLIGHT_REF_512=${MATERIALIZE_INFLIGHT_REF_512:-296}
MATERIALIZE_WALL_REF_S_128=${MATERIALIZE_WALL_REF_S_128:-1.572}
MATERIALIZE_WALL_REF_S_512=${MATERIALIZE_WALL_REF_S_512:-2.911}
MATERIALIZE_CUTOFF_INFLIGHT_REF_512=${MATERIALIZE_CUTOFF_INFLIGHT_REF_512:-294}
MATERIALIZE_CACHE_INFLIGHT_REF_512=${MATERIALIZE_CACHE_INFLIGHT_REF_512:-297}
SLOT_SLOPE_BOUND_KIB=${SLOT_SLOPE_BOUND_KIB:-139.2}
SLOT_INFLIGHT_REF_128=${SLOT_INFLIGHT_REF_128:-128}
SLOT_INFLIGHT_REF_512=${SLOT_INFLIGHT_REF_512:-512}
SLOT_WALL_REF_S_128=${SLOT_WALL_REF_S_128:-0.726}
SLOT_WALL_REF_S_512=${SLOT_WALL_REF_S_512:-2.418}
SLOT_CUTOFF_INFLIGHT_REF_512=${SLOT_CUTOFF_INFLIGHT_REF_512:-512}
SLOT_CACHE_INFLIGHT_REF_512=${SLOT_CACHE_INFLIGHT_REF_512:-512}
for v in THREADS_BOUND \
    {RUN,MATERIALIZE,SLOT}_{SLOPE_BOUND_KIB,INFLIGHT_REF_$N1,INFLIGHT_REF_$N2,WALL_REF_S_$N1,WALL_REF_S_$N2} \
    {RUN,MATERIALIZE,SLOT}_{CUTOFF,CACHE}_INFLIGHT_REF_$N2; do
  echo "remoteExecMemory: $v=${!v}"
done

# A module that the service fails fails the build; none is compiled on this machine
export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail
export LAKE_REMOTE_EXEC_CLIENT="$TEST_DIR/../remoteExec/fake_lean_remote.py" FAKE_CAS="$WORK/cas"
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"

# peak_rss.py's own tests first, so that the cases test Lake and not it
test_cmd "$PYTHON" -m unittest

failures=0
# check LABEL VALUE OP BOUND WHY: prints VALUE OP BOUND (OP `<=` or `>=`) with where BOUND comes from, and counts a
# failure unless it holds
check() {
  local label=$1 value=$2 op=$3 bound=$4 why=$5 verdict=ok
  if ! awk -v v="$value" -v b="$bound" -v op="$op" \
      'BEGIN { exit !(op == "<=" ? (v + 0 <= b + 0) : (v + 0 >= b + 0)) }'; then
    verdict=FAIL; failures=$((failures + 1))
  fi
  echo "remoteExecMemory: $label=$value $op $bound ($why): $verdict"
}
# scaled X F: X times F
scaled() { awk -v x="$1" -v f="$2" 'BEGIN { print x * f }'; }
# field FILE KEY: KEY's value in peak_rss.py's JSON line in FILE
field() { "$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }
# variant_env VARIANT: the settings of VARIANT (base, cutoff or cache), as VAR=VALUE words
variant_env() {
  case $1 in
    cutoff) echo LAKE_USAGE_CUTOFF=1 ;;
    cache) echo LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true ;;
  esac
}

# seed VARIANT: a build of the N2 package in VARIANT through the fake, one action at a time (FAKE_CONCURRENT unset, so
# that at most one `lean` runs at once), fills the fake's action cache with the variant's actions. Every module of a
# package below is one of the seed's, so the fake runs no `lean` while a case is measured.
seed() {
  local variant=$1 dir="$WORK/seed-$1"
  "$PYTHON" "$TEST_DIR/gen.py" "$dir" "$N2"
  echo "\$ lake -d work/seed-$variant build Mx"
  env LAKE_CACHE_DIR="$dir.cache" $(variant_env "$variant") "$LAKE" -d "$dir" build Mx > "$dir.log" 2>&1 || {
    tail -n 40 "$dir.log"; echo "remoteExecMemory: the $variant seed build failed"; exit 1; }
  match_pat "lake: remote: ok; [0-9]+ cached \(0 from manifest\), [0-9]+ executed, 0 local;" "$dir.log"
}

# start_build DIR VAR=VALUE...: starts `lake build Mx` of the package DIR in service mode under peak_rss.py, with a new
# Lake cache, concurrent answers and the settings VAR=VALUE; peak_rss.py's JSON line goes to DIR.json, Lake's output to
# DIR.log, and build_pid is its process
start_build() {
  local dir=$1; shift
  env LAKE_CACHE_DIR="$dir.cache" FAKE_CONCURRENT=1 "$@" "$PYTHON" "$TEST_DIR/peak_rss.py" "$LAKE" -d "$dir" build Mx \
    > "$dir.json" 2> "$dir.log" &
  build_pid=$!
}

# release_barrier DIR N: opens the answer barrier DIR.barrier (FAKE_ANSWER_BARRIER) once the fake has N runs in flight
# (DIR.inflight), so that the N answers come together; or 25 s after the first run reached it, within the fake's limit
# of 30 s, or when the build has ended, so that a build that never has N in flight still ends and (c) reports it
release_barrier() {
  local dir=$1 n=$2 first="" most
  while kill -0 "$build_pid" 2> /dev/null; do
    if [ -e "$dir.barrier.ran" ]; then
      [ -n "$first" ] || first=$SECONDS
      most=$(cat "$dir.inflight" 2> /dev/null || true)
      { [ "${most:-0}" -ge "$n" ] || [ $((SECONDS - first)) -ge 25 ]; } && break
    fi
    sleep 0.1
  done
  touch "$dir.barrier.answer"
}

# build_case CASE VARIANT N: builds a new package of N modules for CASE in VARIANT, prints its figures, and checks
# (e) and (c), and (d) in the base variant. DIR.inflight takes the fake's highest count in flight of the case's wait.
# A build that fails counts a failure and returns 1.
build_case() {
  local name=$1 variant=$2 n=$3 label dir upper rc anon threads wall reading in_flight ref
  label=$name; [ "$variant" = base ] || label="$name-$variant"
  dir="$WORK/$label-$n"
  upper=${label^^}; upper=${upper//-/_}
  "$PYTHON" "$TEST_DIR/gen.py" "$dir" "$n"
  echo "\$ lake -d work/$label-$n build Mx"
  case $name in
    # Each `run` answers 1 s late
    run) start_build "$dir" $(variant_env "$variant") FAKE_SLEEP_MS=1000 FAKE_INFLIGHT="$dir.inflight" ;;
    # Each `run` answers at once, each `materialize` 1 s late
    materialize) start_build "$dir" $(variant_env "$variant") FAKE_MATERIALIZE_SLEEP_MS=1000 \
      FAKE_INFLIGHT_MATERIALIZE="$dir.inflight" ;;
    # The `run` answers are held until all N are in flight, then come together and queue for the two build slots
    # that hash and cache them
    slot) start_build "$dir" $(variant_env "$variant") FAKE_ANSWER_BARRIER="$dir.barrier" FAKE_INFLIGHT="$dir.inflight"
      release_barrier "$dir" "$n" ;;
  esac
  rc=0; wait "$build_pid" || rc=$?
  if [ "$rc" != 0 ]; then
    tail -n 40 "$dir.log"
    echo "remoteExecMemory: case=$label n=$n: lake build exited with code $rc: FAIL"
    failures=$((failures + 1)); return 1
  fi
  # Every module took the service path, and the fake's action cache answered it
  match_text "lake: remote: ok; $n cached (0 from manifest), 0 executed, 0 local;" "$dir.log" || failures=$((failures + 1))
  anon=$(field "$dir.json" peak_anon_kib); threads=$(field "$dir.json" peak_threads)
  wall=$(field "$dir.json" wall_s); reading=$(field "$dir.json" reading)
  in_flight=$(cat "$dir.inflight" 2> /dev/null || echo 0)
  echo "remoteExecMemory: case=$label n=$n peak_anon_kib=$anon peak_threads=$threads in_flight=$in_flight" \
    "wall_s=$wall reading=$reading"
  echo "remoteExecMemory: case=$label n=$n (a) peak_threads=$threads, above $THREADS_BOUND" \
    "((e)'s bound, LEAN_NUM_THREADS + 16) without the change: printed only"
  check "case=$label n=$n (e) peak_threads" "$threads" "<=" "$THREADS_BOUND" "LEAN_NUM_THREADS + 16"
  ref="${upper}_INFLIGHT_REF_$n"
  check "case=$label n=$n (c) in_flight" "$in_flight" ">=" "$(scaled "${!ref}" 0.9)" "0.9 x $ref"
  if [ "$variant" = base ]; then
    ref="${upper}_WALL_REF_S_$n"
    check "case=$label n=$n (d) wall_s" "$wall" "<=" "$(scaled "${!ref}" 1.1)" "1.1 x $ref"
  fi
}

# slope CASE: (b), the slope of the case's peak anonymous memory from N1 to N2 modules in the base variant
slope() {
  local name=$1 bound="${1^^}_SLOPE_BOUND_KIB" a1 a2
  a1=$(field "$WORK/$name-$N1.json" peak_anon_kib); a2=$(field "$WORK/$name-$N2.json" peak_anon_kib)
  check "case=$name (b) slope_kib_per_module" \
    "$(awk -v a="$a1" -v b="$a2" -v n1="$N1" -v n2="$N2" 'BEGIN { printf "%.1f", (b - a) / (n2 - n1) }')" \
    "<=" "${!bound}" "$bound"
}

# fail_fast: under --fail-fast, one module's `run` fails at once (FAKE_ERROR_TARGET) while the other modules' answers
# wait (FAKE_SLEEP_MS) and then queue for the build slots, two per module with a writable artifact cache (its writes
# take one). The build must end with that failure (exit 1) within `timeout`'s 600 s, which a slot left held would keep
# it from; then a build of the same package and Lake cache without the failure must build every module, which it
# cannot while the first build holds the workspace's lock. A build that hangs is stopped by `timeout` and fails the case.
fail_fast() {
  local dir="$WORK/failfast" target="Mx.M$((N1 / 2))" rc=0 start wall built
  local settings=(LAKE_CACHE_DIR="$dir.cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CONCURRENT=1)
  "$PYTHON" "$TEST_DIR/gen.py" "$dir" "$N1"
  echo "\$ lake -d work/failfast build --fail-fast Mx  # FAKE_ERROR_TARGET=$target:INTERNAL FAKE_SLEEP_MS=1000"
  start=$(date +%s.%N)
  env "${settings[@]}" FAKE_SLEEP_MS=1000 FAKE_ERROR_TARGET="$target:INTERNAL" \
    timeout 600 "$LAKE" -d "$dir" build --fail-fast Mx > "$dir.log" 2>&1 || rc=$?
  wall=$(awk -v s="$start" -v e="$(date +%s.%N)" 'BEGIN { printf "%.3f", e - s }')
  echo "remoteExecMemory: case=failfast n=$N1 exit=$rc wall_s=$wall"
  if [ "$rc" = 1 ]; then
    echo "remoteExecMemory: case=failfast n=$N1 exit=1: ok"
  else
    tail -n 40 "$dir.log"
    echo "remoteExecMemory: case=failfast n=$N1 exit=$rc, not 1: FAIL"; failures=$((failures + 1))
  fi
  match_text "the build service's run of $target failed" "$dir.log" || failures=$((failures + 1))
  echo "\$ lake -d work/failfast build Mx"
  rc=0
  env "${settings[@]}" timeout 600 "$LAKE" -d "$dir" build Mx > "$dir.again.log" 2>&1 || rc=$?
  built=$(find "$dir/.lake/build/lib/lean/Mx" -name 'M*.olean' 2> /dev/null | wc -l) || true
  echo "remoteExecMemory: case=failfast-again n=$N1 exit=$rc built=$built"
  if [ "$rc" = 0 ] && [ "$built" -eq "$N1" ]; then
    echo "remoteExecMemory: case=failfast-again n=$N1 exit=0 built=$N1: ok"
  else
    tail -n 40 "$dir.again.log"
    echo "remoteExecMemory: case=failfast-again n=$N1 exit=$rc built=$built, not 0 and $N1: FAIL"
    failures=$((failures + 1))
  fi
  match_pat "lake: remote: ok; [0-9]+ cached \(0 from manifest\), 0 executed, 0 local;" "$dir.again.log" \
    || failures=$((failures + 1))
}

seed base
seed cutoff
seed cache
for name in run materialize slot; do
  if build_case "$name" base "$N1" && build_case "$name" base "$N2"; then slope "$name"; fi
  build_case "$name" cutoff "$N2" || true
  build_case "$name" cache "$N2" || true
done
fail_fast
test_exp "$failures" = 0
