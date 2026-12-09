#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Tests that a one-shot `lake build` (`BuildConfig.forgetContext` set) and a build with
# `forgetContext` unset give the same results (LINUX-3136): the same exit code, the same modules,
# the same log once durations and `[n/m]` counters are removed (job blocks and the failed-target
# list in any order), and byte-equal files under `.lake/build` (`lib.sh`). The `driver` package's
# scripts run `Lake.cli (oneShot := false)` inside the tested `lake`. Both arms of a row build the
# same workspace path, which keeps its source files, and only its `.lake` is removed between them.

copy_to_work driver ws ws-fail lib.sh
source ./lib.sh

# One environment for every build. Lake reads no `MACHCSL_LAKE_REMOTE`; its build service is off
# while `LAKE_REMOTE_EXEC` is unset (`Lake/Config/Env.lean:392-396`).
export LAKE_USAGE_CUTOFF=false MACHCSL_LAKE_REMOTE=off
unset LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE LAKE_KEPT_CHECKER LAKE_RESTORE_ARTIFACTS
ARM_CACHE="$PWD/arm-cache"
export LAKE_ARTIFACT_CACHE=false LAKE_CACHE_DIR="$ARM_CACHE"
mkdir -p results

# So that no arm configures the driver's lakefile, and no arm writes a workspace's first manifest
# (`lake-manifest.json`, beside the sources), which logs `no previous manifest, creating one from
# scratch` (`Lake/Load/Resolve.lean:287`) and so would differ between the first arm and the rest.
for dir in driver ws ws-fail; do
  echo '$' "$LAKE" -d "$dir" script list
  if ! "$LAKE" -d "$dir" script list > /dev/null; then
    echo "FAIL prewarm: \`lake -d $dir script list\` failed"
    exit 1
  fi
done
rm -rf ws/.lake ws-fail/.lake

WHY=
fail() { WHY=$*; echo "$WHY"; return 1; }

# arm MODE WS RUN [SEED]: builds WS from clean (without its `.lake`, and with LAKE_CACHE_DIR a new
# copy of SEED, or empty) as one of:
#   oneshot    `lake -d WS build`
#   retained   the same build through `Lake.cli (oneShot := false)`
#   twice      two such builds in one process
#   nobuild-*  `oneshot` or `retained` with `--no-build`
arm() {
  local mode=$1 ws=$2 run=$3 seed=${4:-}
  rm -rf "$ws/.lake" "$LAKE_CACHE_DIR" || return 1
  if [ -n "$seed" ]; then cp -Rp "$seed" "$LAKE_CACHE_DIR" || return 1; else mkdir -p "$LAKE_CACHE_DIR" || return 1; fi
  case $mode in
    oneshot) capture_build "$run" "$ws" "$LAKE" -d "$ws" build ;;
    retained) capture_build "$run" "$ws" "$LAKE" -d driver script run runRetained -d "$ws" build ;;
    twice) capture_build "$run" "$ws" "$LAKE" -d driver script run runRetainedTwice -d "$ws" build ;;
    nobuild-oneshot) capture_build "$run" "$ws" "$LAKE" -d "$ws" build --no-build ;;
    nobuild-retained) capture_build "$run" "$ws" "$LAKE" -d driver script run runRetained -d "$ws" build --no-build ;;
    *) fail "unknown arm $mode" ;;
  esac
}

expect_rc() {
  local run=$1 rc
  rc=$(cat "$run/rc")
  [ "$rc" = "$2" ] || fail "$run exited with code $rc, not $2"
}

# pair WS LEFT LEFT_MODE RIGHT RIGHT_MODE RC [SEED]: builds both arms, which must exit with RC and
# compare equal.
pair() {
  arm "$3" "$1" "$2" "${7:-}" || fail "could not run $2" || return
  arm "$5" "$1" "$4" "${7:-}" || fail "could not run $4" || return
  expect_rc "$2" "$6" || return
  expect_rc "$4" "$6" || return
  compare_builds "$2" "$4" || fail "$2 and $4 differ: $COMPARE_WHY"
}

# same LEFT RIGHT: LEFT and RIGHT still compare equal, so that a negative control changes one thing.
same() {
  compare_builds "$1" "$2" > /dev/null || fail "precondition: $1 and $2 differ: $COMPARE_WHY"
}

# rejected LEFT RIGHT REASON: compare_builds finds RIGHT different from LEFT for REASON.
rejected() {
  local rc=0
  compare_builds "$1" "$2" > "$2.compare" || rc=$?
  cat "$2.compare"
  [ "$rc" = 1 ] || fail "compare_builds returned $rc, not 1, for $2" || return
  grep -qF -- "compare_builds: $3" "$2.compare" || fail "compare_builds did not report: $3"
}

# flip_byte FILE: changes one bit of the middle byte of FILE.
flip_byte() {
  "${PYTHON:-python3}" - "$1" << 'PY'
import os, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
assert data, path + " is empty"
data[len(data) // 2] ^= 1
os.chmod(path, os.stat(path).st_mode | 0o200)
open(path, "wb").write(data)
PY
}

row_same_mode() {
  local run
  pair ws results/same-1 oneshot results/same-2 oneshot 0 || return
  # For the record: the raw logs with only durations removed, and what still differs
  for run in results/same-1 results/same-2; do
    strip_job_durations "$run/log" > "$run/log.no-durations" || fail "could not read $run/log" || return
    echo "# $run/log, with only job durations removed"
    cat "$run/log.no-durations"
  done
  diff -u results/same-1/log.no-durations results/same-2/log.no-durations || true
}

row_clean() {
  local run
  pair ws results/clean-oneshot oneshot results/clean-retained retained 0 || return
  for run in results/clean-oneshot results/clean-retained; do
    [ "$(built_modules "$run/log" | tr '\n' ' ')" = "Test Test.A Test.B " ] ||
      fail "$run did not build exactly Test, Test.A and Test.B" || return
  done
}

row_cache_restore() {
  local run
  export LAKE_ARTIFACT_CACHE=true
  # Fill one cache once; each arm restores from its own copy at the same path.
  arm oneshot ws results/cache-fill || fail "could not fill the cache" || return
  expect_rc results/cache-fill 0 || return
  [ -d "$LAKE_CACHE_DIR/artifacts" ] || fail "the filling build wrote no artifacts to the cache" || return
  cp -Rp "$LAKE_CACHE_DIR" cache-seed || fail "could not keep the filled cache" || return
  pair ws results/cache-oneshot oneshot results/cache-retained retained 0 "$PWD/cache-seed" || return
  for run in results/cache-oneshot results/cache-retained; do
    [ -z "$(built_modules "$run/log")" ] || fail "$run compiled instead of restoring" || return
  done
}

row_nobuild() {
  pair ws results/nobuild-oneshot nobuild-oneshot results/nobuild-retained nobuild-retained 3
}

row_fail() {
  pair ws-fail results/fail-oneshot oneshot results/fail-retained retained 1
}

row_multi_build() {
  local n
  arm twice ws results/twice || fail "could not run results/twice" || return
  expect_rc results/twice 0 || return
  n=$(grep -c '^Build completed successfully' results/twice/log || true)
  [ "$n" = 2 ] || fail "results/twice reported $n successful builds, not 2"
}

row_output_byte() {
  same results/clean-oneshot results/clean-retained || return
  cp -R results/clean-retained results/neg-output || return
  flip_byte results/neg-output/build/lib/lean/Test.olean || fail "could not change Test.olean" || return
  rejected results/clean-oneshot results/neg-output 'file bytes differ: lib/lean/Test.olean'
}

row_trace_byte() {
  same results/clean-oneshot results/clean-retained || return
  cp -R results/clean-retained results/neg-trace || return
  flip_byte results/neg-trace/build/lib/lean/Test.trace || fail "could not change Test.trace" || return
  rejected results/clean-oneshot results/neg-trace 'file bytes differ: lib/lean/Test.trace'
}

row_extra_file() {
  same results/clean-oneshot results/clean-retained || return
  cp -R results/clean-retained results/neg-extra || return
  echo extra > results/neg-extra/build/unexpected.dat
  rejected results/clean-oneshot results/neg-extra 'build paths differ'
}

row_payload() {
  same results/fail-oneshot results/fail-retained || return
  cp -R results/fail-retained results/neg-payload || return
  # Change one character of the first error message under a job line (a payload line that the
  # normalization keeps whole), keeping its `error: ` prefix.
  "${PYTHON:-python3}" - results/neg-payload/log << 'PY' || fail "no error payload line in results/fail-retained/log" || return
import re, sys
path = sys.argv[1]
lines = open(path, "rb").read().splitlines(keepends=True)
in_block = False
for i, line in enumerate(lines):
    if re.match(rb"^\S+ \[[0-9]+/[0-9]+\] ", line):
        in_block = True
    elif line.startswith(b"Some required targets logged failures:"):
        in_block = False
    elif in_block and line.startswith(b"error: ") and len(line.rstrip(b"\n")) > 7:
        print("changing payload line:", line.decode(errors="replace").rstrip())
        lines[i] = line[:7] + bytes([line[7] ^ 1]) + line[8:]
        open(path, "wb").write(b"".join(lines))
        sys.exit(0)
sys.exit(1)
PY
  rejected results/fail-oneshot results/neg-payload 'normalized logs differ'
}

row_same_mode_fail() {
  pair ws-fail results/fail-same-1 oneshot results/fail-same-2 oneshot 1
}

row_fail_list_reversal() {
  [ -f results/fail-same-1/rc ] || fail "results/fail-same-1 was not captured" || return
  cp -R results/fail-same-1 results/fail-reversed || return
  "${PYTHON:-python3}" - results/fail-reversed/log << 'PY' || fail "results/fail-same-1/log does not list two different failed targets" || return
import sys
path = sys.argv[1]
lines = open(path, "rb").read().splitlines(keepends=True)
start = lines.index(b"Some required targets logged failures:\n") + 1
end = start
while end < len(lines) and lines[end].startswith(b"- "):
    end += 1
targets = lines[start:end]
assert len(set(targets)) >= 2, targets
lines[start:end] = targets[::-1]
open(path, "wb").write(b"".join(lines))
PY
  if cmp -s results/fail-same-1/log results/fail-reversed/log; then
    fail "reversing the failure list left the raw log unchanged"; return
  fi
  compare_builds results/fail-same-1 results/fail-reversed ||
    fail "compare_builds rejected the reversed failure list: $COMPARE_WHY"
}

FAILED=0
row() {
  local name=$1
  shift
  echo "# $name"
  WHY=
  export LAKE_ARTIFACT_CACHE=false LAKE_CACHE_DIR="$ARM_CACHE"
  if "$@"; then
    echo "PASS $name"
  else
    echo "FAIL $name: ${WHY:-unexplained failure (see above)}"
    FAILED=$((FAILED + 1))
  fi
}

row same-mode-control row_same_mode
row clean-oneshot-vs-retained row_clean
row cache-restore-oneshot-vs-retained row_cache_restore
row nobuild-oneshot-vs-retained row_nobuild
row fail-oneshot-vs-retained row_fail
row retained-multi-build row_multi_build
row neg-control-output-byte row_output_byte
row neg-control-trace-byte row_trace_byte
row neg-control-extra-file row_extra_file
row neg-control-job-block-payload row_payload
row same-mode-fail-control row_same_mode_fail
row fail-list-reversal row_fail_list_reversal

echo "$FAILED of 12 rows failed"
[ "$FAILED" = 0 ]
