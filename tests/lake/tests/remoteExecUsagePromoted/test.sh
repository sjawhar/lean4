#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# A and I finish locally. W brings the service back during its own local compile (the test holds it from outside),
# so M's service request has to promote A, I and W instead of reusing their local files.
# A's value is 1 when it compiles locally and 2 on the service. It tells them apart by `LAKE_TEST_PROMOTION_SIDE`, a
# variable `LAKE_LEAN_ENV` names, so its value (`local`) is in the key and A keeps its key; the fake service runs every
# action with `service` in its place (`FAKE_ACTION_ENV`), as a service whose outputs differ from a local compile's
# under the same key. A read of anything the key does not hold (the working directory, or probing the outage file)
# would leave A with no key (LINUX-2693). The outage's down file is the fake's signal, not A's input.
export LAKE_LEAN_ENV=LAKE_TEST_PROMOTION_SIDE LAKE_TEST_PROMOTION_SIDE=local
export FAKE_ACTION_ENV=LAKE_TEST_PROMOTION_SIDE=service
outage=$(mktemp -d /tmp/lake-promoted.XXXXXX)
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
  # W's compile finishes the outage from outside it: the runtime holds it at a probe under the toolchain (`hold_probe`,
  # keyed on both routes) while `promote_watcher` snapshots I's outputs, removes the down file and waits for a
  # successful probe: a compile that wrote the snapshot or removed the down file itself would have no key
  {
    printf 'import T.I\n/-! Finish the outage only after `I` has compiled locally, then wait for a successful probe: the test holds it. -/\n'
    hold_probe promote
    printf 'def w : Nat := i\n'
  } > "$1/T/W.lean"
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
touch "$outage/down"
# promote_watcher: once W's compile holds, snapshots A's and I's outputs into `before`, removes the down file, waits until
# the fake answered a `hello` as reachable and 2 s more (so that Lake processes it before the importer starts), then
# releases W
( for _ in $(seq 1 3000); do
    if [ -e "$outage/promote.waiting" ]; then
      for pair in "A.olean T.A.olean" "I.olean T.I.olean" "I.trace I.trace"; do
        set -- $pair
        cp "$tree/$OUT/$1" "$before/$2"
      done
      rm -f "$outage/down"
      for _ in $(seq 1 1200); do grep -q '"reachable": true' "$W/promote.requests" 2>/dev/null && break; sleep 0.1; done
      sleep 2
      touch "$outage/promote"
      exit 0
    fi
    sleep 0.05
  done ) &
PROMOTION_TREE="$tree" PROMOTION_SNAPSHOT="$before" FAKE_DOWN_FILE="$outage/down" LAKE_REMOTE_EXEC_FALLBACK=local \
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
