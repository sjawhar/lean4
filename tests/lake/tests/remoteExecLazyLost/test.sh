#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_REMOTE_EXEC_LAZY=1

seed_chain
LAKE_REMOTE_EXEC_LAZY=0 service_at lean-expected "$W/seed" env lean T/C.lean

# L-1: a lost materialization names A's digest and the retry succeeds after one rebuild.
fresh_chain fetch-repair
assert_held fetch-repair "$W/fetch-repair" "${chain[@]}"
a=$(remote_digest "$W/fetch-repair" T.A olean)
FAKE_MATERIALIZE_FAIL=UNAVAILABLE:T/A.olean FAKE_MATERIALIZE_FAIL_ONCE=1 \
  service_at repaired "$W/fetch-repair" env lean T/C.lean
test_cmd_eq 'T.A!' module_runs repaired
lazy_check fetch-once "$W/repaired.requests" "$a"
match_command lean-expected "$W/seed" repaired "$W/fetch-repair"
no_match_text unreachable <(cat "$W/repaired.stdout" "$W/repaired.stderr")
files_match "$W/seed" "$W/fetch-repair" "${imports[@]}"

# L-2: do not let an action-cache hit for B bypass input resolution. A is already
# traced in this tree and only B's source is new, so the first digest consumer is B.
fresh_chain run-repair T.A
printf '\ndef recoveryEdit : Nat := b\n' >> "$W/run-repair/T/B.lean"
a=$(remote_digest "$W/run-repair" T.A olean)
FAKE_DROP_ONCE="$a" remote_build lost-input "$W/run-repair" T.B
test_cmd_eq $'T.B\nT.A!\nT.B' module_runs lost-input
test_exp -f "$FAKE_CAS.dropped-${a%/*}"
lazy_check by-digest "$W/lost-input.requests" "$W/run-repair" T.B T.A olean
held_only "$W/run-repair" T.B

# L-3: a lost output cannot be rebuilt under --no-build. Use a different once marker.
fresh_chain no-build
FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/T/A.olean FAKE_MATERIALIZE_FAIL_ONCE=1 \
  status_is nonzero service_at no-build-fetch "$W/no-build" setup-file T/C.lean --no-build --no-cache
match_text T.A "$W/no-build-fetch.stderr"
test_cmd_eq '' requests no-build-fetch run
match_text lib/lean/T/A.olean <(materialized no-build-fetch)

# L-4: no bridge is configured, so env cannot reconstruct an output held by the service.
fresh_chain no-session
status_is nonzero lake_at no-session-read "$W/no-session" env lean T/C.lean
for text in T/A.olean T.A LAKE_REMOTE_EXEC; do match_text "$text" "$W/no-session-read.stderr"; done
test_cmd_eq '' requests no-session-read

# L-5: an outage instead of a lost digest. A build may compile locally. The
# fail and wait cases run the reader on separate copies that still have held outputs.
fresh_chain outage
cp -r "$W/outage" "$W/outage-local"
touch "$W/down"
FAKE_DOWN_FILE="$W/down" LAKE_REMOTE_EXEC_FALLBACK=local \
  service_at outage-local "$W/outage-local" build +T.A:olean
match_text 'local T.A' <(remote_results outage-local)
test_exp -f "$W/outage-local/$OUT/A.olean"
FAKE_DOWN_FILE="$W/down" status_is 75 service_at outage-fail "$W/outage" env lean T/C.lean
held_only "$W/outage" T.A
FAKE_DOWN_FILE="$W/down" LAKE_REMOTE_EXEC_FALLBACK=wait \
  service_at outage-wait "$W/outage" env lean T/C.lean &
pid=$!
if ! await_marker "$pid" outage-wait grep -q '"answer": "hello".*"reachable": false' "$W/outage-wait.requests"; then
  rm "$W/down"
  wait "$pid" || true
  exit 1
fi
rm "$W/down"
wait "$pid"
test_cmd_eq $'lib/lean/T/A.olean\nlib/lean/T/B.olean' materialized outage-wait
match_command lean-expected "$W/seed" outage-wait "$W/outage"

# L-6: the hash reply is deliberately short, and must not leave an incomplete trace.
new_chain hash-short
FAKE_HASH_SHORT=1 remote_status 1 hash-short "$W/hash-short" T.A
test_cmd "$PYTHON" "$REMOTE_FIXTURES/lines_check.py" "$W/hash-short.jsonl" --modules T.A \
  --expect 'T.A:result=error,code=materialize'
test_exp ! -e "$W/hash-short/$OUT/A.trace"
test_cmd_eq '' requests hash-short materialize
