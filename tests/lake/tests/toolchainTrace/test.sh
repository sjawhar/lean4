#!/usr/bin/env bash
# The toolchain's modules outside the compiler in a module's trace (`Lake.addToolchainImport`, C3 of
# doc/dev/usage-trace.md). A copy of the toolchain gets a change of Lake's files alone (a module file added under
# `lib/lean/Lake/` and listed in the manifest), which keeps `compilerDigest`, the stamp and the toolchain's admission:
# the module that imports a Lake module builds again, and the one that imports only the compiler's modules does not
# (nor does either one across a build with nothing changed, the control).
source ../common.sh

TEST_DIR=$PWD
./clean.sh
trap 'cd "$TEST_DIR" && ./clean.sh' EXIT
unset LAKE_OVERRIDE_LEAN LEAN_SYSROOT LEAN
SCRIPT=$(realpath ../../../../script/usage/compiler-digest.py)
ROOT=$(realpath "$(lean --print-prefix)")
mkdir work
# A copy, not hard links: a link moves the status-change time of every file it links, which the admission of the
# toolchain the other tests run compares
cp -a "$ROOT" work/tc
TC=$PWD/work/tc
"$TC/bin/lean" --verify-toolchain
mkdir -p work/ws/Tt
printf 'name = "tt"\n\n[[lean_lib]]\nname = "Tt"\n' > work/ws/lakefile.toml
printf 'import Lean.Data.Json\n\ndef core : Nat := 1\n' > work/ws/Tt/Core.lean
printf 'import Lake.Util.Name\n\ndef withLake : Nat := 2\n' > work/ws/Tt/WithLake.lean
cd work/ws

build() {  # build NAME: builds both modules with the copy's Lake, its output in NAME.out
  "$TC/bin/lake" build -v Tt.Core Tt.WithLake > "$1.out" 2>&1
  cat "$1.out"
}
build first
match_pat 'Built Tt\.Core' first.out
match_pat 'Built Tt\.WithLake' first.out
build again
no_match_pat 'Built Tt\.' again.out

DIGEST=$("$TC/bin/lean" --compiler-digest)
python3 ../../addmodule.py "$TC" lib/lean/Lake/TraceProbe.olean
python3 "$SCRIPT" check "$TC"
"$TC/bin/lean" --verify-toolchain
test_exp "$("$TC/bin/lean" --compiler-digest)" = "$DIGEST"
build lakeonly
match_pat 'Built Tt\.WithLake' lakeonly.out
no_match_pat 'Built Tt\.Core' lakeonly.out
