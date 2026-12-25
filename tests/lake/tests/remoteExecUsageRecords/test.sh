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

# The fake materializes the real bytes but reports a wrong digest. Lake's arrival check cannot tell wrong bytes from a
# wrong digest: it fetches the output again, which still differs, so T.B fails and leaves neither that output nor B's
# trace, and B gets no usage store entry, while A, whose digests are right, gets one. The `olean-cache` arm writes the
# artifact cache, so each rejected olean goes into its quarantine; in `olean-noquarantine` a file holds the quarantine's
# path, so Lake removes each rejected olean instead. The `qtrace` arm reports a wrong digest of B's question trace.
for arm in olean olean-cache olean-noquarantine qtrace; do (
  ext=${arm%%-*}
  label="mismatch-$arm"
  tree="$W/$label"
  export LAKE_CACHE_DIR="$W/$label-cache" FAKE_CAS="$W/$label-cas"
  case "$arm" in
    olean-*) export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true ;;
    *) export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false ;;
  esac
  if [ "$arm" = olean-noquarantine ]; then
    mkdir -p "$LAKE_CACHE_DIR"
    : > "$LAKE_CACHE_DIR/quarantine"
  fi
  make_records "$tree"
  status=0
  FAKE_WRONG_OUTPUT_DIGEST="T.B:$ext" remote_build "$label" "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  test_cmd_eq $'error T.B\nexecuted T.A' remote_results "$label"
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$label.jsonl" \
    --expect 'T.B:kind=lean,result=error,code=materialize,exitCode=0' --unique
  match_text "T.B: integrity error: these build outputs do not have the build service's bytes, and they still differ after Lake fetched them again" "$W/$label.out"
  [ "$arm" = olean-noquarantine ] || match_pat "/T/B\\.$ext .*, failing the job\$" "$W/$label.out"
  for f in A.qtrace A.qcontrib; do test_exp -s "$tree/$OUT/$f"; done
  test_exp ! -e "$tree/$OUT/B.$ext"
  test_exp ! -e "$tree/$OUT/B.trace"
  usage_has_entry "$(usage_store)" T.A
  usage_no_entry "$(usage_store)" T.B
  case "$arm" in
    olean-cache)
      test_cmd_eq "$(dep_hash "$tree/$OUT/A.trace").json" ls "$LAKE_CACHE_DIR/outputs/cutoff"
      test_cmd_eq $'B.olean.0\nB.olean.1' ls "$LAKE_CACHE_DIR/quarantine" ;;
    olean-noquarantine)
      # The quarantine's error spans two lines, so the warning ends on the second.
      match_pat "/T/B\\.olean .*but it has other bytes\\); could not move it into quarantine " "$W/$label.out"
      match_pat "^  file: .*/quarantine\\); removed it, failing the job\$" "$W/$label.out"
      test_exp -f "$LAKE_CACHE_DIR/quarantine" ;;
  esac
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
