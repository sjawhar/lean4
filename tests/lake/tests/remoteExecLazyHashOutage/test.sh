#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# A hash upload can fail while cached outputs remain readable.
seed_chain T.B
cat > "$W/upload-outage.json" <<'JSON'
{"error": {"code": "UNAVAILABLE", "message": "uploading the action's inputs: the wait's bound ran out: the service did not answer within 2m0s"}}
JSON

failures=0
for fallback in fail default; do
  for code in unavailable timeout; do
    name="hash-$code-$fallback"
    # A background subshell keeps `set -e`, which a subshell tested by `||` loses, and lets every case run.
    (
      if [ "$fallback" = default ]; then unset LAKE_REMOTE_EXEC_FALLBACK; fi
      if [ "$code" = unavailable ]; then
        export FAKE_REPLAY_TARGET=T.A:hashes FAKE_REPLAY_FILE="$W/upload-outage.json"
      else
        export FAKE_TIMEOUT_TARGET=T.A:hashes
      fi
      for lazy in 0 1; do
        label="$name-$lazy"
        new_chain "$label"
        LAKE_REMOTE_EXEC_LAZY=$lazy remote_status 0 "$label" "$W/$label" -v T.B
        test_cmd_eq $'cached T.A\ncached T.B' remote_results "$label"
        match_text '2 cached (0 from manifest), 0 executed, 0 local;' "$W/$label.out"
        lazy_check verdict "$W/$label.jsonl" "$W/$label.out" "$W/$label" "$LAKE_REMOTE_EXEC_SYSROOT" 0 \
          > "$W/$label.verdict"
        lazy_check trace-keys "$W/$label" T.A T.B > "$W/$label.keys"
      done
      test_cmd_eq '' lazy_check runs "$W/$name-0.requests" LakeHash
      test_cmd_eq T.A:hashes lazy_check runs "$W/$name-1.requests" LakeHash T.A:hashes
      lazy_check all-fetched "$W/$name-1.requests" "$W/$name-1" T.A
      lazy_check same-outputs "$W/$name-0" "$W/$name-1" T.A
      held_only "$W/$name-1" T.B
      test_cmd diff -u "$W/$name-0.keys" "$W/$name-1.keys"
      test_cmd diff -u "$W/$name-0.verdict" "$W/$name-1.verdict"
    ) &
    wait "$!" || failures=$((failures + 1))
  done
done
test_exp "$failures" = 0

new_chain hash-internal
FAKE_ERROR_TARGET=T.A:hashes:INTERNAL LAKE_REMOTE_EXEC_LAZY=1 remote_status 1 hash-internal "$W/hash-internal" T.B
match_text 'hashing T.A on the build service failed: T.A:hashes: the service answered INTERNAL' \
  "$W/hash-internal.out"
test_cmd_eq T.A:hashes lazy_check runs "$W/hash-internal.requests" LakeHash
test_cmd_eq '' requests hash-internal materialize
