#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Two build slots (`buildSlotCount`): `probe` (`lakefile.lean`) takes both at once only if each slot came back after a
# failure inside it, in the continuation form and in the blocking form
LEAN_NUM_THREADS=2 test_out "slotRelease: 2 of 2 slots back after 2 failures" build probe

failures=0

# One slot and one worker of the task pool, and no blocking wait for a slot lending its worker
# (`LAKE_MAX_LENT_SLOT_WAITS=0`): `grant` passes only if the code that holds a slot runs while the only worker waits for
# that slot. Otherwise `grant` fails after 30 s, and Lake, whose worker still waits, does not exit until `timeout` stops
# it.
echo '$ lake build grant  # LEAN_NUM_THREADS=1 LAKE_MAX_LENT_SLOT_WAITS=0'
rc=0; LEAN_NUM_THREADS=1 LAKE_MAX_LENT_SLOT_WAITS=0 timeout -k 10 90 "$LAKE" build grant > produced.out 2>&1 || rc=$?
cat produced.out
if [ "$rc" = 0 ] && match_text "slotRelease: the step ran in its slot while the only worker waited for a slot" produced.out
then
  echo "slotRelease: grant: ok"
else
  echo "slotRelease: grant: lake exited with code $rc (124 or 137: it did not exit within 90 s): FAIL"
  failures=$((failures + 1))
fi

# The `-o` case: a service-mode build, through the fake service (../remoteExec/fake_lean_remote.py), of a package of N
# independent modules, with one slot and one worker (`LEAN_NUM_THREADS=1`) and no blocking wait for a slot lending its
# worker (`LAKE_MAX_LENT_SLOT_WAITS=0`). A seed build fills the fake's action cache first. The fake holds the `run`
# answers until all N are in flight (FAKE_ANSWER_BARRIER), so that they come together. Then each module's job waits for
# the slot to hash its outputs and to copy them into the writable artifact cache holding no worker (`JobK`), while the
# job that packs the module's archive for `-o` (`Module.packLtar`) waits for it holding its worker. The build must end
# within `timeout`'s 120 s: a slot that went to a module's code waiting for a worker, while each worker waited for a
# slot, would never come back.
N=32
WORK="$(pwd)/work"
mkdir -p "$WORK/tmp"
# The fake's per-action roots go under `work`, which clean.sh removes
export TMPDIR="$WORK/tmp" PYTHONDONTWRITEBYTECODE=1
unset LAKE_USAGE_CUTOFF LAKE_RESTORE_ARTIFACTS LAKE_REMOTE_EXEC_SKIP_CACHE
export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_ARTIFACT_CACHE=true
export LAKE_REMOTE_EXEC_CLIENT="$(pwd)/../remoteExec/fake_lean_remote.py" FAKE_CAS="$WORK/cas"
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"

# gen DIR: a package of N modules `Mx.M<i>`, each `def m<i> := <i>`, which its library `Mx` builds
gen() {
  mkdir -p "$1/Mx"
  printf 'name = "mx"\n\n[[lean_lib]]\nname = "Mx"\nglobs = ["Mx.+"]\n' > "$1/lakefile.toml"
  for i in $(seq 0 $((N - 1))); do echo "def m$i := $i" > "$1/Mx/M$i.lean"; done
}

gen "$WORK/seed"
echo '$ lake -d work/seed build Mx'
LAKE_CACHE_DIR="$WORK/seed.cache" "$LAKE" -d "$WORK/seed" build Mx > "$WORK/seed.log" 2>&1 || {
  tail -n 40 "$WORK/seed.log"; echo "slotRelease: the seed build failed"; exit 1; }

dir="$WORK/o"
gen "$dir"
echo '$ lake -d work/o build Mx -o work/o.outputs.jsonl  # LEAN_NUM_THREADS=1 LAKE_MAX_LENT_SLOT_WAITS=0'
LEAN_NUM_THREADS=1 LAKE_MAX_LENT_SLOT_WAITS=0 LAKE_CACHE_DIR="$dir.cache" FAKE_CONCURRENT=1 \
  FAKE_ANSWER_BARRIER="$dir.barrier" FAKE_INFLIGHT="$dir.inflight" \
  timeout -k 10 120 "$LAKE" -d "$dir" build Mx -o "$dir.outputs.jsonl" > "$dir.log" 2>&1 &
pid=$!
# The barrier opens once the fake has N runs in flight, or 25 s after the first reached it (within the fake's 30 s)
first=''
while kill -0 "$pid" 2> /dev/null; do
  if [ -e "$dir.barrier.ran" ]; then
    [ -n "$first" ] || first=$SECONDS
    most=$(cat "$dir.inflight" 2> /dev/null || true)
    { [ "${most:-0}" -ge "$N" ] || [ $((SECONDS - first)) -ge 25 ]; } && break
  fi
  sleep 0.1
done
touch "$dir.barrier.answer"
rc=0; wait "$pid" || rc=$?
if [ "$rc" = 0 ] && match_text "lake: remote: ok; $N cached (0 from manifest), 0 executed, 0 local;" "$dir.log" &&
    test_exp "$(tail -n +2 "$dir.outputs.jsonl" | grep -c .)" = "$N"
then
  echo "slotRelease: -o: ok"
else
  tail -n 40 "$dir.log"
  echo "slotRelease: -o: lake exited with code $rc (124 or 137: it did not end within 120 s): FAIL"
  failures=$((failures + 1))
fi

test_exp "$failures" = 0
