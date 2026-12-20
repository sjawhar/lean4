#!/usr/bin/env bash
# Build Job of the usage cutoff for `module` files (sjawhar/lean4 linux-2693/cutoff-modules, local branch). Every mode
# downloads SOURCE_REVISION. MODE then runs:
#   tests   unpacks the prebuilt toolchain TC_OBJECT (no Lean build) and runs the Lake tests TESTS against it
#   build   builds the tree (release preset, -DWFAIL=ON), uploads its stage 1 toolchain, runs the Lake tests TESTS and
#           the CTest regex CTEST_REGEX (if set)
#   full    build, then TESTS and CTEST_REGEX, then Lean's full test suite
# TESTS is a space-separated list of directories under tests/lake/tests; TEST_ENV a space-separated list of
# VAR=VALUE set for each of them. Each test's log is test-<dir>.log; its `CASE <name>: PASS|FAIL` lines are collected
# in cases.txt. summary.txt has one line per step.
set -euo pipefail
cd /scratch
export TMPDIR=/scratch/tmp HOME=/scratch/home
mkdir -p "$TMPDIR" "$HOME" /scratch/out /scratch/src
OUT=/scratch/out
finished=false
publish() {
  rc=$?
  trap - EXIT
  if [ "$rc" -eq 0 ] && [ "$finished" != true ]; then rc=125; fi
  printf 'exit=%s\nsource=%s\nmode=%s\npod=%s\n' "$rc" "$SOURCE_REVISION" "$MODE" "$HOSTNAME" > "$OUT/result.txt"
  df -h /scratch > "$OUT/disk.txt" || true
  cat /sys/fs/cgroup/memory.peak > "$OUT/memory-peak.txt" 2>/dev/null || true
  tar -C "$OUT" -cf - . | zstd -q -T4 -3 -o /scratch/result.tar.zst
  python3 /scratch/gcs.py upload "$OUTPUT_ROOT/build/$HOSTNAME.tar.zst" /scratch/result.tar.zst || true
  exit "$rc"
}
trap publish EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
stamp() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$1" >> "$OUT/timeline.txt"; }
unexpected=0
# record STEP EXPECT EXIT [NOTE]: one summary line; EXPECT is pass (exit 0), fail (exit not 0) or any
# A step that did not meet its EXPECT makes the Job exit 1 (every test step expects pass, so a failing test, a red
# case included, fails the Job: a spot retry never repeats a run that failed on its own), after its results publish.
record() {
  local verdict=ok note=${4:-}
  if { [ "$2" = pass ] && [ "$3" -ne 0 ]; } || { [ "$2" = fail ] && [ "$3" -eq 0 ]; }; then
    verdict=UNEXPECTED
    unexpected=$((unexpected + 1))
  fi
  note=${note//$'\n'/ | }
  printf '%s exit=%s expect=%s verdict=%s%s\n' "$1" "$3" "$2" "$verdict" "${note:+ $note}" >> "$OUT/summary.txt"
  stamp "$1 exit=$3"
}
case "$MODE" in tests|check|build|full) ;; *) echo "unknown MODE '$MODE'" >&2; exit 2 ;; esac

stamp start
python3 /scratch/gcs.py download "$SOURCE_OBJECT" /scratch/source.tar.zst --generation "$SOURCE_GENERATION"
printf '%s  %s\n' "$SOURCE_SHA256" /scratch/source.tar.zst | sha256sum --check
zstd -dc /scratch/source.tar.zst | tar -x -C /scratch/src
cd /scratch/src
printf '%s\n' "$SOURCE_REVISION" > "$OUT/source-revision.txt"
test "$(git rev-parse HEAD)" = "$SOURCE_REVISION"
record source pass 0
export OMP_THREAD_LIMIT="$BUILD_CPUS" LEAN_NUM_THREADS="$BUILD_CPUS"
printf 'nproc=%s\n' "$(nproc)" > "$OUT/build-resources.txt"

if [ "$MODE" = tests ] || [ "$MODE" = check ]; then
  # The prebuilt toolchain the tests run against (a stage 1 of a tree whose Lean and Lake the tests do not change)
  rc=0
  python3 /scratch/gcs.py download "$TC_OBJECT" /scratch/tc.tar.zst --generation "$TC_GENERATION" \
    > "$OUT/tc-receipt.json" 2> "$OUT/tc-download.err" || rc=$?
  record toolchain-download pass "$rc" "$(tail -c 300 "$OUT/tc-download.err")"
  [ "$rc" -eq 0 ] || exit "$rc"
  mkdir -p /scratch/tc
  zstd -dc /scratch/tc.tar.zst | tar -x -C /scratch/tc
  rm -f /scratch/tc.tar.zst
  TC=/scratch/tc
  "$TC/bin/lean" --githash | tee "$OUT/lean-githash.txt"
  record toolchain pass 0 "$TC_OBJECT@$TC_GENERATION githash $(cat "$OUT/lean-githash.txt")"
  if [ "$MODE" = check ]; then
    # Elaborates CHECK_FILES (paths under src/, in dependency order) against the prebuilt toolchain, each against the
    # `.olean` files of those before it: a type check of the changed files without a build. Files that import a
    # changed file but are not listed keep the toolchain's `.olean`, so a check passing is not a build passing.
    # Lean takes a package from the first search-path entry that has its root, so the stage holds the toolchain's
    # library as symbolic links, each changed file's outputs replacing its links
    stage=/scratch/stage
    mkdir -p "$stage"
    cp -as "$TC/lib/lean/." "$stage/"
    export LEAN_PATH="$stage"
    # check_one F EXPECT: elaborates F (a path under src/), its outputs replacing the stage's
    check_one() {
      local f=$1 mod root=. rc=0 log t0 t1
      mod=${f%.lean}
      case $mod in lake/*) mod=${mod#lake/}; root=lake ;; esac
      mkdir -p "$stage/$(dirname "$mod")"
      rm -f "$stage/$mod.olean" "$stage/$mod.ilean" "$stage/$mod.olean.server" "$stage/$mod.olean.private" \
        "$stage/$mod.ir" "$stage/$mod.ir.sig"
      log="$OUT/check-${mod//\//_}.log"
      t0=$(date +%s%N)
      # `-R`: the module's name from its path under the package root, as Lake's compile passes it; a warning fails, as in
      # the build (`-DWFAIL=ON`)
      (cd src && timeout 1800 "$TC/bin/lean" -R "$root" -DmaxErrors=200 -DwarningAsError=true -o "$stage/$mod.olean" \
        -i "$stage/$mod.ilean" "$f") > "$log" 2>&1 || rc=$?
      t1=$(date +%s%N)
      record "check:$f" "$2" "$rc" "$(grep -c 'error' "$log" || true) error lines, $(( (t1 - t0) / 1000000 )) ms, \
olean $(stat -c %s "$stage/$mod.olean" 2>/dev/null || echo none) bytes"
    }
    # The control, in the same run as the check: the first file again, under another module name, with a type error
    # at its end; the check must fail it, or a clean check shows nothing.
    first=${CHECK_FILES%% *}
    planted=${first%.lean}Planted.lean
    { cat "src/$first"; printf '\nexample : Nat := "planted type error"\n'; } > "src/$planted"
    check_one "$planted" fail
    if ! grep -q 'planted type error\|type mismatch\|failed to synthesize' "$OUT/check-$(printf '%s' "${planted%.lean}" | sed 's|^lake/||; s|/|_|g').log"; then
      record check-control-error-text pass 1 "the planted file's log names no type error"
    fi
    rm -f "src/$planted"
    for f in ${CHECK_FILES:?}; do check_one "$f" pass; done
    finished=true
    [ "$unexpected" -eq 0 ] || exit 1
    exit 0
  fi
else
  export CCACHE_READONLY=1 CCACHE_TEMPDIR="$TMPDIR/ccache"
  mkdir -p "$CCACHE_TEMPDIR"
  cmake --version >> "$OUT/build-resources.txt"
  stamp configure
  cmake --preset release -DUSE_LAKE_CACHE=OFF -DWFAIL=ON > "$OUT/configure.log" 2>&1
  rc=0
  make -j"$(nproc)" -C build/release > "$OUT/build.log" 2>&1 || rc=$?
  record build pass "$rc"
  [ "$rc" -eq 0 ] || { tail -n 80 "$OUT/build.log" > "$OUT/build-tail.txt"; exit "$rc"; }
  TC=/scratch/src/build/release/stage1
  "$TC/bin/lean" --githash | tee "$OUT/lean-githash.txt"
  rc=0
  test "$(cat "$OUT/lean-githash.txt")" = "$SOURCE_REVISION" || rc=1
  record githash pass "$rc" "$(cat "$OUT/lean-githash.txt")"
  [ "$rc" -eq 0 ] || exit 1
  archive="/scratch/toolchain-$SOURCE_REVISION.tar.zst"
  tar -C "$TC" -cf - . | zstd -q -T8 -3 -o "$archive"
  sha256sum "$archive" | tee "$OUT/toolchain.sha256"
  rc=0
  python3 /scratch/gcs.py upload "$OUTPUT_ROOT/toolchains/$HOSTNAME.tar.zst" "$archive" > "$OUT/toolchain-receipt.json" || rc=$?
  record toolchain-upload pass "$rc"
  rm -f "$archive"
fi
"$TC/bin/lake" --version | tee "$OUT/lake-version.txt"

# tests/ as the build left it (stage 1's configure writes tests/with_stage1_*_env.sh)
cp -a tests /scratch/tests.pristine

# run_lake_test DIR: one Lake test, as ctest runs it (tests/CMakeLists.txt), from tests/ as the build left it
run_lake_test() {
  local d=$1 log rc=0 work
  log="$OUT/test-${d//\//_}.log"
  work=$(mktemp -d "$TMPDIR/lt.XXXXXX")
  cp -a /scratch/tests.pristine "$work/tests"
  (
    cd "$work/tests/lake/tests/$d"
    export PATH="$TC/bin:$PATH" LAKE=lake
    # a value holds `%20` for each space (TEST_ENV is split on spaces)
    for kv in ${TEST_ENV:-}; do export "${kv//%20/ }"; done
    timeout 7200 ./test.sh
  ) > "$log" 2>&1 || rc=$?
  printf '%s\n' "$rc" > "$log.rc"
  rm -rf "$work"
}
export -f run_lake_test
export TC OUT TMPDIR TEST_ENV
if [ -n "${TESTS:-}" ]; then
  stamp lake-tests
  printf '%s\n' $TESTS > "$OUT/tests.txt"
  printf '%s\n' "${TEST_ENV:-}" > "$OUT/test-env.txt"
  xargs -P "${TEST_PARALLEL:-4}" -I{} bash -c 'run_lake_test "$@"' _ {} < "$OUT/tests.txt" || true
  : > "$OUT/cases.txt"
  for d in $TESTS; do
    log="$OUT/test-${d//\//_}.log"
    rc=$(cat "$log.rc" 2>/dev/null || echo 99)
    grep -E '^CASE ' "$log" | sed "s|^|$d |" >> "$OUT/cases.txt" || true
    record "lake:$d" pass "$rc" "$(grep -E '^FAILURE: cases' "$log" | tail -1 || true)"
  done
fi

if [ "$MODE" != tests ] && [ -n "${CTEST_REGEX:-}" ]; then
  stamp ctest-regex
  rc=0
  ctest --test-dir build/release/stage1 --output-on-failure -j "$((BUILD_CPUS - 4))" -R "$CTEST_REGEX" \
    > "$OUT/ctest-regex.log" 2>&1 || rc=$?
  cp build/release/stage1/Testing/Temporary/LastTestsFailed.log "$OUT/ctest-regex.failed.txt" 2>/dev/null || true
  record ctest-regex pass "$rc" "$(grep -E 'tests passed, [0-9]+ tests failed out of' "$OUT/ctest-regex.log" | tail -1 || true)"
fi

if [ "$MODE" = full ]; then
  stamp full-suite
  rm -rf tests && cp -a /scratch/tests.pristine tests
  rc=0
  ctest --test-dir build/release/stage1 --output-on-failure -j "$((BUILD_CPUS - 4))" > "$OUT/full-suite.log" 2>&1 || rc=$?
  cp build/release/stage1/Testing/Temporary/LastTestsFailed.log "$OUT/full-suite.failed.txt" 2>/dev/null || true
  record full-suite pass "$rc" "$(grep -E 'tests passed, [0-9]+ tests failed out of' "$OUT/full-suite.log" | tail -1 || true)"
fi

stamp 'done'
finished=true
[ "$unexpected" -eq 0 ] || exit 1
exit 0
