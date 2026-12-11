#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
source ../remoteCache/lib.sh
source "$HERE/../remoteExec/restore.sh"
use_base_lake
# This test runs under the tested Lake's `lake env`, whose LD_LIBRARY_PATH names this toolchain's Lake libraries, which
# the dynamic loader takes before the base Lake's own (its RUNPATH): run the base Lake with its libraries first.
if [ -n "$BASE_LAKE" ]; then
  base_root=$(cd "$(dirname "$BASE_LAKE")/.." && pwd)
  cat > "$W/base-lake" <<EOF
#!/usr/bin/env bash
export LD_LIBRARY_PATH="$base_root/lib:$base_root/lib/lean\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$BASE_LAKE" "\$@"
EOF
  chmod +x "$W/base-lake"
  BASE_LAKE="$W/base-lake"
fi

# In service mode with LAKE_REMOTE_CACHE set, Lake restores a module that the shared Lake cache holds, with the plain
# route's checks, before it asks the build service, and sends the restored files by path to the actions that take
# them. Every case runs with the usage cutoff off and on.

# Module A of the make_promotion fixture (remoteExecUsagePromoted): its value is 1 when the client's environment has
# FAKE_DOWN_FILE and 2 otherwise, so its compile on the service writes other bytes than one on this machine. B holds
# only with the value 1.
make_env_dependent() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<'LEAN'
import Lean
/-! A dependency with intentionally different local and service outputs. -/
elab "promotionValue" : term => do
  let localBuild ← IO.getEnv "FAKE_DOWN_FILE"
  return Lean.mkNatLit (if localBuild.isSome then 1 else 2)
def a : Nat := promotionValue
LEAN
  printf 'import T.A\n/-! It holds only for the value of `a` that a build on this machine gives. -/\nexample : a = 1 := rfl\n' \
    > "$1/T/B.lean"
}

for cutoff in ${RESTORE_CUTOFFS:-0 1}; do
  export LAKE_USAGE_CUTOFF=$cutoff
  s=c$cutoff
  echo "# usage cutoff $cutoff"

  # (1) The plain route pushes A. From a fresh tree, a service-mode build of B, which imports A and which the cache
  # does not hold, restores A with the result `bucket`; the service gets no request for A, and B's request takes the
  # restored files by path.
  make_chain "$W/push-$s"
  push_build "push-$s" "$W/push-$s" T.A
  test_exp -f "$(mapping_of "$W/push-$s" T.A)"
  make_chain "$W/restore-$s"
  restore_build "restore-$s" "restore-$s" "$W/restore-$s" T.B
  line_result "restore-$s" T.A bucket
  test_cmd_eq T.B run_targets "restore-$s"
  restore_check untouched "$W/restore-$s.requests" "$W/restore-$s" T.A
  restore_check by-path "$W/restore-$s.requests" T.B "$W/restore-$s" "$W/push-$s" T.A
  restore_check mark "$W/restore-$s/$OUT/A.trace"
  "$PYTHON" "$RESTORE_CHECK" outputs "$W/restore-$s" T.A T.B > "$W/restore-$s.outputs"
  "$PYTHON" "$RESTORE_CHECK" messages "$W/restore-$s.out" > "$W/restore-$s.messages"
  match_text B-eval-marker "$W/restore-$s.messages"

  # (2) The same tree builds again: A replays, with no request. Then B changes, and its request takes the replayed A
  # by path.
  restore_build "again-$s" "restore-$s" "$W/restore-$s" T.B
  hello_only "again-$s"
  line_result "again-$s" T.A local-cache
  restore_check mark "$W/restore-$s/$OUT/A.trace"
  printf '\ndef unusedB : Nat := 0\n' >> "$W/restore-$s/T/B.lean"
  restore_build "edited-$s" "restore-$s" "$W/restore-$s" T.B
  test_cmd_eq T.B run_targets "edited-$s"
  restore_check untouched "$W/edited-$s.requests" "$W/restore-$s" T.A
  restore_check by-path "$W/edited-$s.requests" T.B "$W/restore-$s" "$W/push-$s" T.A

  # (3) An entry that fails one of the plain route's checks restores nothing, and A goes to the service: another
  # source hash, a downloaded file with another SHA-256, another input hash, another module name.
  mapping=$(mapping_of "$W/push-$s" T.A)
  test_exp -f "$mapping"
  cp "$mapping" "$W/mapping-$s.json"
  for field in srcHash sha256 inputHash target; do
    label="bad-$field-$s"
    restore_check corrupt "$mapping" "$field"
    make_chain "$W/$label"
    restore_build "$label" "$label" "$W/$label" T.B
    test_cmd_eq $'T.A\nT.B' run_targets "$label"
    line_result "$label" T.A executed
    cp "$W/mapping-$s.json" "$mapping"
  done

  # With the cutoff on, another worktree sharing the local cache must not let an unmarked local mapping hide the
  # checked shared-cache entry. Its own next build replays the marked trace, without even reading the shared cache.
  if [ "$cutoff" = 1 ]; then
    tree="$W/shared-local-$s"
    make_chain "$tree"
    printf '\ndef secondWorktree : Nat := 0\n' >> "$tree/T/B.lean"
    restore_build "shared-local-$s" "restore-$s" "$tree" T.B
    line_result "shared-local-$s" T.A bucket
    test_cmd_eq T.B run_targets "shared-local-$s"
    restore_check untouched "$W/shared-local-$s.requests" "$tree" T.A
    restore_check mark "$tree/$OUT/A.trace"
    mappings_before=$(count_path /in/ "$SERVER_LOG")
    artifacts_before=$(count_path /a/ "$SERVER_LOG")
    restore_build "shared-again-$s" "restore-$s" "$tree" T.B
    hello_only "shared-again-$s"
    line_result "shared-again-$s" T.A local-cache
    restore_check mark "$tree/$OUT/A.trace"
    test_exp "$(count_path /in/ "$SERVER_LOG")" = "$mappings_before"
    test_exp "$(count_path /a/ "$SERVER_LOG")" = "$artifacts_before"
  fi

  # (4) Without LAKE_REMOTE_CACHE, the requests and results are those of the base Lake.
  make_chain "$W/unset-$s"
  LAKE_CACHE_DIR="$W/unset-$s.cache" FAKE_CAS="$W/unset-$s.cas" remote_build "unset-$s" "$W/unset-$s" T.B
  test_cmd_eq $'T.A\nT.B' run_targets "unset-$s"
  if [ -n "$BASE_LAKE" ]; then
    make_chain "$W/unset-base-$s"
    LAKE="$BASE_LAKE" LAKE_CACHE_DIR="$W/unset-base-$s.cache" FAKE_CAS="$W/unset-base-$s.cas" \
      remote_build "unset-base-$s" "$W/unset-base-$s" T.B
    # The base Lake has #24's usage cutoff in service mode, which an older Lake's summary lacks
    match_text "lake: usage cutoff: $([ "$cutoff" = 1 ] && echo on || echo off)" "$W/unset-base-$s.out"
    test_cmd diff <(fake_methods "unset-base-$s" | sort) <(fake_methods "unset-$s" | sort)
    test_cmd diff <(sort "$W/unset-base-$s.requests.actions") <(sort "$W/unset-$s.requests.actions")
    test_cmd diff <(remote_results "unset-base-$s") <(remote_results "unset-$s")
    test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/unset-$s.jsonl" --modules T.A,T.B --unique \
      --same-as "$W/unset-base-$s.jsonl:kind,target,result,action,outputs,exitCode,code"
  fi

  # (5) The restore changes no output, verdict or message: A and B are the same as with the plain route and as with
  # the base Lake in service mode, each from its own tree and caches.
  make_chain "$W/plain-$s"
  LAKE_CACHE_DIR="$W/plain-$s.cache" build_at "plain-$s" "$W/plain-$s" T.B
  test_cmd diff "$W/restore-$s.outputs" <("$PYTHON" "$RESTORE_CHECK" outputs "$W/plain-$s" T.A T.B)
  test_cmd diff "$W/restore-$s.messages" <("$PYTHON" "$RESTORE_CHECK" messages "$W/plain-$s.out")
  if [ -n "$BASE_LAKE" ]; then
    make_chain "$W/base-$s"
    LAKE="$BASE_LAKE" restore_build "base-$s" "base-$s" "$W/base-$s" T.B
    test_cmd_eq $'T.A\nT.B' run_targets "base-$s"
    test_cmd diff "$W/restore-$s.outputs" <("$PYTHON" "$RESTORE_CHECK" outputs "$W/base-$s" T.A T.B)
    test_cmd diff "$W/restore-$s.messages" <("$PYTHON" "$RESTORE_CHECK" messages "$W/base-$s.out")
  fi

  # (7) A whose compile reads the client's environment: the plain route pushes A with the value 1. The restore and the
  # plain route build B with the cache's A, and the service gets no request for A; the base Lake compiles A on the
  # service, with the value 2, and B fails.
  make_env_dependent "$W/env-push-$s"
  FAKE_DOWN_FILE="$W/no-outage" push_build "env-push-$s" "$W/env-push-$s" T.A
  test_exp -f "$(mapping_of "$W/env-push-$s" T.A)"
  make_env_dependent "$W/env-$s"
  restore_build "env-$s" "env-$s" "$W/env-$s" T.B
  test_cmd_eq T.B run_targets "env-$s"
  line_result "env-$s" T.A bucket
  restore_check untouched "$W/env-$s.requests" "$W/env-$s" T.A
  make_env_dependent "$W/env-plain-$s"
  LAKE_CACHE_DIR="$W/env-plain-$s.cache" LAKE_REMOTE_CACHE=ok build_at "env-plain-$s" "$W/env-plain-$s" T.B
  if [ -n "$BASE_LAKE" ]; then
    make_env_dependent "$W/env-base-$s"
    status=0
    LAKE="$BASE_LAKE" restore_build "env-base-$s" "env-base-$s" "$W/env-base-$s" T.B || status=$?
    test_exp "$status" = 1
    test_cmd_eq $'T.A\nT.B' run_targets "env-base-$s"
    test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/env-base-$s.jsonl" \
      --expect 'T.A:kind=lean,result=executed,exitCode=0' --expect 'T.B:kind=lean,result=executed,exitCode=1'
  fi
done
