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
#
# With the artifact cache on and nothing restored, an importer reads its import's usage records in the import's own
# build directory (5fc6ce17bc96), bound to the `.olean` Lake hands it. The soundness rows, each through the service and
# locally, with T.B `theorem b_ok : a = 1 := rfl`, which a build of a tree with `a := 2` must compile and fail on:
#   used-*   T.A's edit changes `a`: the next build must compile T.B (else GAP: kept on the old meaning of `a`)
#   stale-*  tree X builds with `a := 1`; tree Y, with the same Lake cache, builds T.A with `a := 2`; X then edits T.A
#            to `a := 2`, which Lake restores from the cache (it does not compile it): T.B must compile (else GAP). The
#            row prints whether X's build directory still held the records of `a := 1` (the restore removes them)
#   older-*  X builds T.A with `a := 1`, then with `a := 2`, and the records of `a := 1` are put back beside T.A's
#            `.olean` (records older than the `.olean`, as a writer that lags or fails would leave them): T.B must
#            compile, the records' binding to the handed `.olean` refusing them (else GAP: kept on the old records)
#   kill-*   X edits T.A to `a := 2`, and its build is killed while it publishes T.A's compile, after the `.olean` and
#            before the records (`StallPublish.c`); the next build must compile T.B (else GAP)
# Each is NO GAP when the last build fails at T/B.lean, GAP when it succeeds, and INVALID when the case did not happen
# (T.A compiled in stale-*, or the kill missed its point).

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

# build_any WHERE LABEL TREE ARGS...: a build through the service or locally
build_any() {
  local where=$1; shift
  if [ "$where" = service ]; then remote_build "$@"; else build_at "$@"; fi
}
sound_tree() {  # sound_tree TREE VALUE
  make_pkg "$1"
  write_a "$1" "$2"
  printf 'import T.A\n/-! Holds only while `a = 1`. -/\ntheorem b_ok : a = 1 := rfl\n' > "$1/T/B.lean"
}
# verdict LABEL RC: the status of the case's last build, whose exit code is RC
verdict() {
  if [ "$2" = 0 ]; then echo GAP
  elif grep -qE 'error: (\./)?T/B\.lean|T/B\.lean:[0-9]+:[0-9]+: error' "$W/$1.out"; then echo "NO GAP"
  else echo "INVALID (the last build failed elsewhere)"; fi
}
# compiled_a LABEL: whether the build compiled T.A (locally, or on the service)
compiled_a() {
  grep -q 'Built T\.A\b' "$W/$1.out" && return 0
  [ -e "$W/$1.jsonl" ] && remote_results "$1" | grep -qE '^(executed|local) T\.A$'
}
sound_env() {  # sound_env NAME: the artifact cache on and nothing restored, with a cache of the case's own
  export LAKE_CACHE_DIR="$W/$1.cache" FAKE_CAS="$W/$1.cas" LAKE_ARTIFACT_CACHE=true LAKE_USAGE_CUTOFF_TRACE=1
  unset LAKE_RESTORE_ARTIFACTS
}
used_row() {  # used_row WHERE
  local name="used-$1" x="$W/used-$1" s
  sound_env "$name"
  sound_tree "$x" 1
  build_any "$1" "$name-1" "$x" T.B || true
  write_a "$x" 2
  local rc=0
  build_any "$1" "$name-2" "$x" -v T.B || rc=$?
  s=$(verdict "$name-2" $rc)
  echo "LAYER1-RESULT[$name]: $s: $(grep -m1 'usage cutoff: decision T\.B:' "$W/$name-2.out" || true)"
  results+=("$name=$s")
}
stale_row() {  # stale_row WHERE
  local name="stale-$1" x="$W/stale-$1-x" y="$W/stale-$1-y" s
  sound_env "$name"
  sound_tree "$x" 1
  build_any "$1" "$name-x1" "$x" T.B || true
  cp "$x/$OUT/A.usepack" "$W/$name.A1.usepack" 2>/dev/null || true
  sound_tree "$y" 2
  build_any "$1" "$name-y" "$y" T.A || true
  write_a "$x" 2
  local rc=0
  build_any "$1" "$name-x2" "$x" -v T.B || rc=$?
  if compiled_a "$name-x2"; then s="INVALID (T.A compiled: no stale records)"
  else s=$(verdict "$name-x2" $rc); fi
  local old=no
  if [ -e "$W/$name.A1.usepack" ] && cmp -s "$x/$OUT/A.usepack" "$W/$name.A1.usepack"; then old=yes; fi
  echo "LAYER1-RESULT[$name]: $s: X's records are those of a := 1: $old;" \
    "$(grep -m1 'usage cutoff: decision T\.B:' "$W/$name-x2.out" || true)"
  results+=("$name=$s")
}
older_row() {  # older_row WHERE
  local name="older-$1" x="$W/older-$1" s
  sound_env "$name"
  sound_tree "$x" 1
  build_any "$1" "$name-1" "$x" T.B || true
  cp "$x/$OUT/A.usepack" "$W/$name.A1.usepack"
  write_a "$x" 2
  build_any "$1" "$name-a" "$x" T.A || true
  local put=no
  if ! cmp -s "$x/$OUT/A.usepack" "$W/$name.A1.usepack"; then
    rm -f "$x/$OUT/A.usepack"
    cp "$W/$name.A1.usepack" "$x/$OUT/A.usepack"
    put=yes
  fi
  local rc=0
  build_any "$1" "$name-2" "$x" -v T.B || rc=$?
  if [ $put = no ]; then s="INVALID (T.A's records did not change with its compile)"
  else s=$(verdict "$name-2" $rc); fi
  local now=old
  cmp -s "$x/$OUT/A.usepack" "$W/$name.A1.usepack" || now=new
  echo "LAYER1-RESULT[$name]: $s: T.A compiled again: $(compiled_a "$name-2" && echo yes || echo no); T.A's records" \
    "after the build: $now; $(grep -m1 'usage cutoff: decision T\.B:' "$W/$name-2.out" || true)"
  results+=("$name=$s")
}
kill_row() {  # kill_row WHERE
  local name="kill-$1" x="$W/kill-$1" gate="$W/kill-$1.gate" s pid env=()
  sound_env "$name"
  sound_tree "$x" 1
  build_any "$1" "$name-1" "$x" T.B || true
  write_a "$x" 2
  rm -f "$gate.ready" "$gate.go"
  if [ "$1" = service ]; then
    env=(LAKE_REMOTE_EXEC=grpc://fake:1 FAKE_LOG="$W/$name-2.requests" LAKE_REMOTE_EXEC_LOG="$W/$name-2.jsonl")
  fi
  env "${env[@]}" LD_PRELOAD="$W/stall-publish.so" PUBLISH_GATE="$gate" PUBLISH_GATE_NAME=A.usepack \
    "$LAKE" -d "$x" build T.B > "$W/$name-2.out" 2>&1 &
  pid=$!
  for _ in $(seq 1 600); do
    [ -e "$gate.ready" ] && break
    kill -0 $pid 2>/dev/null || break
    sleep 0.1
  done
  local hit=no
  if [ -e "$gate.ready" ]; then hit=yes; kill -9 $pid 2>/dev/null || true; fi
  wait $pid 2>/dev/null || true
  local records=absent
  [ -e "$x/$OUT/A.usepack" ] && records=present
  local rc=0
  build_any "$1" "$name-3" "$x" -v T.B || rc=$?
  if [ $hit = no ]; then s="INVALID (the build did not stop before T.A's records)"; else s=$(verdict "$name-3" $rc); fi
  echo "LAYER1-RESULT[$name]: $s: after the kill T.A's records were $records;" \
    "$(grep -m1 'usage cutoff: decision T\.B:' "$W/$name-3.out" || true)"
  results+=("$name=$s")
}

for where in service local; do
  for cache in off on restore; do row "$where" "$cache"; done
done
if [ "$(uname)" = Linux ]; then
  cc -shared -fPIC -O0 -o "$W/stall-publish.so" StallPublish.c -ldl
  for where in service local; do
    used_row "$where"; stale_row "$where"; older_row "$where"; kill_row "$where"
  done
else
  echo "SKIPPED: the kill rows' stall is Linux only"
  for where in service local; do used_row "$where"; stale_row "$where"; older_row "$where"; done
fi
echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in *=KEPT | *="NO GAP") ;; *) ok=0 ;; esac
done
[ "$ok" = 1 ]
