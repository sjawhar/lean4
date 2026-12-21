#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# The usage cutoff keeps a module across an unused edit of its import with the artifact cache on (LINUX-2693). T.B
# imports T.A and uses `a`; T.A gets a declaration T.B does not use; the next build must keep T.B. Rows: the build
# service (the fake) or a local build, each with the artifact cache off, on, and on with its artifacts restored into the
# build directory (LAKE_RESTORE_ARTIFACTS). On v5 (86e72731f7) the service with the cache on and nothing restored kept
# nothing: T.A's import artifacts are the cache's files, and T.A's usage key, which the importer looks for beside the
# import's `.olean` (`olean.withExtension "usekey"`), is not there, so T.A is untrusted and T.B's compile makes no key.
# Each row is KEPT or NOT KEPT, with T.B's line of the second build or its `Built` line.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

make_keep() {
  make_pkg "$1"
  write_a "$1"
  printf 'import T.A\n/-! A user of `a`. -/\ndef b : Nat := a + 1\n' > "$1/T/B.lean"
}

results=()
row() {  # row WHERE(service|local) CACHE(off|on|restore)
  local name="$1-$2" tree="$W/$1-$2" b s
  export LAKE_CACHE_DIR="$tree.cache" FAKE_CAS="$tree.cas"
  unset LAKE_RESTORE_ARTIFACTS
  case "$2" in
    off) export LAKE_ARTIFACT_CACHE=false ;;
    on) export LAKE_ARTIFACT_CACHE=true ;;
    restore) export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true ;;
  esac
  make_keep "$tree"
  if [ "$1" = service ]; then
    remote_build "$name-1" "$tree" T.B:elabArts || true
    unused_edit "$tree"
    LAKE_USAGE_CUTOFF_TRACE=1 remote_build "$name-2" "$tree" -v T.B:elabArts || true
    b=$({ remote_results "$name-2" | grep ' T\.B$' || true; } | tr '\n' ' ')
    if [ "$b" = "kept T.B " ]; then s=KEPT; else s="NOT KEPT"; fi
  else
    build_at "$name-1" "$tree" T.B:elabArts || true
    unused_edit "$tree"
    LAKE_USAGE_CUTOFF_TRACE=1 build_at "$name-2" "$tree" -v T.B:elabArts || true
    b=$(grep -o '[^ ]* T\.B\b.*' "$W/$name-2.out" | head -n 1 || true)
    if grep -q 'Built T\.B' "$W/$name-2.out" || ! grep -q 'usage cutoff: decision T\.B: upToDate' "$W/$name-2.out"; then
      s="NOT KEPT"
    else
      s=KEPT
    fi
  fi
  echo "LAYER1-RESULT[$name]: $s: T.B: ${b:-none}; $(grep -m1 'usage cutoff: decision T\.B:' "$W/$name-2.out" || true)" \
    "$(grep -m1 'usage cutoff: key T\.B' "$W/$name-2.out" || true)"
  results+=("$name=$s")
}

for where in service local; do
  for cache in off on restore; do row "$where" "$cache"; done
done
echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in *=KEPT) ;; *) ok=0 ;; esac
done
[ "$ok" = 1 ]
