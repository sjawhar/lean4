#!/usr/bin/env bash
# Scratch, never merged: builds usageSearchFree's two-module workspace with this commit's toolchain (the one before
# PC17), its artifact cache and usage store on, and prints the workspace's `.lake` and the cache as a base64 tar.zst
# between markers, for usageSearchFree's `prechange.tar.zst`.
source ../common.sh
rm -rf work
mkdir -p work
W=$PWD/work
export LAKE_CACHE_DIR="$W/cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
mkdir -p "$W/ws/T"
printf 'name = "ws"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > "$W/ws/lakefile.toml"
printf 'def T.k : Nat := 2 + 3\ntheorem T.kk : T.k = 5 := rfl\n' > "$W/ws/T/K.lean"
printf 'import T.K\ndef T.k2 : Nat := T.k + 1\n' > "$W/ws/T/K2.lean"
(cd "$W/ws" && "$LAKE" build -v) 2>&1
lean --githash
rm -rf "$W/ws/.lake/build/stage"*
tar -C "$W" -cf "$W/b.tar" ws/.lake cache
zstd -19 -q "$W/b.tar" -o "$W/b.tar.zst"
echo "BUNDLE-SHA256 $(sha256sum "$W/b.tar.zst" | cut -d' ' -f1) $(stat -c %s "$W/b.tar.zst")"
echo "BUNDLE-BEGIN"
base64 -w0 "$W/b.tar.zst"
echo
echo "BUNDLE-END"
