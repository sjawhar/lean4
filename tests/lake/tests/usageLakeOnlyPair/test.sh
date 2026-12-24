#!/usr/bin/env bash
# Copyright (c) 2026 Lean FRO. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
# Task 1.16: a usage store survives a toolchain change that keeps the compiler. The commit under test, already built at
# /scratch/src (build/release), is built again from a copy whose only change is in `src/lake/` (committed, so that its
# githash differs too), at another path. The two toolchains must have one `compilerDigest`. A workspace built with the
# first toolchain fills the store (in the cache root both toolchains share); an empty copy of the workspace built with
# the second then keeps from that store every module whose questions and `io` checks give the same answers, and
# compiles a module that imports Lake, one that logs `Lean.githash` and one that reads `bin/lean`'s bytes, each beside
# a twin that reads neither and keeps. Control: with a store of its own (as a store under elan's per-toolchain cache
# would be), the empty workspace compiles every module.
set -euo pipefail
SRC=/scratch/src
A=$SRC/build/release/stage1
ROOT=$(mktemp -d /scratch/lakeonly.XXXXXX)
ALT=$ROOT/lean4
mkdir -p "$ALT"
echo "second source tree: $ALT"
tar -C "$SRC" --exclude=./build -cf - . | tar -C "$ALT" -xf -
TARGET=$(sed -n 's/^LEAN_PLATFORM_TARGET:[A-Z]*=//p' "$SRC/build/release/CMakeCache.txt" | head -1)
cd "$ALT"
printf '\n/-- A change of the Lake-only pair (usageLakeOnlyPair). -/\ndef lakeOnlyPairMarker : Nat := 1\n' \
  >> src/lake/Lake/Version.lean
git -c user.name=test -c user.email=test@example.invalid commit -q -am "test: a Lake-only change"
CLEAN_PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '^/scratch/src/' | paste -sd: -)
build_env=(env -i PATH="$CLEAN_PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}")
for v in LEAN_NUM_THREADS OMP_THREAD_LIMIT CCACHE_READONLY CCACHE_TEMPDIR CCACHE_DIR LANG LC_ALL; do
  if [ -n "${!v:-}" ]; then build_env+=("$v=${!v}"); fi
done
"${build_env[@]}" cmake -S . -B out/build -G "Unix Makefiles" -DSTRIP_BINARIES=OFF -DUSE_LAKE_CACHE=OFF -DWFAIL=ON \
  ${TARGET:+-DLEAN_PLATFORM_TARGET=$TARGET} > "$ROOT/configure.log" 2>&1 || { tail -n 60 "$ROOT/configure.log"; exit 1; }
start=$(date +%s)
"${build_env[@]}" make -j"$(nproc)" -C out/build > "$ROOT/build.log" 2>&1 || { tail -n 80 "$ROOT/build.log"; exit 1; }
echo "second toolchain built in $(( $(date +%s) - start )) s"
B=$ALT/out/build/stage1
DA=$("$A/bin/lean" --compiler-digest)
DB=$("$B/bin/lean" --compiler-digest)
GA=$("$A/bin/lean" --githash)
GB=$("$B/bin/lean" --githash)
echo "compilerDigest $DA / $DB; githash $GA / $GB"
if [ "$DA" != "$DB" ]; then echo "FAILURE: the Lake-only pair has two compilerDigests"; exit 1; fi
if [ "$GA" = "$GB" ]; then echo "FAILURE: UNKNOWN: the pair has one githash, so the githash reader cannot tell them apart"; exit 1; fi

pair_files() {
  mkdir -p "$1/Pair"
  printf 'name = "pair"\ndefaultTargets = ["Pair"]\n[[lean_lib]]\nname = "Pair"\nglobs = ["Pair.+"]\n' > "$1/lakefile.toml"
  printf 'def Pair.k1 : Nat := 1 + 1\n' > "$1/Pair/Keep1.lean"
  printf 'import Pair.Keep1\ndef Pair.k2 : Nat := Pair.k1 * 2\n' > "$1/Pair/Keep2.lean"
  printf 'import Lake\ndef Pair.lake : Nat := 3\n' > "$1/Pair/ImportsLake.lean"
  printf '#eval Lean.githash.length\n' > "$1/Pair/Githash.lean"
  printf '#eval (40 : Nat)\n' > "$1/Pair/NoGithash.lean"
  printf '#eval show IO Unit from do\n  let b ← IO.FS.readBinFile ((← IO.appDir) / "lean")\n  IO.println (b.size > 0)\n' \
    > "$1/Pair/ReadsLean.lean"
  printf '#eval show IO Unit from do\n  let s ← IO.FS.readFile "lakefile.toml"\n  IO.println (s.length > 0)\n' \
    > "$1/Pair/ReadsPkg.lean"
}
build_with() {  # build_with TOOLCHAIN DIR CACHE DECISIONS
  (cd "$2" && env PATH="$1/bin:$CLEAN_PATH" LAKE_CACHE_DIR="$3" LAKE_ARTIFACT_CACHE=false LAKE_USAGE_DECISIONS="$4" \
    "$1/bin/lake" build -v) > "$4.log" 2>&1 || { echo "FAILURE: the build in $2 failed"; tail -n 40 "$4.log"; exit 1; }
}
verdict() { python3 - "$1" "$2" << 'EOF'
import json, sys
path, mod = sys.argv[1], sys.argv[2]
rs = [json.loads(l) for l in open(path) if l.strip()]
rs = [r for r in rs if r.get("v") == 1 and r.get("module") == mod and "verdict" in r]
print(rs[-1]["verdict"] + ("" if rs[-1]["verdict"] == "keep" else ":" + str(rs[-1].get("rule"))) if rs else "none")
EOF
}
fails=0
expect() {  # expect DECISIONS MODULE keep|compile
  local got; got=$(verdict "$1" "$2")
  if [ "${got%%:*}" = "$3" ]; then echo "EXPECT ok: $2 $got"; else echo "FAILURE: $2 is $got, not $3"; fails=$((fails + 1)); fi
}

W1=$ROOT/w1 W2=$ROOT/w2 W3=$ROOT/w3 STORE=$ROOT/shared-cache
pair_files "$W1"; pair_files "$W2"; pair_files "$W3"
build_with "$A" "$W1" "$STORE" "$ROOT/d1.jsonl"
build_with "$B" "$W2" "$STORE" "$ROOT/d2.jsonl"
for m in Keep1 Keep2 NoGithash ReadsPkg; do expect "$ROOT/d2.jsonl" "Pair.$m" keep; done
for m in ImportsLake Githash ReadsLean; do expect "$ROOT/d2.jsonl" "Pair.$m" compile; done
kept=$(grep -c '"verdict":"keep"' "$ROOT/d2.jsonl" || true)
echo "kept across the pair: $kept"
if [ "$kept" -le 0 ]; then echo "FAILURE: nothing was kept"; fails=$((fails + 1)); fi
# Control: a store the second toolchain does not share
build_with "$B" "$W3" "$ROOT/own-cache" "$ROOT/d3.jsonl"
for m in Keep1 Keep2 NoGithash ReadsPkg ImportsLake Githash ReadsLean; do expect "$ROOT/d3.jsonl" "Pair.$m" compile; done
if [ $fails -gt 0 ]; then echo "FAILURE: $fails checks failed"; exit 1; fi
echo "the store survives the Lake-only pair: $kept modules kept"
