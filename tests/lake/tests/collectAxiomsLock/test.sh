#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# `lake collect-axioms`, which `#print axioms` in a `module` runs for imported declarations whose bodies the module has
# not loaded, holds the workspace's build lock from its setup to the end of its query, so that it never reads import
# artifacts that a build deletes and writes part by part. In the compile of a module that a build runs, it borrows that
# build's lock (`LAKE_BUILD_LOCK_HOLDER`, which the build passes to the processes it spawns), since the build waits for
# the compile: T.Audit, a `module` that runs `#print axioms a`, does not stop the build. Outside a build (`lean
# CheckMod.lean`), the query answers when no build runs, and waits for a build that holds the lock, also when its
# environment names that build as the holder but it is not the build's descendant.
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
slow() { printf '#eval IO.FS.writeFile "slow.started" ""\n#eval IO.sleep 15000\ndef n : Nat := %s\n' "$1" > T/Slow.lean; }

AX="'a' depends on axioms: [ax]"

# In the build: T.Audit's query borrows the build's lock
lake_out build -v
match_text "Built T.Audit" produced.out
match_text "$AX" produced.out

# No build runs: the query takes the lock and answers
LEAN_PATH=.lake/build/lib/lean lean CheckMod.lean > check0.out 2>&1
cat check0.out
match_text "$AX" check0.out

# check_waits N [forge]: while a build of T.Slow (with `n := N`) holds the lock, `lean CheckMod.lean` (with `forge`, its
# environment naming that build as the holder of the workspace's lock) is still running 5 s later, and answers once the
# build has ended
check_waits() {
  local n=$1 forge=${2:-} build query i
  local -a env=()
  rm -f slow.started
  slow "$n"
  "$LAKE" build T.Slow > "slow$n.log" 2>&1 &
  build=$!
  for i in $(seq 300); do [ -f slow.started ] && break; sleep 0.1; done
  test_exp -f slow.started
  [ -z "$forge" ] || env=("LAKE_BUILD_LOCK_HOLDER=$build $(realpath .lake/build.lock)")
  echo "query environment: ${env[*]:-(no holder)}"
  env "${env[@]}" LEAN_PATH=.lake/build/lib/lean lean CheckMod.lean > "check$n.out" 2>&1 &
  query=$!
  sleep 5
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
check_waits 1
check_waits 2 forge

# Cleanup
rm -f produced.out
