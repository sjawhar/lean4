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

# The worker reports a wrong digest but returns the original bytes at that
# address. The native download must reject those bytes before publishing B.
for ext in olean qtrace; do (
  label="mismatch-$ext"
  tree="$W/$label"
  export LAKE_CACHE_DIR="$W/$label-cache" FAKE_CAS="$W/$label-cas"
  make_records "$tree"
  status=0
  FAKE_WRONG_OUTPUT_DIGEST="T.B:$ext" remote_build "$label" "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'does not match' "$W/$label.out"
  test_cmd "$PYTHON" - "$W/$label.requests" "$FAKE_CAS" "$ext" <<'PY'
import hashlib, json, sys
from pathlib import Path

log, cas, ext = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
rows = [json.loads(line) for line in log.read_text().splitlines()]
result, = [r['result'] for r in rows
           if r.get('answer') == 'run' and r['target'] == 'T.B' and 'result' in r]
out, = [o for o in result['outputs'] if o['rel'].endswith(f'/T/B.{ext}')]
wrong, size = out['digest'].split('/')
data = (cas / wrong).read_bytes()
assert len(data) == int(size) and hashlib.sha256(data).hexdigest() != wrong, (ext, out)
assert any(r.get('method') == 'materialize' and
           any(x['digest'] == out['digest'] for x in r['params']['files']) for r in rows), rows
PY
  test_exp ! -e "$tree/$OUT/B.trace"
  test_exp ! -e "$tree/$OUT/B.$ext"
  usage_has_entry "$(usage_store)" T.A
  usage_no_entry "$(usage_store)" T.B
  remote_build "$label-control" "$tree" T.B:elabArts
  test_exp -s "$tree/$OUT/B.$ext"
  usage_has_entry "$(usage_store)" T.B
); done

# A typed worker error must preserve the verified seed. A signed compiler
# failure reaches ordinary cleanup and cannot leave the old result in the tree.
for fault in service-error compiler-result; do (
  label="oom-$fault"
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
  if [ "$fault" = service-error ]; then
    FAKE_ERROR_TARGET=T.A:OOM remote_build "$label" "$tree" T.A:elabArts || status=$?
    test_exp "$status" = 1
    match_text 'ResourceExhausted' "$W/$label.out"
    test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$label.jsonl" --modules T.A --unique \
      --expect 'T.A:kind=lean,result=error,code=INTERNAL,action=null,exitCode=null'
    test_cmd diff "$W/$label-seed.sums" <(cd "$tree/$OUT" && sha256sum A.*)
  else
    FAKE_FIELDS=new FAKE_OOM_TARGET=T.A remote_build "$label" "$tree" T.A:elabArts || status=$?
    test_exp "$status" = 1
    test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$label.jsonl" --modules T.A --unique \
      --expect 'T.A:kind=lean,result=executed,exitCode=-1,action=digest,stdoutDigest=digest,terminationSignal=null,limits=null'
    for ext in qtrace qcontrib olean trace; do test_exp ! -e "$stem.$ext"; done
    test_cmd "$PYTHON" - "$W/$label.jsonl" "$FAKE_CAS" <<'PY'
import json, sys
from pathlib import Path

row, = [r for r in map(json.loads, open(sys.argv[1])) if r['target'] == 'T.A']
assert (Path(sys.argv[2]) / row['stdoutDigest'].split('/')[0]).read_bytes() == b'T.A: started\n'
PY
  fi
  test_cmd_eq T.A run_targets "$label"
  remote_build "$label-retry" "$tree" T.A:elabArts
  test_cmd_eq T.A run_targets "$label-retry"
  test_cmd_eq 'executed T.A' remote_results "$label-retry"
); done

check_pair restore-off true false store
check_pair writes-off false true no-cache
