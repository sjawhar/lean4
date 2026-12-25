#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# Both builds use the same cache settings, but no state is shared.
check_pair() (
  local label=$1 cache=$2 restore=$3 mode=$4
  local remote="$W/$label-remote" local_tree="$W/$label-local" local_cache="$W/$label-local-cache"
  export LAKE_ARTIFACT_CACHE="$cache" LAKE_RESTORE_ARTIFACTS="$restore"
  export LAKE_CACHE_DIR="$W/$label-remote-cache" FAKE_CAS="$W/$label-cas"
  make_records "$remote"
  remote_build "$label" "$remote" "${record_targets[@]}"
  check_record_requests "$label" "$remote" "${record_modules[@]}"
  test_cmd_eq $'executed M\nexecuted P\nexecuted T.A\nexecuted T.B' remote_results "$label"
  check_record_tree "$label" "$remote" "$LAKE_CACHE_DIR" "$mode" "$label" "${record_modules[@]}"
  make_records "$local_tree"
  LAKE_CACHE_DIR="$local_cache" build_at "$label-local" "$local_tree" "${record_targets[@]}"
  check_record_tree "$label-local" "$local_tree" "$local_cache" "$mode" - "${record_modules[@]}"
  compare_record_trees "$label" "$remote" "$label-local" "$local_tree" "${record_modules[@]}"
)
check_pair cold true true store

# A real Lean error is reported even though the failed action produced no records.
(
  tree="$W/broken"
  export LAKE_CACHE_DIR="$W/broken-cache" FAKE_CAS="$W/broken-cas"
  make_pkg "$tree"
  printf '/-! An intentionally failing service compile. -/\n#check noSuchCutoffConstant\n' > "$tree/T/Bad.lean"
  status=0
  remote_build broken "$tree" T.Bad:elabArts || status=$?
  test_exp "$status" = 1
  check_record_requests broken "$tree" "$record_failure"
  match_text 'Unknown identifier `noSuchCutoffConstant`' "$W/broken.out"
  match_text 'error: build failed' "$W/broken.out"
  no_match_text 'unexpected output' "$W/broken.out"
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/broken.jsonl" \
    --expect 'T.Bad:kind=lean,result=executed,exitCode=1,code=null' --unique
  assert_no_records "$tree/$OUT/Bad"
)

# The fake materializes the real bytes but reports a wrong digest, so neither arm may certify B: B gets no usage store
# entry, while A, whose digests are right, gets one.
for ext in olean qtrace; do (
  label="mismatch-$ext"
  tree="$W/$label"
  export LAKE_CACHE_DIR="$W/$label-cache" FAKE_CAS="$W/$label-cas"
  make_records "$tree"
  FAKE_WRONG_OUTPUT_DIGEST="T.B:$ext" remote_build "$label" "$tree" T.B:elabArts
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results "$label"
  for f in A.qtrace A.qcontrib B.qtrace B.qcontrib B.olean; do test_exp -s "$tree/$OUT/$f"; done
  test_cmd "$PYTHON" "$RECORD_CHECK" wrong-digest "$W/$label.jsonl" T.B "$ext" "$tree/$OUT/B.$ext"
  usage_has_entry "$(usage_store)" T.A
  usage_no_entry "$(usage_store)" T.B
); done

# A service run that answers OOM changes nothing of A: its outputs, its question records and its trace stay as the
# seed's compile left them, byte for byte, so the records still describe the outputs beside them, and the trace, whose
# input hash is the seed's, sends A to the service again next time.
(
  label=oom
  tree="$W/$label"
  export LAKE_CACHE_DIR="$W/$label-cache" FAKE_CAS="$W/$label-cas"
  make_pkg "$tree"
  write_a "$tree"
  remote_build "$label-seed" "$tree" T.A:elabArts
  stem="$tree/$OUT/A"
  for ext in qtrace qcontrib olean trace; do test_exp -s "$stem.$ext"; done
  (cd "$tree/$OUT" && sha256sum A.*) > "$W/$label-seed.sums"
  write_a "$tree" 2
  status=0
  LAKE_REMOTE_EXEC_FALLBACK=local FAKE_ERROR_TARGET=T.A:OOM \
    remote_build "$label" "$tree" T.A:elabArts || status=$?
  test_exp "$status" = 1
  test_cmd_eq T.A run_targets "$label"
  test_cmd_eq 'oom T.A' remote_results "$label"
  match_text "the build service's run of T.A failed: T.A: the service answered OOM" "$W/$label.out"
  test_cmd diff "$W/$label-seed.sums" <(cd "$tree/$OUT" && sha256sum A.*)
)

check_pair restore-off true false store
check_pair writes-off false true no-cache
