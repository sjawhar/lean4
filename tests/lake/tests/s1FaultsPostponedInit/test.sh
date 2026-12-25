#!/usr/bin/env bash
# Probe for S1Faults (LINUX-2693), never merged: a module under `compiler.postponeCompile` with an `initialize`, and a
# `meta` importer that evaluates the initialized reference at compile time. The control is the same pair without
# `compiler.postponeCompile`. Prints each build's exit status and every interpreter line, and whether the IR part
# `leanir` wrote names A's initializer.
source ../common.sh
export LAKE_ARTIFACT_CACHE=false
unset LAKE_USAGE_DECISIONS
rm -rf work
run() {
  local name=$1 opts=$2 rc=0
  mkdir -p "work/$name/T"
  cd "work/$name"
  printf 'name = "test"\ndefaultTargets = ["T"]\n%s[[lean_lib]]\nname = "T"\n' "$opts" > lakefile.toml
  printf 'module\nimport T.X\n' > T.lean
  printf 'module\npublic initialize aRef : IO.Ref Nat ← IO.mkRef 0\n' > T/A.lean
  printf 'module\npublic meta import T.A\n#eval show IO Unit from do IO.println s!"aRef: {← aRef.get}"\n' > T/X.lean
  LAKE_CACHE_DIR=$PWD/.cache "$LAKE" build -v > build.log 2>&1 || rc=$?
  echo "== $name: lake build exit $rc"
  grep -nE 'aRef: |interpreter|terminate called|exited with code|error:' build.log || echo "$name: no such line"
  if [ -f .lake/build/lib/lean/T/A.ir ]; then
    if grep -qa 'initFn' .lake/build/lib/lean/T/A.ir; then echo "$name: A.ir names an initFn"
    else echo "$name: A.ir names no initFn"; fi
  else
    echo "$name: no A.ir"
  fi
  cd ../..
}
run postponed $'[leanOptions]\ncompiler.postponeCompile = true\n'
run control ''
echo "PROBE done"
