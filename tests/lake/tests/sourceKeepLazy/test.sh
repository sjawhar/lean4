#!/usr/bin/env bash
# LINUX-2676 (A5): with lazy service outputs (LAKE_REMOTE_EXEC_LAZY, #28), a source keep fetches each output of the
# module that it reads and that the service holds.
./clean.sh
source ../sourceKeep/compare.sh
if [[ ! -f $REMOTE_DIR/lazy.sh ]]; then service_skip; fi
source "$REMOTE_DIR/lazy.sh"
export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_KEEP=true LAKE_USAGE_CUTOFF_TRACE=1 LAKE_REMOTE_EXEC_LAZY=1

# B's records in the layout before packs: a `.usekey` of their own, and the `.usage` and `.resolved` held by the
# service with B's `.olean`. A comment edit of the same width keeps B after fetching those three; A does not run.
lazy_chain() {
  W="$CASE"
  export FAKE_CAS="$CASE/cas"
  keep_fixture
  remote_build seed "$PWD" -v T.A
  if ! grep -q 'lake: usage cutoff:' "$W/seed.out"; then service_skip; fi
  usepack_part "$LIB/B.usepack" k > "$LIB/B.usekey"
  rm -f -- "$LIB/B.usepack" "$LIB/B.olean" "$LIB/B.olean.hash"
  for ext in olean usage resolved; do test ! -e "$LIB/B.$ext"; done
  replace_once T/B.lean '-- red' '-- tan'
  BUILD_RC=0
  remote_build edit "$PWD" -v T.A || BUILD_RC=$?
  cp "$W/edit.out" "$CASE/edit.log"
  check test "$BUILD_RC" = 0
  check_keep
  check_no_build A
  check test "$(remote_results edit kept)" = 'kept T.B'
  materialized edit > "$CASE/edit.fetched"
  for ext in olean usage resolved; do check grep -Fqx "lib/lean/T/B.$ext" "$CASE/edit.fetched"; done
  check held_only "$PWD" T.B olean usage resolved
  check no_match_pat '^T\.(A|B)!?$' <(module_runs edit)
  # `compare_fresh` fetches every held output of both trees before it compares them.
  LAKE_REMOTE_EXEC=grpc://fake:1 compare_fresh T.A
}

run_stamp_row c-lazy-chain lazy_chain
finish_rows
