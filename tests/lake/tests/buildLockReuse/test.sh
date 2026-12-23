#!/usr/bin/env bash
source ../common.sh

# The build locks and the usage cutoff's reuse of its checks (LINUX-4034). A build holds the `.lake/build.lock` of each
# package of its workspace whose lock file it can open. No other Lake process that takes the locks writes the build
# directory of such a package until the build ends, so the usage cutoff takes a check's observation of a file there for
# the rest of the build (`lockedSince?`); it sees every other file again in each decision. Cases (`CASES` names some of
# them, default all):
#   i   exclusion: a second Lake process on the same workspace waits for the build that holds its lock, and writes only
#       after that build ends; the next build decides on what it wrote
#   ii  a package whose lock the build does not hold: a rewrite of its files mid-build is seen by a later decision of
#       the build; also the removal control of the reuse's scope
# Each case ends with the line `CASE NAME: PASS`, or stops the test at its first failed check with the line
# `CASE NAME: FAIL: WHY`.

./clean.sh
mkdir work
cd work
# The files that hold and release builds (`waiter`): under /tmp, which no compile's read record holds, so that they are
# not inputs of the modules that wait on them. On exit, a build that still holds is released and waited for.
GATES=$(mktemp -d /tmp/lake-buildLockReuse-XXXXXX)
trap 'touch "$GATES/release" 2> /dev/null || true; wait; rm -rf "$GATES"' EXIT

# Store the Lake cache in the test directory, never the system cache
export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
# The checks' `usage cutoff: decision ...` lines that the test matches (with `-v`)
export LAKE_USAGE_CUTOFF_TRACE=1
unset LAKE_NO_BUILD_LOCK

CASE=
# Prints the failed check of the running case and stops the test.
fail() { echo "CASE $CASE: FAIL: $*"; exit 1; }

# Lines of a command that holds the build of the module it is in until the test creates `release`.
waiter() {
  printf '%s\n' '#eval do' \
    "  IO.FS.writeFile \"$GATES/ready\" \"\"" \
    '  for _ in [:600] do' \
    "    if ← System.FilePath.pathExists \"$GATES/release\" then return" \
    '    IO.sleep 100' \
    '  throw <| IO.userError "the test did not release the build"'
}

# A proof whose `.olean` records which value of the definition `$1` it was compiled against: the side of the
# disjunction that holds by `rfl`.
side_proof() {
  printf 'theorem %s_side : %s = 2 ∨ %s = 1 := by first | exact Or.inl rfl | exact Or.inr rfl\n' "$1" "$1" "$1"
}

# Starts `lake -d $1 build -v $3...` in the background, with output `$2`, after the round's edit of the workspace
# (each case's `T.X` reads the closure early, and `T.Slow` holds), and waits until `T.Slow` holds the build and `T.X`
# is done: its trace is written after the build started, so every read of the build before the hold is over. Sets
# `pid` to the build's process.
hold_build() {
  local ws=$1 log=$2
  shift 2
  rm -f "$GATES/ready" "$GATES/release"
  # stamps older than two seconds stand for their bytes on every file system, so the early reads give records
  sleep 3
  touch started
  "$LAKE" -d "$ws" build -v "$@" > "$log" 2>&1 &
  pid=$!
  for _ in $(seq 600); do
    test -f "$GATES/ready" && test "$ws/.lake/build/lib/lean/T/X.trace" -nt started && break
    kill -0 "$pid" 2> /dev/null || break
    sleep 0.1
  done
  if ! test -f "$GATES/ready" || ! test "$ws/.lake/build/lib/lean/T/X.trace" -nt started; then
    touch "$GATES/release"
    wait "$pid" || true
    cat "$log"
    fail "the build of $ws did not reach its hold with T.X done"
  fi
}

# Case i. Exclusion, which the reuse rests on. While a build of workspace `w` holds `w`'s lock, a second Lake process
# that builds `w` waits for it and writes nothing there until the build ends; the next build of `w` decides on what the
# second one wrote. `T.X` reads `T.E` early in the build, so a later check of the build may take its observation of
# `T.E`'s files again; `T.Slow` holds the build; `T.N` proves a fact of `eValue`, `T.E`'s value, and is decided after
# the hold. During the hold the test makes `eValue` 2 and starts `lake build T.E` in `w`.
# Pins: the second process prints that it waits, and `T.E.olean` stays as it was while the first build holds; the first
# build keeps `T.N` against the `T.E` it read; after it ends, the second rebuilds `T.E`; the next build compiles `T.N`
# against the new `T.E` and writes the `.olean` that a fresh compile of the same sources writes.
# Fails with `CASE i: FAIL` (a) when the second process does not wait, or writes `T.E.olean` while the first build
# holds (no exclusion: an observation of `T.E` that the first build reuses would then be stale); (b) when the first
# build does not keep `T.N` (it saw a write of the second); (c) when the next build keeps `T.N`, or its `.olean`
# differs from a fresh compile's (an observation outlived the build that made it).
# Control, last: the checks of (a) see a write during the hold. A second process with `LAKE_NO_BUILD_LOCK=1` takes no
# lock, so it must not print that it waits, and must change `T.E.olean` while the first build holds; that first build's
# result is not checked (it builds over a write that no lock ordered).
case_i() {
  local out=i/w/.lake/build/lib/lean/T rc
  mkdir -p i/w/T
  printf 'name = "w"\n[[lean_lib]]\nname = "T"\n' > i/w/lakefile.toml
  printf 'def eValue : Nat := 1\n' > i/w/T/E.lean
  write_w() {
    printf 'import T.E\ndef xs : Nat := eValue + %s\n' "$1" > i/w/T/X.lean
    { waiter; printf 'def slow : Nat := %s\n' "$1"; } > i/w/T/Slow.lean
  }
  { printf 'import T.Slow\nimport T.X\nimport T.E\n'; side_proof eValue; } > i/w/T/N.lean
  write_w 0
  touch "$GATES/release"
  test_run -d i/w build T.N || fail "the first build of w failed"
  # the round's edit changes only values that `T.N` does not use, so its decision keeps it
  write_w 1
  hold_build i/w i-first.log T.N
  local first=$pid
  cp "$out/E.olean" i-E-before.olean
  printf 'def eValue : Nat := 2\n' > i/w/T/E.lean
  "$LAKE" -d i/w build -v T.E > i-second.log 2>&1 &
  local second=$!
  for _ in $(seq 600); do
    grep -q 'waiting for another Lake process building' i-second.log && break
    kill -0 "$second" 2> /dev/null || break
    sleep 0.1
  done
  if ! grep -q 'waiting for another Lake process building' i-second.log; then
    cat i-second.log
    fail "a second Lake process building w did not wait for the build that holds w's lock"
  fi
  if ! kill -0 "$second" 2> /dev/null; then
    cat i-second.log
    fail "the second Lake process ended while the first build held w's lock"
  fi
  cmp -s i-E-before.olean "$out/E.olean" || fail "T.E.olean changed while the first build held w's lock"
  touch "$GATES/release"
  rc=0
  wait "$first" || rc=$?
  cat i-first.log
  [ "$rc" = 0 ] || fail "the first build failed (exit $rc)"
  grep -q 'Replayed T.N' i-first.log || fail "the first build did not keep T.N against the T.E it read before the hold"
  cp "$out/N.olean" i-N-old.olean
  rc=0
  wait "$second" || rc=$?
  cat i-second.log
  [ "$rc" = 0 ] || fail "the second build failed (exit $rc)"
  grep -q 'Built T.E' i-second.log || fail "the second build did not rebuild T.E"
  if cmp -s i-E-before.olean "$out/E.olean"; then fail "the second build left T.E.olean as it was"; fi
  rc=0
  "$LAKE" -d i/w build -v T.N > i-next.log 2>&1 || rc=$?
  cat i-next.log
  [ "$rc" = 0 ] || fail "the next build of w failed (exit $rc)"
  if grep -q 'Replayed T.N' i-next.log; then
    fail "the next build of w kept T.N against the T.E that the second build wrote"
  fi
  grep -q 'Built T.N' i-next.log || fail "the next build of w did not compile T.N"
  mkdir -p i-fresh
  cp -r i/w i-fresh/
  rm -rf i-fresh/w/.lake
  test_run -d i-fresh/w build T.N || fail "a fresh build of the same sources failed"
  # The comparison can fail: T.N's `.olean` from before the rewrite differs from the fresh one
  if cmp -s i-N-old.olean i-fresh/w/.lake/build/lib/lean/T/N.olean; then
    fail "control: T.N's .olean does not depend on eValue, so a comparison with a fresh compile cannot see a stale keep"
  fi
  cmp -s i-fresh/w/.lake/build/lib/lean/T/N.olean "$out/N.olean" ||
    fail "T.N's .olean from the next build of w differs from a fresh compile of the same sources"

  write_w 3
  hold_build i/w i-control-first.log T.N
  cp "$out/E.olean" i-E-control.olean
  printf 'def eValue : Nat := 3\n' > i/w/T/E.lean
  rc=0
  LAKE_NO_BUILD_LOCK=1 "$LAKE" -d i/w build -v T.E > i-control-second.log 2>&1 || rc=$?
  cat i-control-second.log
  [ "$rc" = 0 ] || fail "control: the second build, without the lock, failed (exit $rc)"
  if grep -q 'waiting for another Lake process building' i-control-second.log; then
    fail "control: a second build without the lock waited for the first"
  fi
  if cmp -s i-E-control.olean "$out/E.olean"; then
    fail "control: a second build without the lock left T.E.olean as it was during the hold, so the check of" \
      "T.E.olean could not see a write"
  fi
  touch "$GATES/release"
  wait "$pid" || true
  cat i-control-first.log
}

# Case ii. A package whose lock the build does not hold. Workspaces `a` and `b` require the path dependency `dep`,
# whose lock no build can take (a directory stands where its file would be), so `b` rebuilds `dep` while a build of
# `a`, which holds `a`'s lock alone, is held. `T.E` and `T.X` read `D` early in the build of `a` and publish its
# records; `T.Slow` holds the build and does not import `D`; `T.M`, decided after the hold, proves a fact of
# `sharedValue`, `D`'s value.
# - control round: nothing changes during the hold. `T.M`'s decision takes `D`'s record from the early reads (its line
#   `fact imports` names `D`), and `T.M` is kept: the race round's check of that line can fail in this setup.
# - race round: during the hold `b` rebuilds `D` with `sharedValue` 2, without waiting for `a`'s build.
# Pins: `T.M`'s decision sees `D`'s files again (the per-decision stats of a package whose lock the build does not
# hold), takes no record of `D` from before the rewrite, and compiles `T.M`, whose `.olean` is the one a fresh compile
# of the same sources writes.
# Fails with `CASE ii: FAIL` when `T.M`'s decision takes `D`'s record from before the rewrite, when the build keeps
# `T.M`, or when `T.M`'s `.olean` differs from a fresh compile's. This is also the removal control of the reuse's
# scope: a Lake that reuses observations in the build directory of a package whose lock it does not hold (here `dep`'s)
# takes `D`'s stale record in the race round, keeps `T.M` and fails this case.
case_ii() {
  local out=ii/a/.lake/build/lib/lean/T rc
  mkdir -p ii/dep/.lake/build.lock ii/a/T ii/b
  printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n' > ii/dep/lakefile.toml
  printf 'def sharedValue : Nat := 1\n' > ii/dep/D.lean
  for ws in a b; do
    printf 'name = "%s"\n[[require]]\nname = "shared"\npath = "../dep"\n' "$ws" > "ii/$ws/lakefile.toml"
  done
  printf '[[lean_lib]]\nname = "T"\n' >> ii/a/lakefile.toml
  # each round's edit changes only values that `T.M` does not use
  write_a() {
    printf 'import D\ndef early : Nat := sharedValue + %s\n' "$1" > ii/a/T/E.lean
    printf 'import T.E\nimport D\ndef xs : Nat := %s\n' "$1" > ii/a/T/X.lean
    { waiter; printf 'def slow : Nat := %s\n' "$1"; } > ii/a/T/Slow.lean
  }
  { printf 'import T.Slow\nimport T.X\nimport D\n'; side_proof sharedValue; } > ii/a/T/M.lean
  write_a 0
  touch "$GATES/release"
  test_run -d ii/a build T.M || fail "the first build of a failed"
  test_run -d ii/b build D || fail "the first build of D in b failed"
  cp "$out/M.olean" ii-M-old.olean
  # `fact imports` lists the importees whose records the decision took, sorted, comma-separated
  local took_d='usage cutoff: decision T\.M fact imports (.*,)?D(,| |$)'

  write_a 1
  hold_build ii/a ii-control.log T.M
  touch "$GATES/release"
  rc=0
  wait "$pid" || rc=$?
  cat ii-control.log
  [ "$rc" = 0 ] || fail "control: the build of a failed (exit $rc)"
  grep -q 'Replayed T.M' ii-control.log || fail "control: T.M was not kept, with nothing changed"
  grep -qE "$took_d" ii-control.log ||
    fail "control: T.M's decision took no record of D from the early reads, so the race round's check could not fail"

  write_a 2
  hold_build ii/a ii-race.log T.M
  printf 'def sharedValue : Nat := 2\n' > ii/dep/D.lean
  rc=0
  "$LAKE" -d ii/b build -v D > ii-b.log 2>&1 || rc=$?
  cat ii-b.log
  [ "$rc" = 0 ] || fail "b's build of D failed (exit $rc)"
  if grep -q 'waiting for another Lake' ii-b.log; then fail "b waited: the build of a holds a lock of dep"; fi
  touch "$GATES/release"
  rc=0
  wait "$pid" || rc=$?
  cat ii-race.log
  [ "$rc" = 0 ] || fail "the build of a failed (exit $rc)"
  if grep -qE "$took_d" ii-race.log; then
    fail "T.M's decision took the record of D read before b rewrote D: a stale observation of a package whose lock" \
      "this build does not hold"
  fi
  if grep -q 'Replayed T.M' ii-race.log; then
    fail "the build of a kept T.M against the D it read before the rewrite"
  fi
  grep -q 'Built T.M' ii-race.log || fail "the build of a did not compile T.M"
  mkdir -p ii-fresh
  cp -r ii/dep ii/a ii-fresh/
  rm -rf ii-fresh/dep/.lake ii-fresh/a/.lake
  test_run -d ii-fresh/a build T.M || fail "a fresh build of the same sources failed"
  # The comparison can fail: T.M's `.olean` compiled against the old D differs from the fresh one
  if cmp -s ii-M-old.olean ii-fresh/a/.lake/build/lib/lean/T/M.olean; then
    fail "control: T.M's .olean does not depend on sharedValue, so a comparison with a fresh compile cannot see a" \
      "stale keep"
  fi
  cmp -s ii-fresh/a/.lake/build/lib/lean/T/M.olean "$out/M.olean" ||
    fail "T.M's .olean from the build of a differs from a fresh compile of the same sources"
}

known=(i ii)
ran=0
for c in ${CASES:-${known[*]}}; do
  CASE=$c
  if [[ " ${known[*]} " != *" $c "* ]]; then fail "no such case"; fi
  echo "== case $c"
  "case_$c"
  echo "CASE $c: PASS"
  ran=$((ran + 1))
done
# a run that ran no case has checked nothing
if [ "$ran" = 0 ]; then
  echo "buildLockReuse: UNKNOWN: no case ran"
  exit 1
fi
