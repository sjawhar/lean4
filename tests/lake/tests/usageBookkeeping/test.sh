#!/usr/bin/env bash
source ../common.sh

# The reads an import itself makes (the header's deprecation check, the C emitter's per-import initializer names) are
# listed apart in `.usage`'s `importBookkeeping`, and stay `readModules` rows, so the cutoff reads them as before. The
# `readModules` dump below must be the same with a toolchain before the tag: compare it across the two toolchains' logs.

./clean.sh
mkdir work
cd work

export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
ROWS="${PYTHON:-python3} ../rows.py"

mkdir T
printf 'name = "p"\ndefaultTargets = ["m"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
printf '[[lean_exe]]\nname = "m"\nroot = "Main"\n' >> lakefile.toml
# A deprecated module, imported by T.Header, whose code names nothing of it, and an executable root whose C code calls
# T.Header's initializer
printf 'deprecated_module "use nothing" (since := "2026-12-21")\ndef d : Nat := 1\n' > T/Deprecated.lean
printf 'import T.Deprecated\ntheorem h : True := trivial\n' > T/Header.lean
printf 'import T.Header\ndef main : IO Unit := pure ()\n' > Main.lean
test_run build

test_cmd $ROWS dump T.Header Main
test_cmd $ROWS check T.Header:deprecatedModuleExt:T.Deprecated,modPkgExt:T.Deprecated \
  Main:deprecatedModuleExt:T.Header,modPkgExt:T.Header
