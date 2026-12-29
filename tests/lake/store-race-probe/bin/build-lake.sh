#!/usr/bin/env bash
# build-lake.sh DEST: compiles the worktree's Lake (lb/lakefile.toml) with the stock r25 toolchain, then links
# libLake_shared.so and bin/lake and lays a toolchain at R/DEST (hard links to R/tc, Lake replaced), as row 3d did.
set -euo pipefail
R=/work/storerace-scratch
DEST=$1
cd "$R/lb"
mkdir -p out/include && cp -a "$R/tc/include/lean" out/include/
t0=$(date +%s)
set +e
nice -n 19 env -u LEAN_PATH LEAN_NUM_THREADS=4 LAKE_USAGE_CUTOFF=0 LAKE_ARTIFACT_CACHE=false LAKE_CACHE_DIR="$R/lb/cache" \
  PATH="$R/tc/bin:$PATH" "$R/tc/bin/lake" build -f lakefile.toml Lake:static.export LakeMain:static.export LeanExport:static.export 2>&1 |
  grep -vE '^. \[[0-9]+/[0-9]+\] (Built|Replayed|Fetched)'
rc=${PIPESTATUS[0]}
set -e
[ "$rc" = 0 ] || { echo "lake build failed: $rc"; exit 1; }
echo "lake build: $(( $(date +%s) - t0 )) s"
OUT=$R/lb/out TC=$R/tc D=$R/$DEST
LIB=$TC/lib/lean
mkdir -p "$OUT/link"
nice -n 19 gcc -shared -o "$OUT/link/libLake_shared.so" \
  -Wl,--whole-archive "$OUT/lib/lean/libLake.a.export" -Wl,--no-whole-archive "$OUT/lib/lean/libLeanExport.a.export" \
  -Wl,-soname=libLake_shared.so -L"$LIB" -lleanshared -lleanshared_2 -lleanshared_1 -lInit_shared -pthread
nice -n 19 gcc "$OUT/lib/temp/LakeMain.c.o.export" -L"$OUT/link" -lLake_shared -L"$LIB" -lleanshared -lInit_shared \
  -pthread -Wl,-rpath='$ORIGIN/../lib:$ORIGIN/../lib/lean' -o "$OUT/link/lake"
rm -rf "$D"
cp -al "$TC" "$D"
cp --remove-destination "$OUT/link/lake" "$D/bin/lake"
cp --remove-destination "$OUT/link/libLake_shared.so" "$D/lib/libLake_shared.so"
cp --remove-destination "$OUT/link/libLake_shared.so" "$D/lib/lean/libLake_shared.so"
# lib/lean's Lake modules: every entry of TC's goes first (they are hard links into TC, which must never be
# written), then every file the build made (olean, ilean, ir, ir.sig and their hashes) is copied in
rm -rf "$D/lib/lean/Lake" "$D"/lib/lean/Lake.* "$D"/lib/lean/LakeMain.*
(cd "$OUT/lib/lean" && find Lake Lake.* LakeMain.* -type f ! -name '*.trace' -print0 2>/dev/null |
  xargs -0 cp --remove-destination --parents -t "$D/lib/lean")
sha256sum "$D/bin/lake" "$D/lib/libLake_shared.so"
"$D/bin/lake" --version
