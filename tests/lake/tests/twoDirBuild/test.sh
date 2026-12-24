#!/usr/bin/env bash
# Copyright (c) 2026 Lean FRO. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Task 1.12's two-directory control: the commit under test, already built at /scratch/src (build/release), is built a
# second time from a copy of its sources at another path, with another build directory, and the two toolchains'
# `compilerDigest` must be one (src/CMakeLists.txt maps the source and build directories out of every compile,
# `-ffile-prefix-map`). On a difference, `diff.py` lists each identity file whose normalized bytes differ, with the
# regions that differ and the build paths it names.
set -euo pipefail
SRC=/scratch/src
A=$SRC/build/release/stage1
ROOT=$(mktemp -d /scratch/twodir.XXXXXX)
ALT=$ROOT/elsewhere/lean4-copy
mkdir -p "$ALT"
echo "second source tree: $ALT"
tar -C "$SRC" --exclude=./build -cf - . | tar -C "$ALT" -xf -
TARGET=$(sed -n 's/^LEAN_PLATFORM_TARGET:[A-Z]*=//p' "$SRC/build/release/CMakeCache.txt" | head -1)
echo "platform target: ${TARGET:-<none>}"
cd "$ALT"
# The second build gets the environment the first build had, not the test runner's: the runner puts the first
# toolchain on `PATH` and sets `CXX` (the compiler, a bound input: it changes the built bytes) and the like, so only
# these variables pass, and `PATH` without the first toolchain
CLEAN_PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '^/scratch/src/' | paste -sd: -)
build_env=(env -i PATH="$CLEAN_PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}")
for v in LEAN_NUM_THREADS OMP_THREAD_LIMIT CCACHE_READONLY CCACHE_TEMPDIR CCACHE_DIR LANG LC_ALL; do
  if [ -n "${!v:-}" ]; then build_env+=("$v=${!v}"); fi
done
echo "second build's environment: ${build_env[*]:1}"
rc=0
"${build_env[@]}" cmake -S . -B out/other-build -G "Unix Makefiles" -DSTRIP_BINARIES=OFF -DUSE_LAKE_CACHE=OFF -DWFAIL=ON \
  ${TARGET:+-DLEAN_PLATFORM_TARGET=$TARGET} > "$ROOT/configure.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then tail -n 60 "$ROOT/configure.log"; exit 1; fi
start=$(date +%s)
"${build_env[@]}" make -j"$(nproc)" -C out/other-build > "$ROOT/build.log" 2>&1 || rc=$?
echo "second build: exit $rc, $(( $(date +%s) - start )) s"
if [ "$rc" -ne 0 ]; then tail -n 80 "$ROOT/build.log"; exit 1; fi
B=$ALT/out/other-build/stage1
DA=$("$A/bin/lean" --compiler-digest)
DB=$("$B/bin/lean" --compiler-digest)
echo "digest at $A: $DA"
echo "digest at $B: $DB"
if [ "$DA" != "$DB" ]; then
  python3 "$SRC/tests/lake/tests/twoDirBuild/diff.py" "$SRC/script/usage/compiler-digest.py" "$A" "$B"
  echo "FAILURE: two build directories give two compiler digests"
  exit 1
fi
"$B/bin/lean" --verify-toolchain
echo "one digest from two build directories, and the second toolchain verifies"

# Task 1.12's LLVM archive row: a build dependency chosen outside the source tree (the release's LLVM archive, here the
# C and C++ compiler) binds the toolchain through the bytes it builds. The same sources, configured in a third build
# directory with another compiler than the first build's (`CMAKE_C_COMPILER`/`CMAKE_CXX_COMPILER` of its CMakeCache),
# give another compilerDigest. UNKNOWN when the image has no second compiler.
CC_A=$(sed -n 's/^CMAKE_C_COMPILER:[A-Z]*=//p' "$SRC/build/release/CMakeCache.txt" | head -1)
CXX_A=$(sed -n 's/^CMAKE_CXX_COMPILER:[A-Z]*=//p' "$SRC/build/release/CMakeCache.txt" | head -1)
echo "first build's compilers: ${CC_A:-?} / ${CXX_A:-?}"
CC_C= CXX_C=
for pair in "gcc g++" "clang clang++"; do
  set -- $pair
  c=$(command -v "$1" || true) cxx=$(command -v "$2" || true)
  [ -n "$c" ] && [ -n "$cxx" ] || continue
  [ "$(readlink -f "$cxx")" = "$(readlink -f "${CXX_A:-/nonexistent}")" ] && continue
  CC_C=$c CXX_C=$cxx; break
done
if [ -z "$CXX_C" ]; then echo "FAILURE: UNKNOWN: the image has no C++ compiler other than ${CXX_A:-?}"; exit 1; fi
echo "third build's compilers: $CC_C / $CXX_C"
"${build_env[@]}" cmake -S . -B out/compiler-build -G "Unix Makefiles" -DSTRIP_BINARIES=OFF -DUSE_LAKE_CACHE=OFF \
  -DCMAKE_C_COMPILER="$CC_C" -DCMAKE_CXX_COMPILER="$CXX_C" ${TARGET:+-DLEAN_PLATFORM_TARGET=$TARGET} \
  > "$ROOT/configure-c.log" 2>&1 || { tail -n 60 "$ROOT/configure-c.log"; exit 1; }
start=$(date +%s)
"${build_env[@]}" make -j"$(nproc)" -C out/compiler-build > "$ROOT/build-c.log" 2>&1 ||
  { tail -n 80 "$ROOT/build-c.log"; exit 1; }
echo "third build: $(( $(date +%s) - start )) s"
DC=$("$ALT/out/compiler-build/stage1/bin/lean" --compiler-digest)
echo "digest with $CXX_C: $DC"
if [ "$DC" = "$DA" ]; then echo "FAILURE: another compiler gives the same compiler digest"; exit 1; fi
echo "another compiler builds another compiler digest"
