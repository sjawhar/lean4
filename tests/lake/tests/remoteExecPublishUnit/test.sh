#!/usr/bin/env bash
# In service mode, Lake publishes a module's outputs, records and trace as one unit (the old trace goes first, under
# the module's publication lock, and the new one is written last), and it replays outputs on their `.hash` files only
# while they are the bytes their trace records. Service mode against the fake service, the package `T`, whose `T.B`
# imports `T.A` (`../remoteExecStamp/fixture.sh`). Cases (CASES, default all):
#   kill-compile   with the artifact cache off: `T.B` is edited and its build
#                  is killed (SIGKILL) once the service compile's outputs and read record are in the build directory, as
#                  Lake hashes them (`StallPublish.c`); then `T.B`'s source is put back as it was. The kill must leave
#                  no trace, and the next build must give `T.B` the `.olean` of its source, not the killed compile's
#   kill-compile-cache  the same with the artifact cache on
#   kill-promote   `T.A` is built locally (no service record), then the build of `T.B`, whose request promotes `T.A`, is
#                  killed once the promotion's outputs are in place: the kill must leave `T.A` no trace
#   kill-restored  the same, in a second tree with the first tree's Lake cache (`T.A` built locally with another
#                  cache), where the promotion restores the first tree's promoted `T.A` from that cache
#                  (`Module.restorePromoted?`) and is killed there
#   rest-off       with the artifact cache off, `T.A`'s `.olean` is rewritten at rest (its `.hash` file stays): the next
#                  build must not replay it, and `T.A`'s `.olean` must be its own bytes again after it
#   rest-nostamp   the same with the artifact cache on, `T.A`'s outputs-stamp record removed and its `.olean` replaced by
#                  another file with one link
# A line `PUBLISH-RESULT[CASE]: OK|BAD|INVALID: ...` per case; the test fails unless each is OK, and on an empty case set.
source ../common.sh
./clean.sh
trap ./clean.sh EXIT
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the kills are scheduled with an LD_PRELOAD library (Linux only)"
  exit 0
fi
: "${CASES=kill-compile kill-compile-cache kill-promote kill-restored rest-off rest-nostamp}"
if [ -z "${CASES// /}" ]; then echo "PUBLISH-SUMMARY: FAIL: no case to run"; exit 2; fi

source ../remoteExecStamp/fixture.sh
export FAKE_CAS="$W/cas"
cc -shared -fPIC -O0 -o stall-publish.so StallPublish.c -ldl
GATE_LIB=$PWD/stall-publish.so
unset LD_PRELOAD PUBLISH_GATE PUBLISH_GATE_PREFIX

failed=()
result() {
  echo "PUBLISH-RESULT[$1]: $2"
  case "$2" in OK*) ;; *) failed+=("$1") ;; esac
}

# killed LABEL TREE PREFIX: `lake build T.B` in TREE, stopped at its first new `PREFIX*.hash` file (StallPublish.c)
# and killed there (SIGKILL); KILLED is 1 if it stopped there, 0 if it ended first. The fake's requests are in
# $W/LABEL.requests, Lake's output in $W/LABEL.out
killed() {
  local label=$1 tree=$2 gate="$W/$1.gate" pid n=0
  rm -f "$W/$label.requests" "$W/$label.requests.actions" "$gate.ready" "$gate.go"
  echo "\$ lake -d $tree build T.B (killed at its first new $3*.hash)"
  FAKE_LOG="$W/$label.requests" LD_PRELOAD=$GATE_LIB PUBLISH_GATE=$gate PUBLISH_GATE_PREFIX=$3 \
    "$LAKE" -d "$tree" build T.B > "$W/$label.out" 2>&1 &
  pid=$!
  KILLED=0
  until [ -e "$gate.ready" ]; do
    if ! kill -0 "$pid" 2>/dev/null || [ $n -ge 6000 ]; then break; fi
    sleep 0.02
    n=$((n + 1))
  done
  if [ -e "$gate.ready" ]; then
    echo "stopped at: $(cat "$gate.ready")"
    kill -KILL "$pid" 2>/dev/null || true
    KILLED=1
  fi
  wait "$pid" 2>/dev/null || true
  touch "$gate.go"
  cat "$W/$label.out"
}

kill_compile() {
  local c=$1
  export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
  [ "$c" = kill-compile-cache ] && export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  T="$W/$c"
  make_tree "$T"
  export LAKE_CACHE_DIR="$W/$c.cache"
  build "$c-fill" "$T" || { result "$c" "INVALID: the first build failed"; return; }
  cp "$T/$OUT/B.olean" "$W/$c.B0.olean"
  cp "$T/T/B.lean" "$W/$c.B0.lean"
  printf '\ndef b2 : Nat := 2\n' >> "$T/T/B.lean"
  killed "$c-killed" "$T" B.
  if [ "$KILLED" != 1 ]; then result "$c" "INVALID: the build of the edited T.B did not stop at its outputs' hashes"; return; fi
  if cmp -s "$W/$c.B0.olean" "$T/$OUT/B.olean"; then
    result "$c" "INVALID: the killed build had not put the edited T.B's .olean in place"; return
  fi
  local trace=absent
  [ -e "$T/$OUT/B.trace" ] && trace=present
  cp "$W/$c.B0.lean" "$T/T/B.lean"
  local rc=0
  build "$c-after" "$T" || rc=$?
  if [ "$trace" = present ]; then
    result "$c" "BAD: the kill left T.B's old trace beside the killed compile's outputs (next build: exit $rc, results $(results "$c-after"), .olean $(cmp -s "$W/$c.B0.olean" "$T/$OUT/B.olean" && echo 'of its source' || echo 'of the killed compile'))"
  elif [ "$rc" -ne 0 ]; then result "$c" "BAD: the next build failed ($rc)"
  elif ! cmp -s "$W/$c.B0.olean" "$T/$OUT/B.olean"; then
    result "$c" "BAD: the next build kept the killed compile's .olean for T.B's old source (results $(results "$c-after"))"
  else result "$c" "OK: no trace after the kill; the next build gave T.B its source's .olean (results $(results "$c-after"))"
  fi
}

# local_a TREE LABEL: T.A built in TREE on this machine (the service unreachable, the `local` fallback): no record
local_a() {
  echo "\$ lake -d $1 build T.A (service unreachable)"
  FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=local FAKE_LOG="$W/$2.requests" LAKE_REMOTE_EXEC_LOG="$W/$2.jsonl" \
    "$LAKE" -d "$1" build T.A > "$W/$2.out" 2>&1
}

kill_promote() {
  local c=$1
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/$c.cache"
  if [ "$c" = kill-restored ]; then
    # The first tree's promotion of T.A is in the shared Lake cache with its service record
    local first="$W/kill-restored-first"
    make_tree "$first"
    local_a "$first" "$c-first-a" || { result "$c" "INVALID: the first tree's local build of T.A failed"; return; }
    build "$c-first" "$first" || { result "$c" "INVALID: the first tree's build of T.B failed"; return; }
    if [ "$(runs "$c-first")" != T.A,T.B ]; then
      result "$c" "INVALID: the first tree's build did not promote T.A (runs $(runs "$c-first"))"; return
    fi
  fi
  T="$W/$c"
  make_tree "$T"
  # With the first tree's cache, T.A's local build would restore that tree's promoted outputs, record and all; and T.B
  # is edited, so that its build sends a request (which promotes T.A) instead of restoring the first tree's T.B
  if [ "$c" = kill-restored ]; then
    LAKE_CACHE_DIR="$W/$c-local.cache" local_a "$T" "$c-a" || { result "$c" "INVALID: the local build of T.A failed"; return; }
    # Its build record, without which T.A's trace does not count with the shared cache (PC14 r9): T.A would then be
    # restored from the first tree's local entry before any promotion
    mkdir -p "$LAKE_CACHE_DIR/builds" && cp "$W/$c-local.cache/builds/"* "$LAKE_CACHE_DIR/builds/"
    printf '\ndef b3 : Nat := 3\n' >> "$T/T/B.lean"
  else
    local_a "$T" "$c-a" || { cat "$W/$c-a.out"; result "$c" "INVALID: the local build of T.A failed"; return; }
  fi
  [ -e "$T/$OUT/A.trace" ] || { result "$c" "INVALID: the local build of T.A left no trace"; return; }
  killed "$c-killed" "$T" A.
  if [ "$KILLED" != 1 ]; then result "$c" "INVALID: the promotion of T.A did not stop at its outputs' hashes"; return; fi
  local ran
  ran=$(runs "$c-killed")
  if [ "$c" = kill-restored ] && [ "$ran" != - ]; then
    result "$c" "INVALID: the promotion ran T.A on the service (runs $ran) instead of restoring it"; return
  fi
  if [ "$c" = kill-promote ] && [ "$ran" != T.A ]; then
    result "$c" "INVALID: the killed build did not run T.A's promotion on the service (runs $ran)"; return
  fi
  local trace=absent rc=0
  [ -e "$T/$OUT/A.trace" ] && trace=present
  build "$c-after" "$T" || rc=$?
  if [ "$trace" = present ]; then result "$c" "BAD: the kill left T.A's old trace beside the promotion's outputs"
  elif [ "$rc" -ne 0 ]; then result "$c" "BAD: the next build failed ($rc)"
  else result "$c" "OK: no trace after the kill; the next build succeeded (results $(results "$c-after"))"
  fi
}

# rest CASE: T.A's `.olean` rewritten at rest after a settled build, with its `.hash` file kept
rest() {
  local c=$1
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  [ "$c" = rest-off ] && export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
  T="$W/$c"
  make_tree "$T"
  export LAKE_CACHE_DIR="$W/$c.cache"
  build "$c-fill" "$T" && build "$c-settle" "$T" || { result "$c" "INVALID: a first build failed"; return; }
  local f="$T/$OUT/A.olean"
  cp "$f" "$W/$c.orig.olean"
  if [ "$c" = rest-off ]; then
    # in place: the same file, other bytes
    chmod u+w "$f"
    printf 'not the olean that T.A compiled\n' > "$f"
  else
    drop_stamp T.A
    # another file with one link (not the cache's entry)
    printf 'not the olean that T.A compiled\n' > "$W/$c.other"
    mv -f "$W/$c.other" "$f"
  fi
  local rc=0
  build "$c-after" "$T" || rc=$?
  if [ "$rc" -ne 0 ]; then result "$c" "BAD: the next build failed ($rc)"
  elif ! cmp -s "$W/$c.orig.olean" "$f"; then
    result "$c" "BAD: the next build replayed T.A's .olean rewritten at rest (runs $(runs "$c-after"), results $(results "$c-after"))"
  else result "$c" "OK: T.A's .olean is its own again (runs $(runs "$c-after"), results $(results "$c-after"))"
  fi
}

n=0
for c in $CASES; do
  echo "=== $c"
  case $c in
    kill-compile|kill-compile-cache) kill_compile "$c" ;;
    kill-promote|kill-restored) kill_promote "$c" ;;
    rest-*) rest "$c" ;;
    *) result "$c" "INVALID: no such case" ;;
  esac
  n=$((n + 1))
done
if [ "$n" -eq 0 ]; then echo "PUBLISH-SUMMARY: FAIL: no case ran"; exit 2; fi
if [ "${#failed[@]}" -gt 0 ]; then echo "PUBLISH-SUMMARY: FAIL: ${failed[*]} (of $n)"; exit 1; fi
echo "PUBLISH-SUMMARY: PASS: $n cases"
