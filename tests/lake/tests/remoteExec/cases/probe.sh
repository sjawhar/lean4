# The `probe` group of test.sh, which sources it. Its state table (S1-S12, k5, P1-P3) read the re-probe timer of
# the fallback `local` and numbered the bridges Lake started through LAKE_REMOTE_EXEC_CLIENT. Lake takes neither
# now: `LAKE_REMOTE_EXEC_FALLBACK` is `wait` or `fail` (`Config/Env.lean:25-29,414-417`), so no job compiles here
# during an outage and no timer runs beside it, and `src/lake` reads no LAKE_REMOTE_EXEC_CLIENT, so every row that
# gave bridge N its own settings drove a program that nothing starts. Those rows are gone. Against real reclient
# the same ground is `TestLakeHandlesUnavailableInitialWorker`, `TestLakeWaitRetriesAnOldActionWithoutProbingAgain`,
# `TestLakeWaitKeepsReadyModulesOnService` and `TestLakeCanStopWaitingWhileTheWorkerProbeIsHeld`
# (session_behavior_test.go:403, session_bridge_migration_test.go:290,351,416), and promotion of local inputs is
# `TestLakePromotesExplicitLocalInputsAndReplaysTheirTraces` (session_bridge_migration_test.go:489).
#
# What is left are the two rows whose subject Lake still has: S11, the probes of `wait` and the one recheck of
# `fail`, and P3c, the mappings of a build that the service answered throughout. Each row builds in a directory of
# its own under $WORK/probe, with its own service and Lake cache (`enter`), and its fake log and
# LAKE_REMOTE_EXEC_LOG in $WORK/probe/<row>.d.

PW=$GW

# state NAME: the row state of NAME, in $PW/NAME.d (D): its fake log, per-target log and Lake's output; the builds
# after it are in service mode
state() {
  D="$PW/$1.d"
  export LAKE_REMOTE_EXEC=grpc://fake:1 FAKE_LOG="$D/fake.log" LAKE_REMOTE_EXEC_LOG="$D/lines.jsonl"
}
# enter_row NAME [PKG]: `enter NAME [PKG]`, with a fresh row state (`state`)
enter_row() {
  enter "$@"
  rm -rf "$PW/$1.d"; mkdir -p "$PW/$1.d"
  state "$1"
}
# slow NAME MS [IMPORT]: the module Rx.NAME, which imports IMPORT (if given) and whose compile takes MS ms
slow() {
  { [ -z "${3:-}" ] || printf 'import %s\n\n' "$3"
    printf '/-! A module whose compile takes %s ms. -/\n\n#eval IO.sleep %s\n\ndef %s := 1\n' "$2" "$2" "${1,,}"
  } > "Rx/$1.lean"
}
# lbuild ARGS...: `lake build ARGS...`, its output shown and kept in $D/out, and the time Lake exited
# (milliseconds since the epoch) in $D/exit; fails with Lake's exit code
lbuild() {
  local rc=0
  echo '$' lake build "$@"
  "$LAKE" build "$@" > "$D/out" 2>&1 || rc=$?
  date +%s%3N > "$D/exit"
  cat "$D/out"
  [ "$rc" = 0 ] || { echo "Lake exited with code $rc"; return "$rc"; }
}
# lines ARGS...: lines_check.py's checks of the row's per-target log
lines() { check_lines "$LAKE_REMOTE_EXEC_LOG" "$@"; }
# pcheck ARGS...: probe_check.py's checks of the row's fake log and per-target log (see its docstring)
pcheck() { test_cmd "$PYTHON" "$TEST_DIR/probe_check.py" --fake "$FAKE_LOG" --lake "$LAKE_REMOTE_EXEC_LOG" "$@"; }

# S11: under `fail` and `wait` no timer runs. Under `fail` Rx.A fails once the one new `hello` (`recheckService`)
# also finds the service down, and a target that sleeps 5 s keeps the build going: only the session's probe and
# that one new `hello` are said. Under `wait` the probes are `awaitService`'s: one at a time, 1 s and then 2 s
# apart, and no request is sent before one of them found the service.
row_S11() (
  local lake_pid rc=0
  enter_row S11-fail
  rm lakefile.toml
  printf 'import Lake\nopen Lake DSL\npackage rx\ntarget slow : Unit := Job.async (prio := .dedicated) do\n  IO.sleep 5000\nlean_lib Rx\n' \
    > lakefile.lean
  FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=fail lbuild Rx.A slow || rc=$?
  test_exp "$rc" = 75
  test_cmd_eq 2 count_method hello
  enter_row S11-wait
  touch "$D/down"
  echo '$' lake build Rx.A
  FAKE_DOWN_FILE="$D/down" LAKE_REMOTE_EXEC_FALLBACK=wait "$LAKE" build Rx.A > "$D/out" 2>&1 & lake_pid=$!
  trap 'kill "$lake_pid" 2> /dev/null || true' EXIT
  wait_down 0 4 || { cat "$D/out"; false; }
  rm -f "$D/down"
  rc=0; wait "$lake_pid" || rc=$?
  cat "$D/out"
  test_exp "$rc" = 0
  test_cmd "$PYTHON" "$TEST_DIR/fallback_check.py" probes "$FAKE_LOG" 0
)

# qa_chain: Rx.QA0, Rx.QA (which imports it), Rx.W (25 s) and Rx.QB (which imports Rx.QA and Rx.W), with the usage
# cutoff and the artifact cache on
qa_chain() {
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true
  printf 'def qa0 := 1\n' > Rx/QA0.lean
  printf 'import Rx.QA0\n\ndef qa := qa0\n' > Rx/QA.lean
  slow W 25000
  printf 'import Rx.QA\nimport Rx.W\n\ndef qb := qa + w\n' > Rx/QB.lean
}
# o_restore NAME: the mappings of the row's `lake build Rx.QB -o $D/outputs.jsonl` serve a fresh tree: a fresh copy
# of the row's sources in $PW/NAME, and a new Lake cache that holds only the archives of the row's cache, into which
# `lake cache add` installs the mappings. The fresh tree, with service mode off (the same input hashes) and that cache,
# restores Rx.QB and its imports with no compile, with the bytes that the row's tree holds
o_restore() {
  local tree=$PWD fresh="$PW/$1" m
  rm -rf "$fresh" "$fresh.cache"; mkdir -p "$fresh" "$fresh.cache"
  cp -r "$tree/lakefile.toml" "$tree/Rx.lean" "$tree/Rx" "$fresh/"; chmod -R u+w "$fresh"
  cp -r "$LAKE_CACHE_DIR/artifacts" "$fresh.cache/"
  find "$fresh.cache/artifacts" -type f ! -name '*.ltar' -delete
  test_exp "$(find "$fresh.cache/artifacts" -type f -name '*.ltar' | wc -l)" -gt 0
  (
    cd "$fresh"; unset LAKE_REMOTE_EXEC
    export LAKE_CACHE_DIR="$fresh.cache" LAKE_RESTORE_ARTIFACTS=true
    test_run cache add "$D/outputs.jsonl"
    lake_out build Rx.QB
    no_match_text "Built Rx." produced.out
  )
  for m in QA0 QA W QB; do test_cmd cmp "$tree/.lake/build/lib/lean/Rx/$m.olean" "$fresh/.lake/build/lib/lean/Rx/$m.olean"; done
}

# P3c: the service answers the whole build, every module goes to it, and the build's mappings serve a fresh tree
# (`o_restore`)
row_P3c() (
  enter_row P3c; qa_chain
  lbuild Rx.QB -o "$D/outputs.jsonl"
  lines --modules Rx.QA0,Rx.QA,Rx.W,Rx.QB --expect '*:result=executed'
  o_restore P3c-fresh
)

run_rows S11 P3c
