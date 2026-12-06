#!/usr/bin/env bash
# LINUX-2676: the source keep before a service action is sent (requires #24).
source ../sourceKeep/compare.sh
if [[ ! -f $REMOTE_DIR/usage-cutoff.sh ]]; then service_skip; fi
source "$REMOTE_DIR/usage-cutoff.sh"
export LAKE_USAGE_CUTOFF_KEEP=true LAKE_USAGE_CUTOFF_TRACE=1

# The `run` targets but #28's LakeHash actions (`<module>:hashes`), which hash held outputs and compile nothing.
compile_targets() {
  local targets
  targets=$(run_targets "$1") || return
  grep -v ':hashes$' <<< "$targets" || [[ $? == 1 ]]
}

service_edit() {
  local edit=$1 targets
  W="$CASE"
  export LAKE_CACHE_DIR="$CASE/cache" FAKE_CAS="$CASE/cas"
  keep_fixture
  # SR-3 builds with a timeout other than the default, which the service mixes into every trace it makes
  # (`RemoteSession.mixTimeout` appends an input): the keep must still find the source among the trace's inputs by
  # the path that captions it. Generous, so that no action of this row can reach it.
  if [[ $edit == remote ]]; then export LAKE_REMOTE_EXEC_TIMEOUT=7200; fi
  if [[ $edit == cached ]]; then
    # A different Lake tree and cache supply the action cache entry only.
    mkdir "$CASE/prime"
    cp -r lakefile.toml T "$CASE/prime/"
    LAKE_CACHE_DIR="$CASE/prime-cache" remote_build prime "$CASE/prime" -v T.A
  fi
  remote_build seed "$PWD" -v T.A
  if ! grep -q 'lake: usage cutoff:' "$W/seed.out"; then service_skip; fi
  case $edit in
    cached) match_text 'cached T.B' <(remote_results seed) ;;
    remote)
      match_text 'executed T.B' <(remote_results seed)
      targets=$(run_targets seed)
      test "$(grep -cxF 'T.B' <<< "$targets")" = 1
      read_record "$LIB/B" u usage > "$CASE/seed.usage"
      test -s "$CASE/seed.usage" ;;
  esac
  case $edit in
    length) replace_once T/B.lean '-- red' $'-- red\n-- extra' ;;
    *) replace_once T/B.lean '-- red' '-- tan' ;;
  esac
  if [[ $edit == disabled ]]; then export LAKE_USAGE_CUTOFF_KEEP=false; fi
  BUILD_RC=0
  remote_build edit "$PWD" -v T.A || BUILD_RC=$?
  cp "$W/edit.out" "$CASE/edit.log"
  check test "$BUILD_RC" = 0
  local expected=
  case $edit in
    length|disabled)
      expected=T.B
      check_action Built
      if [[ $edit == length ]]; then
        check_verdict length
      else
        check no_match_text 'source keep: decision T.B' "$CASE/edit.log"
      fi
      check match_text 'executed T.B' <(remote_results edit) ;;
    *)
      check_keep
      check_no_build A
      check test "$(remote_results edit kept)" = 'kept T.B'
      check match_pat 'lake: usage cutoff: .*; .*[, ]1 kept($|[^[:alnum:]])' "$CASE/edit.log"
      check match_text 'B-log: seven' "$CASE/edit.log" ;;
  esac
  # Read the complete list of compiles: duplicates and unexpected importer compiles fail.
  check test_cmd_eq "$expected" compile_targets edit
  # Rebuild through the same service route, but not through the fake's action cache.
  LAKE_REMOTE_EXEC=grpc://fake:1 compare_fresh T.A
}

run_stamp_row SR-1 service_edit cached
run_row SR-2 service_edit length
run_stamp_row SR-3 service_edit remote
run_row SR-4 service_edit disabled
finish_rows
