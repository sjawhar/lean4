#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# A hash upload can fail while cached outputs remain readable. A hash action that answers UNAVAILABLE or TIMEOUT gives
# no hashes, and Lake fetches the outputs instead (`hashHeldFiles`): unlike a module's run, whose TIMEOUT fails the
# module (../remoteExecLazyReplayOutage), the hash action only spares a fetch, so its TIMEOUT fails nothing. Each
# such row ends as with the setting off. Any other error fails the build (`hash-internal`).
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
match_text 'hashing T.A on the build service failed: rpc error: code = Internal desc = T.A:hashes: the service answered INTERNAL' \
  "$W/hash-internal.out"
test_cmd_eq T.A:hashes lazy_check runs "$W/hash-internal.requests" LakeHash
test_cmd_eq '' requests hash-internal materialize

# fetch_lines LABEL TREE: the lines of build LABEL that report its failed fetch, with the tree's path and every digest
# replaced, so that the setting off and on can be compared
fetch_lines() {
  grep -F 'from the build service failed' "$W/$1.out" |
    sed -e "s|$2|<tree>|g" -e 's|[0-9a-f]\{64\}/[0-9]\{1,\}|<digest>|g'
}

# The run answer gives a wrong digest for one output, and the hash action does not answer. With the setting on, Lake
# then fetches the outputs as with it off, so the fetch must reject them as with it off: reclient's `remotetool` takes
# each download by the digest the answer gave, so a file whose bytes the service does not hold under that digest never
# reaches Lake, and the build fails at the fetch with the same message under either setting. Neither the tree nor the
# Lake cache keeps the bytes that do not have the answer's digest (no output file, artifact or mapping) or a trace.
# Before the cutover the download took the file's path and Lake checked the bytes itself, which is why the message was
# Lake's own integrity error (`lake/reclient/lazy_fault_shell_port_test.go`
# `TestLazyHashTimeoutRejectsWrongServiceOutputDigest` holds the same contract against real reclient programs).
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
failures=0
for cutoff in 0 1; do
  for ext in ilean olean c; do
    name="wrong-$ext-c$cutoff"
    (
      export LAKE_USAGE_CUTOFF=$cutoff FAKE_TIMEOUT_TARGET=T.A:hashes FAKE_WRONG_OUTPUT_DIGEST="T.A:$ext"
      dir=$OUT
      if [ "$ext" = c ]; then dir=.lake/build/ir/T; fi
      for lazy in 0 1; do
        label="$name-$lazy"
        new_chain "$label"
        LAKE_REMOTE_EXEC_LAZY=$lazy remote_status 1 "$label" "$W/$label" T.A
        fetch_lines "$label" "$W/$label" > "$W/$label.fetch"
        match_text 'materializing T.A from the build service failed' "$W/$label.out"
        test_exp ! -e "$W/$label/$OUT/A.trace"
        test_exp ! -e "$W/$label/$dir/A.$ext"
        mkdir -p "$LAKE_CACHE_DIR"
        test_cmd_eq '' find "$LAKE_CACHE_DIR" -path '*/outputs/*' -name '*.json'
        test_cmd_eq '' find "$LAKE_CACHE_DIR" -path '*/artifacts/*' -name "*.$ext"
      done
      test_cmd_eq '' lazy_check runs "$W/$name-0.requests" LakeHash
      # The lazy cutoff fetches the `.olean` before it hashes the other outputs, so the rejected download of a
      # misreported `.olean` leaves no hash action to send.
      want=T.A:hashes
      if [ "$cutoff" = 1 ] && [ "$ext" = olean ]; then want=; fi
      test_cmd_eq "$want" lazy_check runs "$W/$name-1.requests" LakeHash
      test_cmd diff -u "$W/$name-0.fetch" "$W/$name-1.fetch"
    ) &
    wait "$!" || { echo "FAILED: $name"; failures=$((failures + 1)); }
  done
done
test_exp "$failures" = 0
