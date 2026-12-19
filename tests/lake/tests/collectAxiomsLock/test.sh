#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# `lake collect-axioms`, which `#print axioms` in a `module` runs for imported declarations whose bodies the module has
# not loaded, holds the workspace's build lock from its setup to the end of its query, so that it never reads import
# artifacts that a build deletes and writes part by part. A build passes its lock's descriptor (close-on-exec in the
# build) to the compile of a module alone (`LAKE_BUILD_LOCK_FD`); the compile makes it close-on-exec at startup and
# passes it to its `lake collect-axioms` alone, which holds the lock through it, since the build waits for the compile.
# Otherwise the query takes the lock. The lock belongs to the open file that these descriptors share, and the build
# releases it by closing its descriptor, so it lasts until the last process that got it has exited.
#
# - in_build: T.Audit, a `module` that runs `#print axioms a`, does not stop the build.
# - no_build, waits: outside a build (`lean CheckMod.lean`), the query answers when no build runs, and waits for a
#   build that holds the lock: also with an environment that names its own ancestor as the holder of the lock
#   (`LAKE_BUILD_LOCK_HOLDER`), names a closed descriptor, names a descriptor of another file, or names a descriptor of
#   the lock file that does not hold the lock.
# - killed_build: the build is killed while the compile of T.Late, which then runs `#print axioms a`, goes on: the
#   query answers, and the compile ends with code 0 and writes its `.olean`.
# - killed_compile: the compile of T.KC is killed while a process it started goes on: that process holds no lock, and
#   a new build does not wait for it.
# - ended_build: the build ends while a process that the compile of T.Bg started, which then runs `lean
#   CheckMod.lean`, goes on: that process holds no lock, a new build does not wait for it, and its query answers.
# - config_init: in the workspace `cfg`, whose `lakefile.lean` imports `Helper`, the initializer of `Helper` starts a
#   process when it runs in a Lake told of a build's lock, the `lake collect-axioms` of T.Audit: that process holds no
#   lock, since Lake makes the descriptor close-on-exec before it loads a configuration, and a new build does not wait
#   for it.
# ---

export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
mkdir -p work
cd work

printf 'name = "t"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
mkdir T
printf 'module\npublic axiom ax : True\npublic theorem a : True := ax\n' > T/A.lean
printf 'module\nimport T.A\n#print axioms a\n' > T/Audit.lean
printf 'module\npublic import T.A\nimport T.Audit\n' > T.lean
printf 'module\nimport T.A\n#print axioms a\n' > CheckMod.lean
# slow N: T/Slow.lean, whose compile writes slow.started and then sleeps
slow() { printf '#eval IO.FS.writeFile "slow.started" ""\n#eval IO.sleep 10000\ndef n : Nat := %s\n' "$1" > T/Slow.lean; }

AX="'a' depends on axioms: [ax]"
QUERY_ENV=(LEAN_PATH=.lake/build/lib/lean)

# T.Audit's query holds the build's lock through the descriptor it inherited
in_build() {
  lake_out build -v
  match_text "Built T.Audit" produced.out
  match_text "$AX" produced.out
}

# No build runs: the query takes the lock and answers
no_build() {
  env "${QUERY_ENV[@]}" lean CheckMod.lean > check0.out 2>&1
  cat check0.out
  match_text "$AX" check0.out
}

# waits N MODE: while a build of T.Slow (with `n := N`) holds the lock, `lean CheckMod.lean`, with the environment and
# descriptors of MODE, is still running 4 s later, and answers once the build has ended
waits() {
  local n=$1 mode=$2 build query i lockfile
  rm -f slow.started
  slow "$n"
  "$LAKE" build T.Slow > "slow$n.log" 2>&1 &
  build=$!
  for i in $(seq 300); do [ -f slow.started ] && break; sleep 0.1; done
  test_exp -f slow.started
  lockfile=$(realpath .lake/build.lock)
  echo "query: $mode"
  case $mode in
    plain) env "${QUERY_ENV[@]}" lean CheckMod.lean > "check$n.out" 2>&1 & ;;
    holder-token) env "${QUERY_ENV[@]}" LAKE_BUILD_LOCK_HOLDER="$$ $lockfile" lean CheckMod.lean > "check$n.out" 2>&1 & ;;
    fd-closed) env "${QUERY_ENV[@]}" LAKE_BUILD_LOCK_FD=200 lean CheckMod.lean > "check$n.out" 2>&1 200>&- & ;;
    fd-other) env "${QUERY_ENV[@]}" LAKE_BUILD_LOCK_FD=9 lean CheckMod.lean > "check$n.out" 2>&1 9<lakefile.toml & ;;
    fd-lock) env "${QUERY_ENV[@]}" LAKE_BUILD_LOCK_FD=9 lean CheckMod.lean > "check$n.out" 2>&1 9<"$lockfile" & ;;
  esac
  query=$!
  sleep 4
  kill -0 "$build"
  if kill -0 "$query" 2>/dev/null; then
    echo "the query waits for the build"
  else
    cat "check$n.out"
    echo "FAILURE: the query ended while the build held the lock"
    wait "$build" || true
    return 1
  fi
  wait "$build"
  wait "$query"
  cat "check$n.out"
  match_text "$AX" "check$n.out"
}

# The build is killed while the compile of T.Late goes on: its query holds the lock through the descriptor that the
# compile got from the build and answers (`#guard_msgs` prints nothing when the message matches), and the compile ends
# with code 0 and writes its `.olean`. The build runs under `reap.py`, a subreaper (Linux's `PR_SET_CHILD_SUBREAPER`),
# so that the compile becomes its child once the build is killed, and its exit code can be read.
killed_build() {
  local rc
  if [ "$(uname)" != Linux ]; then
    echo "killed_build: SKIPPED: the subreaper is Linux-only"
    return 0
  fi
  cat > T/Late.lean <<'EOF'
module
import T.A
#eval (do IO.FS.writeFile "late.pid" (toString (← IO.Process.getPID)) : IO Unit)
#eval IO.sleep 6000
/-- info: 'a' depends on axioms: [ax] -/
#guard_msgs in
#print axioms a
#eval IO.FS.writeFile "late.done" ""
EOF
  cat > reap.py <<'EOF'
import ctypes, os, subprocess, sys, time

libc = ctypes.CDLL(None, use_errno=True)
if libc.prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
    sys.exit("FAILURE: prctl(PR_SET_CHILD_SUBREAPER) failed")

def children(pid):
    found = []
    for p in os.listdir("/proc"):
        try:
            stat = open(f"/proc/{p}/stat").read()
        except (OSError, ValueError):
            continue
        if p.isdigit() and int(stat.rsplit(")", 1)[1].split()[1]) == pid:
            found.append(int(p))
    return found

with open("late-build.log", "w") as log:
    build = subprocess.Popen([os.environ["LAKE"], "build", "T.Late"], stdout=log, stderr=subprocess.STDOUT)
deadline = time.time() + 30
while not os.path.exists("late.pid"):
    if time.time() > deadline:
        build.kill()
        build.wait()
        print(open("late-build.log").read())
        sys.exit("FAILURE: the compile of T.Late did not start in 30 s")
    time.sleep(0.1)
compiler = int(open("late.pid").read())
build.kill()
build.wait()
print(f"build {build.pid} killed; compile {compiler} goes on", flush=True)
deadline = time.time() + 60
while True:
    pid, status = os.waitpid(compiler, os.WNOHANG)
    if pid == compiler:
        break
    if time.time() > deadline:
        for p in children(compiler):
            os.kill(p, 9)
        os.kill(compiler, 9)
        os.waitpid(compiler, 0)
        sys.exit("FAILURE: the compile of the killed build did not end in 60 s")
    time.sleep(0.1)
code = os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status)
print(f"the compile of the killed build exited with code {code}")
sys.exit(code)
EOF
  rm -f late.pid late.done .lake/build/lib/lean/T/Late.olean
  rc=0
  LAKE="$LAKE" python3 reap.py || rc=$?
  cat late-build.log
  test_exp "$rc" = 0
  test_exp -f late.done
  test_exp -f .lake/build/lib/lean/T/Late.olean
  no_match_text "error" late-build.log
  # no process holds the lock any more
  lake_out build T.A
  no_match_text "waiting for another Lake process" produced.out
}

# The compile of T.KC is killed while a process that it started goes on: that process holds no lock, and a new build
# does not wait for it
killed_compile() {
  local build compiler child i
  cat > T/KC.lean <<'EOF'
#eval (do
  let c ← IO.Process.spawn { cmd := "sleep", args := #["60"], stdin := .null, stdout := .null, stderr := .null }
  IO.FS.writeFile "kc.child" (toString c.pid)
  IO.FS.writeFile "kc.pid" (toString (← IO.Process.getPID)) : IO Unit)
#eval IO.sleep 60000
EOF
  rm -f kc.pid kc.child
  "$LAKE" build T.KC > kc-build.log 2>&1 &
  build=$!
  for i in $(seq 300); do [ -f kc.pid ] && break; sleep 0.1; done
  if [ ! -f kc.pid ]; then
    cat kc-build.log
    echo "FAILURE: the compile of T.KC did not start in 30 s"
    kill -9 "$build" || true
    return 1
  fi
  compiler=$(cat kc.pid)
  child=$(cat kc.child)
  kill -9 "$compiler"
  wait "$build" || true
  echo "compile $compiler killed; its process $child goes on"
  kill -0 "$child"
  lake_out build T.A
  kill -9 "$child" || true
  no_match_text "waiting for another Lake process" produced.out
}

# The build ends while a process that the compile of T.Bg started goes on: that process holds no lock, so a new build
# does not wait for it, and the query it then runs takes the lock and answers
ended_build() {
  local i
  cat > T/Bg.lean <<'EOF'
#eval discard <| IO.Process.spawn { cmd := "sh", stdin := .null, stdout := .null, stderr := .null, args := #["-c",
  "sleep 4; LEAN_PATH=.lake/build/lib/lean lean CheckMod.lean > bg.out 2>&1; touch bg.done"] }
EOF
  rm -f bg.out bg.done
  lake_out build T.Bg
  test_exp ! -f bg.done
  lake_out build T.A
  no_match_text "waiting for another Lake process" produced.out
  for i in $(seq 300); do [ -f bg.done ] && break; sleep 0.1; done
  test_exp -f bg.done
  cat bg.out
  match_text "$AX" bg.out
}

# A `lake collect-axioms` loads a configuration whose import starts a process: that process holds no lock. `Helper`'s
# `.olean` is in the workspace's library directory, which is on the search path of the configuration in the build (by
# `LEAN_PATH`) and in the `lake collect-axioms` of a compile (by the `LEAN_PATH` Lake gives the compile).
config_init() {
  local sleeper rc=0
  mkdir -p cfg/T cfg/helper cfg/.lake/build/lib/lean
  cat > cfg/helper/Helper.lean <<'EOF'
initialize do
  if (← IO.getEnv "LAKE_BUILD_LOCK_FD").isSome then
    let c ← IO.Process.spawn { cmd := "sleep", args := #["60"], stdin := .null, stdout := .null, stderr := .null }
    IO.FS.writeFile "init-sleep.pid" (toString c.pid)
EOF
  (cd cfg/helper && lean -o ../.lake/build/lib/lean/Helper.olean Helper.lean)
  cat > cfg/lakefile.lean <<'EOF'
import Lake
import Helper
open Lake DSL
package t
@[default_target] lean_lib T
EOF
  cp T/A.lean T/Audit.lean cfg/T/
  printf 'module\npublic import T.A\nimport T.Audit\n' > cfg/T.lean
  cd cfg
  export LEAN_PATH="$PWD/.lake/build/lib/lean"
  rm -f init-sleep.pid
  lake_out build -v
  match_text "Built T.Audit" produced.out
  match_text "$AX" produced.out
  test_exp -f init-sleep.pid
  sleeper=$(cat init-sleep.pid)
  echo "the initializer of the configuration in lake collect-axioms started $sleeper"
  kill -0 "$sleeper"
  lake_out build T.A || rc=$?
  kill -9 "$sleeper" || true
  unset LEAN_PATH
  cd ..
  test_exp "$rc" = 0
  no_match_text "waiting for another Lake process" cfg/produced.out
}

in_build
no_build
waits 1 plain
waits 2 holder-token
waits 3 fd-closed
waits 4 fd-other
waits 5 fd-lock
killed_build
killed_compile
ended_build
config_init

# Cleanup
rm -f produced.out
