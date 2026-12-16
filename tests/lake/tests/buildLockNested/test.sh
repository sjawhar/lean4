#!/usr/bin/env bash
source ../common.sh
PYTHON="${PYTHON:-python3}"

# Build locks: each package's `.lake/build.lock`, never waited for when an ancestor holds it, and never taken from a stale
# holder file.

./clean.sh
mkdir -p work
cd work
unset LAKE_NO_BUILD_LOCK
export LAKE_ARTIFACT_CACHE=false

# `dep` is a path dependency of the workspaces `a`, `b` and `n`. Its `Dep.Slow` keeps `lean` busy for 4 s.
mkdir -p dep/Dep a b n s
printf 'name = "dep"\ndefaultTargets = ["Dep"]\n[[lean_lib]]\nname = "Dep"\n' > dep/lakefile.toml
printf 'import Dep.Slow\n' > dep/Dep.lean
printf '%s\n' '-- Keeps `lean` busy long enough for the test to act while the build is running.' \
  '#eval IO.sleep 4000' 'def slow : Nat := 0' > dep/Dep/Slow.lean
for ws in a b; do
  printf 'name = "%s"\ndefaultTargets = ["%s"]\n[[require]]\nname = "dep"\npath = "../dep"\n[[lean_lib]]\nname = "%s"\n' \
    "$ws" "${ws^^}" "${ws^^}" > "$ws/lakefile.toml"
  printf 'import Dep\n' > "$ws/${ws^^}.lean"
done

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

# L-2: a Lake build run from inside a build that holds the lock it needs, by a program that is not Lake (here `lean`,
# which elaborates `N.Nested`), fails at once and names the holder of the first lock it needs in real-path order: for a
# build of the dependency, the dependency's; for a build of the same root, the dependency's too, before its root's.
# Without that, the root build would wait for its ancestor forever, which `timeout` would end.
printf 'name = "n"\ndefaultTargets = ["N"]\n[[require]]\nname = "dep"\npath = "../dep"\n[[lean_lib]]\nname = "N"\n' > n/lakefile.toml
mkdir -p n/N
printf 'import N.Nested\n' > n/N.lean
cat > n/N/Nested.lean <<'EOF'
import Dep
/-! Runs two nested Lake builds from inside the build of this module, and records how they end. -/
def nested (which : String) : IO Unit := do
  let env (v : String) : IO String := return (← IO.getEnv v).get!
  let r ← IO.Process.output {cmd := ← env "NESTED_LAKE", args := #["-d", ← env s!"NESTED_{which.toUpper}", "build"]}
  IO.FS.writeFile s!"{← env "NESTED_OUT"}/nested-{which}.out" s!"{r.exitCode}\n{r.stdout}{r.stderr}"
#eval nested "dep"
#eval nested "root"
EOF
NESTED_LAKE="$LAKE" NESTED_DEP="$PWD/dep" NESTED_ROOT="$PWD/n" NESTED_OUT="$PWD" \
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
printf '%s \n' "$$" > s/.lake/build.lock.holder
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
