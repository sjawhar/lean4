#!/usr/bin/env bash
source ../common.sh

# The freshness guard of the usage cutoff's closure records on a large sweep (LINUX-4034). A decision takes a closure
# module's record from an earlier read of the build only if each file the record was read from has its recorded stamp
# after the decision started (`observedSince`, which `bindFacts` calls for each candidate of a sweep). A sweep of more
# than 64 candidates (`minRunsPerTask`) once read its stamps in tasks (`parallelMap`); every sweep now reads them in the
# caller's thread. This test is the case of such a sweep with one stale record in it.
#
# Case `sweep`. Workspaces `a` and `b` require the path dependency `dep`, whose build lock no build can take (a
# directory stands where its file would be), so `b` rebuilds `dep` while a build of `a` is held. `dep` has `D`, which
# defines `sharedValue`, and the library `G` of 80 modules. In `a`, `T.E` imports `D` and every module of `G`, and
# `T.X` imports `T.E` and `D`: both read that closure early in a build of `a` and publish its records. `T.Slow` holds
# the build and imports nothing. `T.M` imports `T.Slow`, `T.X` and `T.E` alone, and proves a fact of `sharedValue` by
# the side that holds, so that its `.olean` records which `D` it was compiled against. Its decision binds `D` and the
# modules of `G`, none of them a direct import, in its one read of the whole closure (UsageDecide's `prefetch` of the
# closure): one sweep of more than 64 records, `D`'s among them.
# - control round: nothing changes during the hold. `T.M`'s decision takes the records of `D` and of the 80 modules of
#   `G` (its line `fact imports`), and `T.M` is kept: the race round's check of that line can fail in this setup.
# - race round: during the hold `b` rebuilds `D` with `sharedValue` 2.
# Pins: `T.M`'s decision takes the records of the 80 modules of `G` and not `D`'s from before the rewrite, compiles
# `T.M`, and writes the `.olean` that a fresh compile of the same sources writes.
# Ends with `CASE sweep: PASS`. Fails with `CASE sweep: FAIL: WHY` when the decision takes fewer than 65 records of `G`
# (no large sweep), when it takes `D`'s record from before the rewrite, when the build keeps `T.M`, or when `T.M`'s
# `.olean` differs from a fresh compile's. The removal control is `observedSince` returning true without a stat: then
# `T.M`'s decision takes `D`'s stale record in the race round, keeps `T.M`, and the case fails.

./clean.sh
mkdir work
cd work
# The files that hold and release builds (`waiter`): under /tmp, which no compile's read record holds, so that they are
# not inputs of the modules that wait on them. On exit, a build that still holds is released and waited for.
GATES=$(mktemp -d /tmp/lake-usageCutoffSweepFresh-XXXXXX)
trap 'touch "$GATES/release" 2> /dev/null || true; wait; rm -rf "$GATES"' EXIT

# Store the Lake cache in the test directory, never the system cache
export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
# The checks' `usage cutoff: decision ...` lines that the test matches (with `-v`)
export LAKE_USAGE_CUTOFF_TRACE=1

CASE=sweep
# Prints the failed check and stops the test.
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

# Starts `lake -d a build -v T.M` in the background, with output `$1`, after the round's edit, and waits until `T.Slow`
# holds the build and `T.X` is done: its trace is written after the build started, so every read of the build before
# the hold is over. Sets `pid` to the build's process.
hold_build() {
  rm -f "$GATES/ready" "$GATES/release"
  # stamps older than two seconds stand for their bytes on every file system, so the early reads give records
  sleep 3
  touch started
  "$LAKE" -d a build -v T.M > "$1" 2>&1 &
  pid=$!
  for _ in $(seq 600); do
    test -f "$GATES/ready" && test a/.lake/build/lib/lean/T/X.trace -nt started && break
    kill -0 "$pid" 2> /dev/null || break
    sleep 0.1
  done
  if ! test -f "$GATES/ready" || ! test a/.lake/build/lib/lean/T/X.trace -nt started; then
    touch "$GATES/release"
    wait "$pid" || true
    cat "$1"
    fail "the build of a did not reach its hold with T.X done"
  fi
}

# The names in the last `fact imports` line of `T.M`'s decision in `$1` (sorted, comma-separated) that `$2` matches,
# counted
facts_of() {
  sed -n 's/.*usage cutoff: decision T\.M fact imports //p' "$1" | tail -n 1 | tr ',' '\n' | grep -cE "$2" || true
}

n=80
out=a/.lake/build/lib/lean/T
mkdir -p dep/.lake/build.lock dep/G a/T b
printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n[[lean_lib]]\nname = "G"\n' > dep/lakefile.toml
printf 'def sharedValue : Nat := 1\n' > dep/D.lean
for i in $(seq $n); do printf 'def g%s : Nat := %s\n' "$i" "$i" > "dep/G/M$i.lean"; done
for ws in a b; do
  printf 'name = "%s"\n[[require]]\nname = "shared"\npath = "../dep"\n' "$ws" > "$ws/lakefile.toml"
done
printf '[[lean_lib]]\nname = "T"\n' >> a/lakefile.toml
# each round's edit changes only values that `T.M` does not use
write_a() {
  { printf 'import D\n'; for i in $(seq $n); do printf 'import G.M%s\n' "$i"; done
    printf 'def early : Nat := sharedValue + %s\n' "$1"; } > a/T/E.lean
  printf 'import T.E\nimport D\ndef xs : Nat := %s\n' "$1" > a/T/X.lean
  { waiter; printf 'def slow : Nat := %s\n' "$1"; } > a/T/Slow.lean
}
{ printf 'import T.Slow\nimport T.X\nimport T.E\n'
  printf 'theorem side : sharedValue = 2 ∨ sharedValue = 1 := by first | exact Or.inl rfl | exact Or.inr rfl\n'
} > a/T/M.lean
write_a 0
touch "$GATES/release"
test_run -d a build T.M || fail "the first build of a failed"
test_run -d b build D || fail "the first build of D in b failed"
cp "$out/M.olean" M-old.olean
# `fact imports` names `D`
took_d='usage cutoff: decision T\.M fact imports (.*,)?D(,| |$)'

write_a 1
hold_build control.log
touch "$GATES/release"
rc=0
wait "$pid" || rc=$?
cat control.log
[ "$rc" = 0 ] || fail "control: the build of a failed (exit $rc)"
grep -q 'Replayed T.M' control.log || fail "control: T.M was not kept, with nothing changed"
grep -qE "$took_d" control.log ||
  fail "control: T.M's decision took no record of D from the early reads, so the race round's check could not fail"
g=$(facts_of control.log '^G\.M[0-9]+$')
[ "$g" -gt 64 ] || fail "control: T.M's decision took $g records of G's modules, not more than 64: no large sweep"

write_a 2
hold_build race.log
printf 'def sharedValue : Nat := 2\n' > dep/D.lean
rc=0
"$LAKE" -d b build -v D > b.log 2>&1 || rc=$?
cat b.log
[ "$rc" = 0 ] || fail "b's build of D failed (exit $rc)"
if grep -q 'waiting for another Lake' b.log; then fail "b waited: the build of a holds a lock of dep"; fi
touch "$GATES/release"
rc=0
wait "$pid" || rc=$?
cat race.log
[ "$rc" = 0 ] || fail "the build of a failed (exit $rc)"
g=$(facts_of race.log '^G\.M[0-9]+$')
[ "$g" -gt 64 ] || fail "T.M's decision took $g records of G's modules, not more than 64: no large sweep"
if grep -qE "$took_d" race.log; then
  fail "T.M's decision took the record of D read before b rewrote D, in a sweep of more than 64 records"
fi
if grep -q 'Replayed T.M' race.log; then fail "the build of a kept T.M against the D it read before the rewrite"; fi
grep -q 'Built T.M' race.log || fail "the build of a did not compile T.M"
mkdir -p fresh
cp -r dep a fresh/
rm -rf fresh/dep/.lake fresh/a/.lake
test_run -d fresh/a build T.M || fail "a fresh build of the same sources failed"
# The comparison can fail: T.M's `.olean` compiled against the old D differs from the fresh one
if cmp -s M-old.olean fresh/a/.lake/build/lib/lean/T/M.olean; then
  fail "control: T.M's .olean does not depend on sharedValue, so a comparison with a fresh compile cannot see a stale" \
    "keep"
fi
cmp -s fresh/a/.lake/build/lib/lean/T/M.olean "$out/M.olean" ||
  fail "T.M's .olean from the build of a differs from a fresh compile of the same sources"
echo "CASE $CASE: PASS"
