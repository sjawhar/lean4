#!/usr/bin/env bash
# Probe for S1Faults (LINUX-2693), never merged: a module under `compiler.postponeCompile` with an `initialize`, and a
# `meta` importer that evaluates the initialized reference at compile time. The control is the same pair without
# `compiler.postponeCompile`. Prints each build's exit status and every interpreter line, and, for A's `.olean`,
# `.olean.private` and `.ir` parts, their entries of the init attribute and of the IR declaration map (`parts.lean`).
source ../common.sh
export LAKE_ARTIFACT_CACHE=false
unset LAKE_USAGE_DECISIONS
here=$(pwd)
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
  local p=.lake/build/lib/lean/T/A
  "$LAKE" env lean --run "$here/parts.lean" "$p.olean" "$p.olean.private" "$p.ir" ||
    echo "$name: UNKNOWN: parts.lean failed"
  cd ../..
}
run postponed $'[leanOptions]\ncompiler.postponeCompile = true\n'
run control ''
echo "PROBE done"
