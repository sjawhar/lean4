#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# An ordinary build writes A, I and W. A later native request for M must promote their outputs before using them.
# A's value is 1 when it compiles locally and 2 on the service. It tells them apart by `LAKE_TEST_PROMOTION_SIDE`, a
# variable `LAKE_LEAN_ENV` names, so its value (`local`) is in the key and A keeps its key; the fake service runs every
# action with `service` in its place (`FAKE_ACTION_ENV`), so the native compile produces different bytes.
# Reading a value outside the action's inputs would leave A without a known read record.
export LAKE_LEAN_ENV=LAKE_TEST_PROMOTION_SIDE LAKE_TEST_PROMOTION_SIDE=local
export FAKE_ACTION_ENV=LAKE_TEST_PROMOTION_SIDE=service
make_promotion() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<LEAN
import Lean
/-! A dependency with intentionally different local and service outputs: 1 when it compiles locally, 2 on the
service (see the top of the test). -/
elab "promotionValue" : term => do
  let localBuild := (← IO.getEnv "LAKE_TEST_PROMOTION_SIDE") != some "service"
  return Lean.mkNatLit (if localBuild then 1 else 2)
def a : Nat := promotionValue
LEAN
  cat > "$1/T/I.lean" <<'LEAN'
import T.A
/-! Its input and its output change when `A` is promoted. -/
elab "reduceA" : term => do
  let value ← Lean.Meta.whnf (Lean.mkConst ``a)
  return value
def i : Nat := reduceA
LEAN
  cat > "$1/T/W.lean" <<'LEAN'
import T.I
/-! A transitive dependency whose ordinary output must be replaced. -/
def w : Nat := i
LEAN
  cat > "$1/T/M.lean" <<'LEAN'
import T.I
import T.W
/-! The service must compile the importer against the promoted value of `i`. -/
example : i = 2 := rfl
def m : Nat := i + w
LEAN
}

export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
inventory=(T.A:leaf T.I:plain T.W:plain T.M:plain)
tree="$W/remote"
before="$W/before"
make_promotion "$tree"
mkdir "$before"
build_at promote-local "$tree" -v T.W:elabArts
for mod in A I W; do match_text "Built T.$mod" "$W/promote-local.out"; done
cp "$tree/$OUT/A.olean" "$before/T.A.olean"
cp "$tree/$OUT/I.olean" "$before/T.I.olean"
cp "$tree/$OUT/I.trace" "$before/I.trace"
remote_build promote "$tree" -v T.M:elabArts
check_record_requests promote "$tree" "${inventory[@]}"
test_cmd_eq $'executed T.M' remote_results promote executed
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

# B was compiled on the service. In a local build after editing A, the changed arm recompiles B and the unchanged
# arm keeps it. A later native build of M must bind B to A's promoted output. In the changed arm the service's
# A exports another value, so B's promotion fails and M receives no valid proof.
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
  make_pkg "$tree" recovery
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
  build_at "$arm-local" "$tree" -v T.B:elabArts
  if [ "$arm" = changed ]; then
    test_cmd usage_compiled "$(decisions "$arm-local")" T.B question 'const a '
    test_cmd_fails remote_build "$arm" "$tree" T.M:elabArts
    test_cmd_eq $'T.A\nT.B' run_targets "$arm"
    test_cmd_eq $'error T.M' remote_results "$arm" error
    match_text "promoting T.B: the build service's run exited with code 1" "$W/$arm.out"
    cat > "$tree/Check.lean" <<'LEAN'
import T.A
/-! The import really changed; B's old proof could not have been kept against this output. -/
example : a = 2 := rfl
LEAN
    test_cmd "$LAKE" -d "$tree" env lean "$tree/Check.lean"
  else
    test_cmd usage_kept "$(decisions "$arm-local")" T.B
    remote_build "$arm" "$tree" T.M:elabArts
    test_cmd_eq $'T.A\nT.B\nT.M' run_targets "$arm"
    test_cmd_eq $'executed T.M' remote_results "$arm" executed
  fi
)

check_recovery_keep changed
check_recovery_keep unchanged
