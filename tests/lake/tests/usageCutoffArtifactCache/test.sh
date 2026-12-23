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
#            to `a := 2`, and a build of T.A restores Y's compile from the cache (it does not compile it). The restore
#            removed X's records of `a := 1`; they are put back beside the restored `.olean`, as a restore that keeps the
#            build directory's records leaves them: T.B must compile, the binding refusing them (else GAP)
#   older-*  X builds T.A with `a := 1`, then with `a := 2`, and the records of `a := 1` are put back beside T.A's
#            `.olean` (records older than the `.olean`, as a writer that lags or fails would leave them): T.B must
#            compile, the records' binding to the handed `.olean` refusing them (else GAP: kept on the old records)
#   kill-*   X and Y as in stale-*, but X's build of T.B is killed as T.A's restore of Y's compile ends, once it linked
#            T.A's last output (`A.reads.json`) into the build directory and before T.B is decided (`StallPublish.c`;
#            killed before that link, T.A has no read record, and the next local build compiles it). The records of
#            `a := 1`, which the restore removed, are put back, as a restore that removes them last leaves them; the
#            next build must compile T.B (else GAP)
# Each is NO GAP when the last build fails at T/B.lean, GAP when it succeeds, and INVALID when the case did not happen:
# T.A not restored from Y's compile (stale-*), a kill that missed its point or left no trace of Y's compile (kill-*), or
# T.B not decided with the records of `a := 1` beside the `.olean` of `a := 2` (both). Lake leaves no such records
# itself: a restore, like a publication, removes a module's records before it writes the trace of new outputs.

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
# two_trees NAME WHERE: tree X (`$W/NAME-x`) builds T.B with `a := 1`, its T.A records kept as `$W/NAME.A1.usepack`;
# tree Y (`$W/NAME-y`), with the same Lake cache, builds T.A with `a := 2`; X's T.A is then edited to `a := 2`
two_trees() {
  local x="$W/$1-x" y="$W/$1-y"
  sound_env "$1"
  sound_tree "$x" 1
  build_any "$2" "$1-x1" "$x" T.B || true
  cp "$x/$OUT/A.usepack" "$W/$1.A1.usepack" 2>/dev/null || true
  sound_tree "$y" 2
  build_any "$2" "$1-y" "$y" T.A || true
  write_a "$x" 2
}
# from_y X Y: whether T.A's trace in X is a restore from the cache (`synthetic`) naming the `.olean` that T.A's trace in
# Y names, the one Y compiled
from_y() {
  "$PYTHON" - "$1/$OUT/A.trace" "$2/$OUT/A.trace" <<'PY'
import json, sys
def olean(path):
    try:
        t = json.load(open(path))
        return t.get('synthetic'), t['outputs']['o'][0]
    except (OSError, ValueError, KeyError, IndexError, TypeError):
        return None, None
(synthetic, x), (_, y) = olean(sys.argv[1]), olean(sys.argv[2])
sys.exit(0 if synthetic is True and x is not None and x == y else 1)
PY
}
# put_back TREE NAME: `$W/NAME.A1.usepack`, if it was kept, as T.A's records in TREE, a new file (the old one can link a
# cache entry)
put_back() {
  rm -f "$1/$OUT/A.usepack"
  if [ -e "$W/$2.A1.usepack" ]; then cp "$W/$2.A1.usepack" "$1/$OUT/A.usepack"; fi
}
# held_a1 TREE NAME LABEL: whether T.A's records in TREE are still `$W/NAME.A1.usepack` after the build LABEL, which did
# not compile T.A: no restore of `a := 2` brings them back, so T.B was decided with them
held_a1() {
  [ -e "$W/$2.A1.usepack" ] && cmp -s "$1/$OUT/A.usepack" "$W/$2.A1.usepack" && ! compiled_a "$3"
}
stale_row() {  # stale_row WHERE
  local name="stale-$1" x="$W/stale-$1-x" y="$W/stale-$1-y" s restored=no old=no rc=0
  two_trees "$name" "$1"
  build_any "$1" "$name-xa" "$x" -v T.A || true
  ! compiled_a "$name-xa" && from_y "$x" "$y" && restored=yes
  put_back "$x" "$name"
  build_any "$1" "$name-x2" "$x" -v T.B || rc=$?
  held_a1 "$x" "$name" "$name-x2" && old=yes
  if [ $restored = no ]; then s="INVALID (T.A was not restored from Y's compile)"
  elif [ $old = no ]; then s="INVALID (T.B was not decided with the records of a := 1)"
  else s=$(verdict "$name-x2" $rc); fi
  echo "LAYER1-RESULT[$name]: $s: T.A restored from Y's compile: $restored; X's records are those of a := 1: $old;" \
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
    put_back "$x" "$name"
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
  local name="kill-$1" x="$W/kill-$1-x" y="$W/kill-$1-y" gate="$W/kill-$1.gate" s pid env=() hit=no left=no \
    records=absent old=no rc=0
  two_trees "$name" "$1"
  rm -f "$gate.ready" "$gate.go"
  if [ "$1" = service ]; then
    env=(LAKE_REMOTE_EXEC=grpc://fake:1 FAKE_LOG="$W/$name-x2.requests" LAKE_REMOTE_EXEC_LOG="$W/$name-x2.jsonl")
  fi
  env "${env[@]}" LD_PRELOAD="$W/stall-publish.so" PUBLISH_GATE="$gate" PUBLISH_GATE_NAME=A.reads.json \
    "$LAKE" -d "$x" build T.B > "$W/$name-x2.out" 2>&1 &
  pid=$!
  for _ in $(seq 1 600); do
    [ -e "$gate.ready" ] && break
    kill -0 $pid 2>/dev/null || break
    sleep 0.1
  done
  if [ -e "$gate.ready" ]; then hit=yes; kill -9 $pid 2>/dev/null || true; fi
  wait $pid 2>/dev/null || true
  [ $hit = yes ] && from_y "$x" "$y" && left=yes
  [ -e "$x/$OUT/A.usepack" ] && records=present
  put_back "$x" "$name"
  build_any "$1" "$name-x3" "$x" -v T.B || rc=$?
  held_a1 "$x" "$name" "$name-x3" && old=yes
  if [ $hit = no ]; then s="INVALID (the build did not stop in T.A's restore)"
  elif [ $left = no ]; then s="INVALID (the killed build left no trace of Y's compile of T.A)"
  elif [ $old = no ]; then s="INVALID (T.B was not decided with the records of a := 1)"
  else s=$(verdict "$name-x3" $rc); fi
  echo "LAYER1-RESULT[$name]: $s: the kill left T.A's trace of Y's compile: $left, and T.A's records $records;" \
    "X's records are those of a := 1: $old; $(grep -m1 'usage cutoff: decision T\.B:' "$W/$name-x3.out" || true)"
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
