#!/usr/bin/env bash
# The stored toolchain index's key binds the bytes of every executable file mapped into the Lake process
# (`Lake.Usage.ToolchainIndex`), and only a file proved to be the mapped object counts: a file at the mapping's path
# that is another object gives no key. Lake is stopped after the loader mapped its files and before its modules
# initialize (`stop.so`, preloaded, stops the process in its constructor); while it is stopped, the file at the path of
# one mapped library is made another object, and the stop lasts until that file's status-change time has settled.
#
# The changes, each in its own stopped build:
# - rename: a copy of `stop.so` renamed over the preloaded one (a new inode at the path; the kernel marks the mapping
#   deleted). Always run.
# - overlay: a library from a lower layer of an overlayfs root, touched, so overlayfs copies it up: the path then names
#   the new upper file, while the process still maps the lower one (the bytes are unchanged). This is the case a
#   settled status-change time would wrongly accept, since the mapping is not marked deleted.
# - bind: in a user and mount namespace (`unshare -rm`), a directory with a copy of `stop.so` bound over the directory
#   of the preloaded one: the path then names the copy, while the process maps the first. The same kind of case.
# Overlay and bind need privileges a test Job may not have (a writable lower-layer library, user namespaces); each
# prints UNKNOWN when the machine allows it not, and only rename then checks the rule.
#
# Control: the same stop and continue with nothing changed gives the key and maps the stored index.
source ../common.sh
./clean.sh
mkdir -p work
cd work
export LEAN_NUM_THREADS=2
unset LAKE_USAGE_DECISIONS
rc=0
fail() { echo "FAILURE: $*"; rc=1; }

mkdir -p a/P lib
printf 'name = "p"\ndefaultTargets = ["P"]\n[[lean_lib]]\nname = "P"\nglobs = ["P.+"]\n' > a/lakefile.toml
printf 'import Lean\ndef x1 := 1\n' > a/P/M1.lean
cat > stop.c <<'EOF'
#include <signal.h>
#include <stdlib.h>
__attribute__((constructor)) static void stop_before_main(void) {
  if (getenv("ROW_STOP_BEFORE_MAIN")) raise(SIGSTOP);
}
EOF
CC=$(command -v cc || command -v gcc || command -v clang || true)
if [ -z "$CC" ]; then echo "UNKNOWN: no C compiler for stop.so, so the row checked nothing"; exit 1; fi
"$CC" -shared -fPIC -o lib/stop.so stop.c
STOP="$PWD/lib/stop.so"
CACHE="$PWD/cache"

# plain LABEL: `lake build -v` with stop.so preloaded and not stopping
plain() {
  (cd a && LD_PRELOAD="$STOP" LAKE_CACHE_DIR="$CACHE" "$LAKE" build -v) > "$1.out" 2>&1 || {
    tail -30 "$1.out"; fail "$1: lake build failed"; }
  echo "$1: $(grep 'toolchain index:' "$1.out" | tr '\n' ' ')"
}
# stopped LABEL CHANGE: the same build, stopped before main; runs CHANGE (a shell function, given the process id) while
# it is stopped, then waits 3 s (the general settle bound of `stampSettled` is 2 s) and continues it
stopped() {
  local label=$1 change=$2 pid st
  (cd a && exec env ROW_STOP_BEFORE_MAIN=1 LD_PRELOAD="$STOP" LAKE_CACHE_DIR="$CACHE" "$LAKE" build -v) \
    > "$label.out" 2>&1 &
  pid=$!
  for _ in $(seq 200); do
    st=$(awk '/^State:/{print $2}' "/proc/$pid/status" 2>/dev/null)
    [ "$st" = T ] && break
    sleep 0.05
  done
  if [ "$st" != T ]; then kill -9 "$pid" 2>/dev/null; fail "$label: the build did not stop before main"; return; fi
  "$change" "$pid"
  sleep 3
  kill -CONT "$pid"
  wait "$pid" || { tail -30 "$label.out"; fail "$label: lake build failed"; }
  echo "$label: $(grep 'toolchain index:' "$label.out" | tr '\n' ' ')"
}
nothing() { :; }

plain cold
grep -q 'toolchain index: saved' cold.out || fail "cold: no index saved"
sleep 3
printf 'import Lean\ndef x1 := 1\ndef y1 := 1\n' > a/P/M1.lean
plain warm
grep -q 'toolchain index: mapped' warm.out || fail "warm: the index was not mapped"

# control: stopped and continued, nothing changed
printf 'import Lean\ndef x1 := 1\ndef y1 := 2\n' > a/P/M1.lean
stopped control nothing
grep -q 'toolchain index: mapped' control.out || fail "control: stopped and continued with nothing changed, the index was not mapped"

# the change: overlay if the root is an overlayfs whose lower layer holds a library Lake maps and we may touch, else bind
overlay_lib=""
change_overlay() {
  local f
  while read -r f; do
    [ -f "$f" ] && [ -w "$f" ] || continue
    [ "$(stat -f -c %T "$f" 2>/dev/null)" = overlayfs ] || continue
    overlay_lib=$f
    touch "$f"
    return
  done < <(awk '$2 ~ /x/ && $6 ~ /^\/(usr\/)?lib/ {print $6}' "/proc/$1/maps" | sort -u)
}
# rename: a new inode at the preloaded library's path
change_rename() { cp lib/stop.so lib/stop.so.new && mv -f lib/stop.so.new lib/stop.so; }
printf 'import Lean\ndef x1 := 1\ndef y1 := 5\n' > a/P/M1.lean
stopped rename change_rename
grep -q 'toolchain index: no key (' rename.out ||
  fail "rename: a copy was renamed over the preloaded library while the build was stopped, and the build still had a key"
checked="rename"

printf 'import Lean\ndef x1 := 1\ndef y1 := 3\n' > a/P/M1.lean
stopped overlay change_overlay
if [ -n "$overlay_lib" ]; then
  echo "overlay: touched $overlay_lib while the build was stopped"
  grep -q 'toolchain index: no key (' overlay.out ||
    fail "overlay: $overlay_lib was copied up while the build was stopped, and the build still had a key"
  checked="$checked overlay"
else
  echo "UNKNOWN (overlay): no library of a lower overlayfs layer that the row may touch, so overlay checked nothing"
fi

if unshare -rm true 2>/dev/null; then
  # the build inside one user and mount namespace, so that the bind and the build share it
  mkdir -p bindsrc
  cp lib/stop.so bindsrc/stop.so
  cat > bind.sh <<'EOF'
set -u
cd "$1"
LAKE=$2
(cd a && exec env ROW_STOP_BEFORE_MAIN=1 LD_PRELOAD="$PWD/../lib/stop.so" LAKE_CACHE_DIR="$PWD/../cache" "$LAKE" build -v) \
  > bind.out 2>&1 &
pid=$!
for _ in $(seq 200); do
  st=$(awk '/^State:/{print $2}' "/proc/$pid/status" 2>/dev/null)
  [ "$st" = T ] && break
  sleep 0.05
done
[ "$st" = T ] || { kill -9 "$pid"; echo "bind: the build did not stop before main"; exit 1; }
mount --bind "$PWD/bindsrc" "$PWD/lib"
sleep 3
kill -CONT "$pid"
wait "$pid"
EOF
  printf 'import Lean\ndef x1 := 1\ndef y1 := 4\n' > a/P/M1.lean
  unshare -rm bash bind.sh "$PWD" "$LAKE" || fail "bind: the namespaced build failed"
  echo "bind: $(grep 'toolchain index:' bind.out | tr '\n' ' ')"
  grep -q 'toolchain index: no key (' bind.out ||
    fail "bind: another file was bound over the preloaded library's directory while the build was stopped, and the build still had a key"
  checked="$checked bind"
else
  echo "UNKNOWN (bind): unshare -rm is not allowed here, so bind checked nothing"
fi
echo "checked by: $checked"
exit $rc
