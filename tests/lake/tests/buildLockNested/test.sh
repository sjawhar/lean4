#!/usr/bin/env bash
source ../common.sh
PYTHON="${PYTHON:-python3}"

# Build locks: each package's `.lake/build.lock`, never waited for when an ancestor holds it, and never taken from a
# stale holder file.

./clean.sh
mkdir -p work
cd work
unset LAKE_NO_BUILD_LOCK
export LAKE_ARTIFACT_CACHE=false
# A compile gets only `LEAN_PATH`, `PATH`, the variables that `LAKE_LEAN_ENV` names and the build locks that the build
# holds (`LAKE_HELD_BUILD_LOCKS`), so the nested-build cases name their variables in `LAKE_LEAN_ENV`. The nested Lake
# runs with the compile's `PATH`, so it is given by its full path.
nested_lake=$(command -v "$LAKE")

# `dep` is a path dependency of the workspaces `a`, `b`, `n`, `m`, `c` and `k`. Its `Dep.Slow` keeps `lean` busy for
# 4 s.
mkdir -p dep/Dep a b n s m c
printf 'name = "dep"\ndefaultTargets = ["Dep"]\n[[lean_lib]]\nname = "Dep"\n' > dep/lakefile.toml
printf 'import Dep.Slow\n' > dep/Dep.lean
printf '%s\n' '-- Keeps `lean` busy long enough for the test to act while the build is running.' \
  '#eval IO.sleep 4000' 'def slow : Nat := 0' > dep/Dep/Slow.lean
# Writes the configuration of the workspace `$1`, which requires `dep` and has the library `$2`.
dep_ws() {
  { printf 'name = "%s"\ndefaultTargets = ["%s"]\n' "$1" "$2"
    printf '[[require]]\nname = "dep"\npath = "../dep"\n[[lean_lib]]\nname = "%s"\n' "$2"; } > "$1/lakefile.toml"
}
for ws in a b; do
  dep_ws "$ws" "${ws^^}"
  printf 'import Dep\n' > "$ws/${ws^^}.lean"
done

# Makes the lock file `$2` come after `$1` in the order Lake takes build locks (device, then inode): two new files in
# this directory, compared, become the two lock files through hard links, the lower one `$1`. A file system that puts
# the two on different devices still gives an order, which the comparison takes too.
order_after() {
  local a b da ia db ib
  a=$(mktemp -p . lock.XXXXXX) b=$(mktemp -p . lock.XXXXXX)
  read -r da ia < <(stat -c '%d %i' "$a")
  read -r db ib < <(stat -c '%d %i' "$b")
  if [ "$da" -gt "$db" ] || { [ "$da" = "$db" ] && [ "$ia" -gt "$ib" ]; }; then local t=$a; a=$b; b=$t; fi
  ln -f "$a" "$1" && ln -f "$b" "$2" && rm -f "$a" "$b"
}

# Wait (up to 60 s) until `lean` has been started on `Dep.Slow`.
wait_for_slow() {
  for _ in $(seq 600); do
    test -f dep/.lake/build/ir/Dep/Slow.setup.json && return 0
    sleep 0.1
  done
  return 1
}

# L-1: a build of another workspace that requires the same path dependency waits while the first builds it, instead of
# writing the dependency's build directory at the same time.
"$LAKE" -d a build > a.log 2>&1 &
pid=$!
test_cmd wait_for_slow
test_cmd "$LAKE" -d b build > b.log 2>&1
match_pat "waiting for another Lake process building package dep" b.log
test_cmd wait "$pid"
test_exp -f dep/.lake/build.lock.holder

# L-2: a Lake build run from inside a build that holds a lock it needs, by a program that is not Lake (here `lean`,
# which elaborates `N.Nested`), fails at once and names the holder: for a build of the dependency, and for a build of
# the same root. Without that, the nested build would wait for its ancestor forever, which `timeout` would end. `dep`
# is built as a root once first, so that it has a manifest and its nested build goes through the build's locks, not a
# first resolve's.
test_run -d dep build
dep_ws n N
mkdir -p n/N
printf 'import N.Nested\n' > n/N.lean
cat > n/N/Nested.lean <<'EOF'
import Dep
/-! Runs two nested Lake builds from inside the build of this module, and records how they end. -/
def nested (which : String) : IO Unit := do
  let env (v : String) : IO String := return (← IO.getEnv v).get!
  let r ← IO.Process.output
    {cmd := ← env "NESTED_LAKE", args := #["-d", ← env s!"NESTED_{which.toUpper}", "build"]}
  IO.FS.writeFile s!"{← env "NESTED_OUT"}/nested-{which}.out" s!"{r.exitCode}\n{r.stdout}{r.stderr}"
#eval nested "dep"
#eval nested "root"
EOF
LAKE_LEAN_ENV=NESTED_LAKE,NESTED_DEP,NESTED_ROOT,NESTED_OUT \
  NESTED_LAKE="$nested_lake" NESTED_DEP="$PWD/dep" NESTED_ROOT="$PWD/n" NESTED_OUT="$PWD" \
  test_cmd timeout 300 "$LAKE" -d n build
for which in dep root; do
  test_cmd_fails test "$(head -1 nested-$which.out)" = 0
  match_pat "is held by Lake process [0-9]+, which this one runs under" nested-$which.out
done

# L-3: a holder file that names an ancestor while a process that is not one holds the lock, and does not name itself
# there, is stale: the build waits for that holder instead of failing.
printf 'name = "s"\ndefaultTargets = ["S"]\n[[lean_lib]]\nname = "S"\n' > s/lakefile.toml
printf 'def s : Nat := 0\n' > s/S.lean
mkdir -p s/.lake
# This shell's PID and PID namespace (the device and inode of `/proc/self/ns/pid`), as a holder writes them
printf '%s %s\n' "$$" "$(stat -L -c '%d:%i' /proc/self/ns/pid)" > s/.lake/build.lock.holder
"$PYTHON" -c 'import fcntl, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(5)' s/.lake/build.lock held.ready &
holder=$!
for _ in $(seq 100); do test -f held.ready && break; sleep 0.1; done
test_exp -f held.ready
test_cmd "$LAKE" -d s build > s.log 2>&1
match_pat "waiting for another Lake process building this workspace" s.log
no_match_pat "which this one runs under" s.log
test_cmd wait "$holder"

# L-4: a nested build fails at once when an ancestor holds any lock it needs, also when another lock of its set, which a
# process that is not an ancestor holds, comes first in the order the locks are taken (`order_after` makes it so). `c`
# requires `dep`; a process that is not Lake holds `c`'s lock until the outer build of `m` ends, as a build of `c`
# waiting for `dep` would. The build of `m` holds `dep`'s lock and runs a nested build of `c` from `M.Nested`: if that
# build waited for `c`'s lock before it looked at `dep`'s, each would wait for the other, which `timeout` would end.
dep_ws c C
printf 'import Dep\n' > c/C.lean
test_run -d c build
dep_ws m M
mkdir -p m/M
printf 'import M.Nested\n' > m/M.lean
cat > m/M/Nested.lean <<'EOF'
import Dep
/-! Runs a nested Lake build of another workspace that requires `dep` from inside the build of this module. -/
#eval show IO Unit from do
  let env (v : String) : IO String := return (← IO.getEnv v).get!
  let r ← IO.Process.output {cmd := ← env "NESTED_LAKE", args := #["-d", ← env "NESTED_C", "build"]}
  IO.FS.writeFile s!"{← env "NESTED_OUT"}/nested-c.out" s!"{r.exitCode}\n{r.stdout}{r.stderr}"
EOF
rm -f outer.done c.ready
test_cmd order_after c/.lake/build.lock dep/.lake/build.lock
"$PYTHON" -c 'import fcntl, os, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
for _ in range(2000):
    if os.path.exists(sys.argv[3]): break
    time.sleep(0.1)' c/.lake/build.lock c.ready outer.done &
holder=$!
for _ in $(seq 100); do test -f c.ready && break; sleep 0.1; done
test_exp -f c.ready
rc=0
LAKE_LEAN_ENV=NESTED_LAKE,NESTED_C,NESTED_OUT NESTED_LAKE="$nested_lake" NESTED_C="$PWD/c" NESTED_OUT="$PWD" \
  timeout 120 "$LAKE" -d m build > m.log 2>&1 || rc=$?
touch outer.done
test_cmd wait "$holder"
cat m.log
test_exp "$rc" = 0
test_cmd_fails test "$(head -1 nested-c.out)" = 0
match_pat "build lock '.*dep/.lake/build.lock' is held by Lake process [0-9]+, which this one runs under" nested-c.out

# L-5: a nested build never waits for a lock that comes before one its ancestors hold, also when it needs none of
# theirs: `tool` requires nothing, and a process that is not Lake holds `tool`'s lock until the outer build of `k`
# ends, as a build of a workspace that requires `tool` and `dep` would while it waits for `dep`. The build of `k` holds
# `dep`'s lock, which comes after `tool`'s (`order_after`), and runs a nested build of `tool`: if that build waited for
# `tool`'s lock, each would wait for the other, which `timeout` would end.
mkdir -p tool k/K
printf 'name = "tool"\ndefaultTargets = ["Tool"]\n[[lean_lib]]\nname = "Tool"\n' > tool/lakefile.toml
printf 'def tool : Nat := 0\n' > tool/Tool.lean
test_run -d tool build
dep_ws k K
printf 'import K.Nested\n' > k/K.lean
cat > k/K/Nested.lean <<'EOF'
import Dep
/-! Runs a nested Lake build of a workspace that shares no package with this one from inside the build of this
module. -/
#eval show IO Unit from do
  let env (v : String) : IO String := return (← IO.getEnv v).get!
  let r ← IO.Process.output {cmd := ← env "NESTED_LAKE", args := #["-d", ← env "NESTED_TOOL", "build"]}
  IO.FS.writeFile s!"{← env "NESTED_OUT"}/nested-tool.out" s!"{r.exitCode}\n{r.stdout}{r.stderr}"
EOF
rm -f outer.done tool.ready
test_cmd order_after tool/.lake/build.lock dep/.lake/build.lock
"$PYTHON" -c 'import fcntl, os, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
for _ in range(2000):
    if os.path.exists(sys.argv[3]): break
    time.sleep(0.1)' tool/.lake/build.lock tool.ready outer.done &
holder=$!
for _ in $(seq 100); do test -f tool.ready && break; sleep 0.1; done
test_exp -f tool.ready
rc=0
LAKE_LEAN_ENV=NESTED_LAKE,NESTED_TOOL,NESTED_OUT NESTED_LAKE="$nested_lake" NESTED_TOOL="$PWD/tool" NESTED_OUT="$PWD" \
  timeout 120 "$LAKE" -d k build > k.log 2>&1 || rc=$?
touch outer.done
test_cmd wait "$holder"
cat k.log
test_exp "$rc" = 0
test_cmd_fails test "$(head -1 nested-tool.out)" = 0
pat="build lock '.*tool/.lake/build.lock' is held by another process, and this Lake runs inside a build"
match_pat "$pat that holds a build lock that comes after it" nested-tool.out
