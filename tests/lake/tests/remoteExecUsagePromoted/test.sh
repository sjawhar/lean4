#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/promotion.sh
outage=$(mktemp -d /tmp/lake-promoted.XXXXXX)

export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
inventory=(T.A:leaf T.I:plain T.W:plain T.M:plain)
tree="$W/remote"
before="$W/before"
make_promotion "$tree"
mkdir "$before"
touch "$outage/down"
promote_watcher "$tree" "$before" "$outage" "$W/promote.requests" &
FAKE_DOWN_FILE="$outage/down" LAKE_REMOTE_EXEC_FALLBACK=local \
  LAKE_TEST_HOLD_AFTER="lake-test-hold-promote=$outage/promote" remote_build promote "$tree" T.M:elabArts
check_record_requests promote "$tree" "${inventory[@]}"
test_cmd_eq $'executed T.M\nlocal T.A\nlocal T.I\nlocal T.W' remote_results promote
test_cmd_eq $'T.A\nT.I\nT.W\nT.M' run_targets promote
test_cmd "$PYTHON" "$RECORD_CHECK" promotion-inputs "$W/promote.requests" "$tree" "$before"

# I's local compile bound another input hash; the promotion's records and store entry bind the retraced one.
test_exp "$(dep_hash "$before/I.trace")" != "$(dep_hash "$tree/$OUT/I.trace")"
check_record_tree promote "$tree" "$LAKE_CACHE_DIR" promotion promote "${inventory[@]}"

# A build on the service from the start, with no outage, writes the same records as the promotion did.
make_promotion "$W/reference"
LAKE_CACHE_DIR="$W/reference-cache" FAKE_CAS="$W/reference-cas" remote_build reference "$W/reference" T.M:elabArts
FAKE_CAS="$W/reference-cas" check_record_tree reference "$W/reference" "$W/reference-cache" store reference \
  "${inventory[@]}"
compare_record_trees promote "$tree" reference "$W/reference" "${inventory[@]}"

# B was compiled on the service. During an outage A compiles here. In the `changed` arm A's `a` becomes an elaborator
# that gives 1 in a local compile and 2 on the service: here it gives 1, the answer of B's question about `a` holds,
# and B is kept from the local usage store; in `unchanged` B's questions hold too. Recover only after that, promote
# B with A, and check B against the A that M would get: in `changed` the service's A exports 2, B's promotion (its own
# action, run against that A) fails, and the build fails, so no B stands against it.
write_recovery_a() {
  if [ "$1" = unchanged ]; then
    write_a "$2" "$3"
    return
  fi
  cat > "$2/T/A.lean" <<'LEAN'
import Lean
/-! This import can export a different constant after promotion: 1 in a local compile, 2 in a service compile, by
the keyed `LAKE_TEST_PROMOTION_SIDE` (see the top of the test). -/
elab "valueAfterRecovery" : term => do
  let localBuild := (← IO.getEnv "LAKE_TEST_PROMOTION_SIDE") != some "service"
  return Lean.mkNatLit (if localBuild then 1 else 2)
LEAN
  printf 'def a : Nat := %s\n' "$3" >> "$2/T/A.lean"
}

check_recovery_keep() (
  local arm=$1 tree="$W/recovery-$1" value=1 expected_a=1
  export LAKE_CACHE_DIR="$tree/cache" FAKE_CAS="$tree/cas"
  mkdir -p "$tree/T"
  cat > "$tree/lakefile.lean" <<'LEAN'
import Lake
import Lake.Build.RemoteExec
open Lake DSL

/-! Fetch the importer only after Lake's re-probe has accepted the service. -/
package recovery
lean_lib T

target afterRecovery : Unit := do
  let some b ← findModule? `T.B | error "no T.B"
  let some m ← findModule? `T.M | error "no T.M"
  discard (← b.elabArts.fetch).await
  let some down ← IO.getEnv "FAKE_DOWN_FILE" | error "no FAKE_DOWN_FILE"
  IO.FS.removeFile down
  for _ in [0:1200] do
    if (← remoteDecision?) matches some .active then
      return (← m.elabArts.fetch).map (fun _ => ())
    IO.sleep 100
  error "the service did not come back"
LEAN
  write_recovery_a "$arm" "$tree" 1
  cat > "$tree/T/B.lean" <<'LEAN'
import T.A
/-! This proof is valid only while A exports `a = 1`. -/
theorem b : a = 1 := rfl
LEAN
  remote_build "$arm-seed" "$tree" T.B:elabArts
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results "$arm-seed"

  if [ "$arm" = changed ]; then
    value=valueAfterRecovery
    expected_a=2
  fi
  write_recovery_a "$arm" "$tree" "$value"
  unused_edit "$tree"
  cat > "$tree/T/M.lean" <<LEAN
import T.B
/-! Check the promoted constant, then use B's proof with the same imports. -/
example : a = $expected_a := rfl
example : a = 1 := b
LEAN
  export FAKE_DOWN_FILE="$outage/$(basename "$tree")-down" LAKE_REMOTE_EXEC_FALLBACK=local
  touch "$FAKE_DOWN_FILE"
  if [ "$arm" = changed ]; then
    test_cmd_fails remote_build "$arm" "$tree" afterRecovery
    test_cmd_eq $'T.A\nT.B' run_targets "$arm"
    test_cmd_eq $'error T.M\nkept T.B\nlocal T.A' remote_results "$arm"
    match_text "promoting T.B: the build service's run exited with code 1" "$W/$arm.out"
    test_cmd usage_kept "$(decisions "$arm")" T.B
    cat > "$tree/Check.lean" <<'LEAN'
import T.A
/-! The import really changed; B's old proof could not have been kept against this output. -/
example : a = 2 := rfl
LEAN
    test_cmd "$LAKE" -d "$tree" env lean "$tree/Check.lean"
  else
    remote_build "$arm" "$tree" afterRecovery
    test_cmd_eq $'T.A\nT.B\nT.M' run_targets "$arm"
    test_cmd_eq $'executed T.M\nkept T.B\nlocal T.A' remote_results "$arm"
    test_cmd usage_kept "$(decisions "$arm")" T.B
  fi
)

check_recovery_keep changed
check_recovery_keep unchanged
rm -rf "$outage"
