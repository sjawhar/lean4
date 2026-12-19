#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# `lake collect-axioms`, which `#print axioms` in a `module` runs for imported declarations whose bodies the module has
# not loaded, holds the workspace's build lock from its setup to the end of its query, so that it never reads import
# artifacts that a build deletes and writes part by part. In the compile of a module that a build runs, it holds the
# lock through the descriptor that the compile inherited from the build (`LAKE_BUILD_LOCK_FD`), which the build waits
# for; otherwise it takes the lock. The lock belongs to the open file that the inherited descriptors share, and the
# build releases it by closing its descriptor, so it lasts until the last process that inherited it has exited.
#
# - in_build: T.Audit, a `module` that runs `#print axioms a`, does not stop the build.
# - no_build, waits: outside a build (`lean CheckMod.lean`), the query answers when no build runs, and waits for a
#   build that holds the lock: also with an environment that names its own ancestor as the holder of the lock
#   (`LAKE_BUILD_LOCK_HOLDER`), names a descriptor that is not open, names a descriptor of another file, or names a
#   descriptor of the lock file that does not hold the lock.
# - killed_build: the build is killed while the compile of T.Late, which then runs `#print axioms a`, goes on: the
#   query answers and the compile ends.
# - ended_build: the build ends while a process that the compile of T.Bg started, which then runs `lean
#   CheckMod.lean`, goes on: a new build waits for that process, and its query answers.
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
    fd-closed) env "${QUERY_ENV[@]}" LAKE_BUILD_LOCK_FD=200 lean CheckMod.lean > "check$n.out" 2>&1 & ;;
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
# compile inherited and answers (`#guard_msgs` prints nothing when the message matches), and the compile ends
killed_build() {
  local build compiler i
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
  rm -f late.pid late.done
  "$LAKE" build T.Late > late-build.log 2>&1 &
  build=$!
  for i in $(seq 300); do [ -f late.pid ] && break; sleep 0.1; done
  if [ ! -f late.pid ]; then
    cat late-build.log
    echo "FAILURE: the compile of T.Late did not start in 30 s"
    kill -9 "$build" || true
    return 1
  fi
  kill -9 "$build"
  wait "$build" || true
  compiler=$(cat late.pid)
  echo "build $build killed; compile $compiler goes on"
  for i in $(seq 600); do [ -f late.done ] && break; sleep 0.1; done
  if [ ! -f late.done ]; then
    echo "FAILURE: the query of the compile of the killed build did not answer in 60 s"
    pkill -9 -P "$compiler" || true
    kill -9 "$compiler" || true
    return 1
  fi
  echo "the query of the compile of the killed build answered"
  for i in $(seq 300); do kill -0 "$compiler" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$compiler" 2>/dev/null; then
    echo "FAILURE: the compile of the killed build did not end"
    kill -9 "$compiler" || true
    return 1
  fi
  # no process holds the lock any more
  lake_out build T.A
  no_match_text "waiting for another Lake process" produced.out
}

# The build ends while a process that the compile of T.Bg started goes on: a new build waits for it, and its query
# answers
ended_build() {
  cat > T/Bg.lean <<'EOF'
#eval discard <| IO.Process.spawn { cmd := "sh", stdin := .null, stdout := .null, stderr := .null, args := #["-c",
  "sleep 4; LEAN_PATH=.lake/build/lib/lean lean CheckMod.lean > bg.out 2>&1; touch bg.done"] }
EOF
  rm -f bg.out bg.done
  lake_out build T.Bg
  test_exp ! -f bg.done
  lake_out build T.A
  match_text "waiting for another Lake process" produced.out
  test_exp -f bg.done
  cat bg.out
  match_text "$AX" bg.out
}

in_build
no_build
waits 1 plain
waits 2 holder-token
waits 3 fd-closed
waits 4 fd-other
waits 5 fd-lock
killed_build
ended_build

# Cleanup
rm -f produced.out
