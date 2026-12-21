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
  check_record_requests "$label" "$remote" on "${record_modules[@]}"
  test_cmd_eq $'executed M\nexecuted P\nexecuted T.A\nexecuted T.B' remote_results "$label"
  check_record_tree "$label" "$remote" "$LAKE_CACHE_DIR" "$mode" "$label" "${record_modules[@]}"
  make_records "$local_tree"
  LAKE_CACHE_DIR="$local_cache" build_at "$label-local" "$local_tree" "${record_targets[@]}"
  check_record_tree "$label-local" "$local_tree" "$local_cache" "$mode" - "${record_modules[@]}"
  compare_record_trees "$label" "$remote" "$label-local" "$local_tree" "${record_modules[@]}"
)
check_pair cold true true index

# A real Lean error is reported even though the failed action produced no pack.
(
  tree="$W/broken"
  export LAKE_CACHE_DIR="$W/broken-cache" FAKE_CAS="$W/broken-cas"
  make_pkg "$tree"
  printf '/-! An intentionally failing service compile. -/\n#check noSuchCutoffConstant\n' > "$tree/T/Bad.lean"
  status=0
  remote_build broken "$tree" T.Bad:elabArts || status=$?
  test_exp "$status" = 1
  check_record_requests broken "$tree" on "$record_failure"
  match_text 'Unknown identifier `noSuchCutoffConstant`' "$W/broken.out"
  match_text 'error: build failed' "$W/broken.out"
  no_match_text 'unexpected output' "$W/broken.out"
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/broken.jsonl" \
    --expect 'T.Bad:kind=lean,result=executed,exitCode=1,code=null' --unique
  assert_no_records "$tree/$OUT/Bad"
)

# With the cutoff off, no record files on disk and no change to the existing remote summary.
(
  tree="$W/off"
  export LAKE_USAGE_CUTOFF=0 LAKE_CACHE_DIR="$W/off-cache" FAKE_CAS="$W/off-cas"
  make_records "$tree"
  remote_build off "$tree" "${record_targets[@]}"
  check_record_requests off "$tree" off "${record_modules[@]}"
  for spec in "${record_modules[@]}"; do
    mod=${spec%%:*}
    assert_no_records "$tree/.lake/build/lib/lean/${mod//./\/}"
  done
  test_cmd_eq \
    $'lake: remote: ok; 0 cached (0 from manifest), 4 executed, 0 local; other actions: 0 cached, 0 executed, 0 local\nlake: usage cutoff: off, keep on; 4 executed, 0 cached, 0 local, 0 kept' \
    grep -A 1 '^lake: remote: ' "$W/off.out"
)

# The fake materializes the real bytes but reports a wrong digest, so neither arm may certify B.
for ext in olean usage; do (
  label="mismatch-$ext"
  tree="$W/$label"
  export LAKE_CACHE_DIR="$W/$label-cache" FAKE_CAS="$W/$label-cas"
  make_records "$tree"
  FAKE_WRONG_OUTPUT_DIGEST="T.B:$ext" remote_build "$label" "$tree" T.B:elabArts
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results "$label"
  usepack_alone "$tree/$OUT/A" "$tree/$OUT/B"
  usepack_has "$tree/$OUT/A.usepack" k
  usepack_has "$tree/$OUT/B.usepack" u
  usepack_has "$tree/$OUT/B.usepack" v
  test_exp -s "$tree/$OUT/B.olean"
  if [ "$ext" = usage ] && ref=$(usepack_ref "$tree/$OUT/B.usepack" u); then
    # B's `.usage` stays with the service (the outputs hold the key part; `doc/dev/usepack.md`), so no bytes were
    # materialized to check: its pack names it by the digest the run reported, which names no blob the service holds
    reported=$("$PYTHON" -c 'import json, sys
row, = [r for r in map(json.loads, open(sys.argv[1])) if r["target"] == "T.B"]
print(row["outputs"]["usage"])' "$W/$label.jsonl")
    test_exp "$ref" = "$reported"
    test_exp ! -e "$FAKE_CAS/${ref%%/*}"
  else
    if [ "$ext" = usage ]; then
      usepack_part "$tree/$OUT/B.usepack" u > "$W/$label.usage"
      materialized="$W/$label.usage"
    else
      materialized="$tree/$OUT/B.olean"
    fi
    test_cmd "$PYTHON" "$RECORD_CHECK" wrong-digest "$W/$label.jsonl" T.B "$ext" "$materialized"
  fi
  if usepack_has "$tree/$OUT/B.usepack" k; then
    echo "FAILURE: $label wrote a key despite the wrong digest" >&2
    exit 1
  fi
); done

# A directory at the old pack path fails unlink even when the test runs as root.
for mode in remove blocked; do (
  label="oom-$mode"
  tree="$W/$label"
  export LAKE_CACHE_DIR="$W/$label-cache" FAKE_CAS="$W/$label-cas"
  make_pkg "$tree"
  write_a "$tree"
  remote_build "$label-seed" "$tree" T.A:elabArts
  stem="$tree/$OUT/A"
  usepack_alone "$stem"
  usepack_has "$stem.usepack" k
  if [ "$mode" = blocked ]; then
    rm -- "$stem.usepack"
    mkdir "$stem.usepack"
  fi
  write_a "$tree" 2
  status=0
  # Record-only mode sends the action without reading the old pack for a keep.
  LAKE_USAGE_CUTOFF_KEEP=false LAKE_REMOTE_EXEC_FALLBACK=local FAKE_ERROR_TARGET=T.A:OOM \
    remote_build "$label" "$tree" T.A:elabArts || status=$?
  test_exp "$status" = 1
  test_cmd_eq T.A run_targets "$label"
  test_cmd_eq 'oom T.A' remote_results "$label"
  match_text "the build service's run of T.A failed: T.A: the service answered OOM" "$W/$label.out"
  if [ "$mode" = blocked ]; then
    test_exp -d "$stem.usepack"
    match_pat '^warning: .*\.usepack' "$W/$label.out"
  else
    assert_no_records "$stem"
  fi
); done

check_pair restore-off true false no-index
check_pair writes-off false true no-cache
