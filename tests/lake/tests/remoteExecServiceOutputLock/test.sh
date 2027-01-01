#!/usr/bin/env bash
# Two --no-build readers repair one corrupt shared entry. Both must get the service's bytes and leave a verified
# cache entry. On Linux the filesystem gates hold the first reader after it finds corrupt bytes, then let the second
# either wait for the digest lock or publish first. The stand-in also delays the target download in both readers.
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

export LAKE_REMOTE_EXEC_LAZY=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_NO_BUILD_LOCK=0
new_chain seed
LAKE_REMOTE_EXEC_LAZY=0 remote_build seed "$W/seed" T.C
out=$OUT/B.olean
digest=$(remote_digest "$W/seed" T.B olean)
export REPAIR_ENTRY="$LAKE_CACHE_DIR/artifacts/$(hash_of "$W/seed" T.B olean).olean"
export REPAIR_LOCK="$LAKE_CACHE_DIR/locks/service-outputs/${digest%%/*}"
export REPAIR_GATES="$W/gates"
blob=$(cas_blob "$digest")
test_cmd cmp "$blob" "$REPAIR_ENTRY"
test_cmd rm -f "$REPAIR_LOCK"
for name in first second; do
  test_cmd cp -a "$W/seed" "$W/$name"
  test_cmd rm "$W/$name/$out" "$W/$name/$out.hash"
done
flip_last "$REPAIR_ENTRY"
test_cmd_fails cmp -s "$blob" "$REPAIR_ENTRY"

preload=()
if [ "$UNAME" = Linux ]; then
  test_cmd mkdir "$REPAIR_GATES"
  test_cmd cc -std=c11 -Wall -Wextra -Werror -shared -fPIC -o "$W/repair-gates.so" repair-gates.c -ldl
  preload=(LD_PRELOAD="$W/repair-gates.so${LD_PRELOAD:+:$LD_PRELOAD}")
fi

start_reader() {
  local name=$1
  env ${preload[@]+"${preload[@]}"} REPAIR_READER="$name" FAKE_MATERIALIZE_DELAY_MS=/T/B.olean:200 \
    FAKE_LOG="$W/$name.requests" LAKE_REMOTE_EXEC_LOG="$W/$name.jsonl" LAKE_REMOTE_EXEC=grpc://fake:1 \
    "$LAKE" -d "$W/$name" pack --no-build > "$W/$name.out" 2>&1 &
}

first_pid= second_pid=
cleanup() {
  for pid in "$first_pid" "$second_pid"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
}
trap cleanup EXIT

start_reader first
first_pid=$!
if [ "$UNAME" = Linux ]; then
  await_marker "$first_pid" first test -e "$REPAIR_GATES/first.quarantine"
fi
start_reader second
second_pid=$!

second_exit=0
if [ "$UNAME" = Linux ]; then
  second_arrived() { [ -e "$REPAIR_GATES/second.waiting" ] || [ -e "$REPAIR_GATES/second.published" ]; }
  await_marker "$second_pid" second second_arrived
  if [ -e "$REPAIR_GATES/second.waiting" ]; then
    echo 'Second reader is waiting for the first reader to repair the entry'
  else
    # With the old bypass, force the stale repair to unlink the second reader's just-published entry before that
    # reader can link it into its tree. Hold the first reader before it can republish the entry.
    test_cmd touch "$REPAIR_GATES/first.quarantine.go"
    await_marker "$first_pid" first test -e "$REPAIR_GATES/first.republish"
    test_cmd touch "$REPAIR_GATES/second.published.go"
    wait "$second_pid" || second_exit=$?
    second_pid=
  fi
  test_cmd touch "$REPAIR_GATES/first.quarantine.go" "$REPAIR_GATES/first.republish.go"
fi
first_exit=0
wait "$first_pid" || first_exit=$?
first_pid=
if [ -n "$second_pid" ]; then
  wait "$second_pid" || second_exit=$?
  second_pid=
fi
cat "$W/first.out" "$W/second.out"
echo "Readers exited: first=$first_exit second=$second_exit"
test_exp "$first_exit" = 0
test_exp "$second_exit" = 0
for name in first second; do
  test_cmd cmp "$blob" "$W/$name/$out"
  test_cmd_eq '' requests "$name" run
done
test_cmd cmp "$blob" "$REPAIR_ENTRY"
echo 'Both readers and the shared cache have the verified service output'
