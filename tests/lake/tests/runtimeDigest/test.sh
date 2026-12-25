#!/usr/bin/env bash
# `runtimeDigest` (C3 of doc/dev/usage-trace.md): what runs a compile from outside the toolchain. `lean --runtime-digest`
# prints the SHA-256 of every file the process mapped at startup outside the toolchain, each read through a descriptor
# whose device and inode are the mapping's; objects mapped later are bound by their bytes in the read record. Checked,
# each beside a control:
# - two runs in one environment print one digest, and an `LD_LIBRARY_PATH` of an empty directory changes nothing;
# - a copy of the host's `libm.so.6` that `LD_LIBRARY_PATH` makes the loader map gives another digest, and the copy's
#   bytes changed in place, with its path, inode, size and modification time kept, another again;
# - `lean --require-runtime=HEX` compiles under the runtime HEX names and exits with 78, writing no output, under another,
#   with the record of its refusal in the file `LEAN_RUNTIME_REFUSAL` names; a compile's own exit with 78 writes none;
# - a plugin A whose `DT_NEEDED` dependency B the loader pulls in: the record holds a `dlopen` of each with all its
#   bytes; B rebuilt with other bytes changes B's row only; a library A's initializer loads past any recorded load
#   (`RUNTIME_TEST_LAZY`) is found by the end-of-compile sweep with its bytes, and one it loads and then removes
#   (`RUNTIME_TEST_GONE`) is a `mapping` that matched no file, after which the sweep fails;
# - a startup file whose stamp moves during the compile makes the sweep fail;
# - a library the process mapped at startup, changed while the process is stopped before main (its status-change time
#   then lies after the process started), leaves the process with no runtime digest, and `mappedCode` refuses it; the
#   same stop with nothing changed measures both.
# A file changed less than 2 s before a process started is not measured either, so the test waits 2.5 s after it changes
# a library and before a process maps it.
source ../common.sh

TEST_DIR=$PWD
./clean.sh
trap 'cd "$TEST_DIR" && ./clean.sh' EXIT
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the runtime digest reads /proc/self/maps (Linux only)"
  exit 0
fi
mkdir -p work/lib work/empty
cd work

# The digests below compare loader environments this test sets, from none
unset LD_LIBRARY_PATH LD_PRELOAD
digest() { lean --runtime-digest; }
D1=$(digest)
echo "runtimeDigest $D1"
grep -qxE '[0-9a-f]{64}' <<<"$D1"
test_exp "$(digest)" = "$D1"
test_exp "$(LD_LIBRARY_PATH=$PWD/empty digest)" = "$D1"

# The host's libm, as the loader resolves it for `lean`
LIBM=$(ldd "$(lean --print-prefix)/bin/lean" | awk '$1 == "libm.so.6" {print $3}')
echo "libm: $LIBM"
test_exp -f "$LIBM"
cp "$LIBM" lib/libm.so.6
sleep 2.5
D2=$(LD_LIBRARY_PATH=$PWD/lib digest)
echo "with the copy: $D2"
test_exp "$D2" != "$D1"
test_exp "$(LD_LIBRARY_PATH=$PWD/lib digest)" = "$D2"
# `--require-runtime`: under the runtime it names a compile runs and writes its output and no refusal; under another
# one (the copy of libm) it exits with 78, writes nothing, and records its refusal where `LEAN_RUNTIME_REFUSAL` says;
# with a malformed digest it exits with 1; a compile that exits with 78 itself, past the check, records no refusal
printf 'def required : Nat := 1\n' > Req.lean
LEAN_RUNTIME_REFUSAL=$PWD/refusal.json lean --require-runtime="$D1" -o Req.olean Req.lean
test_exp -s Req.olean
test_exp ! -e refusal.json
rm -f Req.olean
rc=0
LD_LIBRARY_PATH=$PWD/lib LEAN_RUNTIME_REFUSAL=$PWD/refusal.json lean --require-runtime="$D1" -o Req.olean Req.lean \
  || rc=$?
test_exp "$rc" = 78
test_exp ! -e Req.olean
test_exp "$(cat refusal.json)" = "{\"required\": \"$D1\", \"measured\": \"$D2\"}"
rm -f refusal.json
rc=0
LD_LIBRARY_PATH=$PWD/lib lean --require-runtime="$D1" -o Req.olean Req.lean || rc=$?
test_exp "$rc" = 78
test_exp ! -e refusal.json
printf '#eval (IO.Process.exit 78 : IO Unit)\n' > Exit78.lean
rc=0
LEAN_RUNTIME_REFUSAL=$PWD/refusal.json lean --require-runtime="$D1" Exit78.lean || rc=$?
test_exp "$rc" = 78
test_exp ! -e refusal.json
rc=0
lean --require-runtime=xyz -o Req.olean Req.lean || rc=$?
test_exp "$rc" = 1
test_exp ! -e Req.olean
# The copy is mapped, by its real path, only under that `LD_LIBRARY_PATH`
printf '#eval show IO Unit from do\n  IO.println s!"MAPPED {((← IO.FS.readFile "/proc/self/maps").splitOn "%s").length != 1}"\n' \
  "$(realpath lib/libm.so.6)" > Maps.lean
test_exp "$(LD_LIBRARY_PATH=$PWD/lib lean Maps.lean)" = "MAPPED true"
test_exp "$(lean Maps.lean)" = "MAPPED false"
python3 ../inplace.py lib/libm.so.6
sleep 2.5
D3=$(LD_LIBRARY_PATH=$PWD/lib digest)
echo "after the change in place: $D3"
test_exp "$D3" != "$D2"
test_exp "$D3" != "$D1"

# A library mapped at startup and changed while the process is stopped before main: `stop.so` stops it in its
# constructor, after the loader mapped every file
cat > stop.c <<'EOF'
#include <signal.h>
#include <stdlib.h>
__attribute__((constructor)) static void stop_before_main(void) {
  if (getenv("RUNTIME_TEST_STOP")) raise(SIGSTOP);
}
EOF
printf 'int runtime_test_nop(void) { return 0; }\n' > nop.c
mkdir -p pre
cc -shared -fPIC -o pre/stop.so stop.c
cc -shared -fPIC -o pre/libnop.so nop.c
printf '#eval show IO Unit from do\n  match (← Lean.ModuleUsage.mappedCode) with\n  | .ok _ => IO.println "MAPPED ok"\n  | .error e => IO.println s!"MAPPED error: {e}"\n' \
  > MappedCode.lean
sed -i '1i import Lean.Util.RuntimeDigest' MappedCode.lean
sleep 2.5
PRE="$PWD/pre/stop.so $PWD/pre/libnop.so"
# stopped CHANGE CMD...: runs CMD stopped before main, runs CHANGE while it is stopped, waits 3 s and continues it;
# CMD's standard output and error go to stopped.out, its exit code to $stopped_rc
stopped() {
  local change=$1 pid st
  shift
  (exec env RUNTIME_TEST_STOP=1 LD_PRELOAD="$PRE" "$@") > stopped.out 2>&1 &
  pid=$!
  for _ in $(seq 400); do
    st=$(awk '/^State:/{print $2}' "/proc/$pid/status" 2> /dev/null)
    [ "$st" = T ] && break
    sleep 0.05
  done
  test_exp "$st" = T
  "$change"
  sleep 3
  kill -CONT "$pid"
  stopped_rc=0
  wait "$pid" || stopped_rc=$?
  cat stopped.out
}
nothing() { :; }
touch_nop() { touch pre/libnop.so; }
stopped nothing lean --runtime-digest
test_exp "$stopped_rc" = 0
grep -qxE '[0-9a-f]{64}' stopped.out
stopped touch_nop lean --runtime-digest
test_exp "$stopped_rc" = 1
match_text "libnop.so" stopped.out
sleep 2.5
stopped nothing lean MappedCode.lean
match_text "MAPPED ok" stopped.out
stopped touch_nop lean MappedCode.lean
match_text "MAPPED error:" stopped.out
match_text "libnop.so" stopped.out

# A file of the startup digest whose stamp moves during the compile
cat > Stamp.lean <<'EOF'
import Lean.Util.RuntimeDigest
#eval show IO Unit from do
  if (← IO.getEnv "RUNTIME_TEST_TOUCH").isSome then
    discard <| IO.Process.run {cmd := "touch", args := #["lib/libm.so.6"]}
  IO.println s!"SWEEP {← Lean.ModuleUsage.runtimeSweepOk}"
EOF
test_exp "$(LD_LIBRARY_PATH=$PWD/lib lean Stamp.lean)" = "SWEEP true"
test_exp "$(LD_LIBRARY_PATH=$PWD/lib RUNTIME_TEST_TOUCH=1 lean Stamp.lean)" = "SWEEP false"

# A plugin, its dependency, and the libraries its initializer loads
INCLUDE="$(lean --print-prefix)/include"
build_dep() { cc -shared -fPIC -o lib/libdep.so -DDEP_VALUE="$1" ../Dep.c; }
build_dep 1
cc -shared -fPIC -I"$INCLUDE" -o lib/libplugin.so ../Plugin.c -Llib -ldep -Wl,-rpath,'$ORIGIN' -ldl
cc -shared -fPIC -o lib/liblazy.so -DDEP_VALUE=2 ../Dep.c
cat > Load.lean <<'EOF'
import Lean.Util.RuntimeDigest
#eval show IO Unit from do
  IO.println s!"SWEEP {← Lean.ModuleUsage.runtimeSweepOk}"
  IO.println s!"NANOS {← Lean.ModuleUsage.runtimeDigestNanos}"
EOF
load() {  # load NAME [VAR=VALUE...]: compiles Load.lean with the plugin, writing the record NAME.json and NAME.out
  local name=$1
  shift
  env LEAN_READ_RECORD_FULL=1 "$@" lean --plugin=lib/libplugin.so --reads="$name.json" Load.lean > "$name.out"
  cat "$name.out"
}
load base
cp lib/libdep.so dep1.so
cp lib/liblazy.so lib/libgone.so
load lazy RUNTIME_TEST_LAZY="$PWD/lib/liblazy.so" RUNTIME_TEST_GONE="$PWD/lib/libgone.so"
test_exp ! -e lib/libgone.so
build_dep 3
load changed
python3 ../rows.py "$PWD"
