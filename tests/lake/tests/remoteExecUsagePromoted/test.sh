#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# A and I finish locally. W brings the service back during its own local compile,
# so M's service request has to promote A, I and W instead of reusing their local files.
# A compile gets none of Lake's environment (only `LEAN_PATH` and the variables `LAKE_LEAN_ENV` names, which the service's
# compile would get too), so the modules hold the paths of the outage file, the snapshot and the fake's log:
# A's value is 1 while the outage file exists (its local compile) and 2 once W removed it (the service's compile). The
# outage files are under /tmp, which a compile's read record leaves out (`Lake.ModuleReads`): a check of one is a signal
# from the test, not an input of the module, as the environment variable was
outage=$(mktemp -d /tmp/lake-promoted.XXXXXX)
make_promotion() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<LEAN
import Lean
/-! A dependency with intentionally different local and service outputs. -/
elab "promotionValue" : term => do
  let localBuild ← System.FilePath.pathExists "$outage/down"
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
  cat > "$1/T/W.lean" <<LEAN
import T.I
/-! Finish the outage only after \`I\` has compiled locally, then wait for a successful probe. -/
#eval show IO Unit from do
  let down : System.FilePath := "$outage/down"
  if !(← down.pathExists) then return
  -- the package's directory, where the compile runs: the same source in every tree
  let tree := "."
  let snapshot := "$W/before"
  let log : System.FilePath := "$W/promote.requests"
  for (src, dst) in [("A.olean", "T.A.olean"), ("I.olean", "T.I.olean"),
                     ("I.trace", "I.trace"), ("I.usepack", "I.usepack")] do
    let bytes ← IO.FS.readBinFile (System.FilePath.mk tree / ".lake/build/lib/lean/T" / src)
    IO.FS.writeBinFile (System.FilePath.mk snapshot / dst) bytes
  IO.FS.removeFile down
  for _ in [0:1200] do
    if ((← IO.FS.readFile log).splitOn "\"reachable\": true").length > 1 then
      -- Let Lake process the hello answer before the importer starts.
      IO.sleep 2000
      return
    IO.sleep 100
  throw (IO.userError "the service did not come back")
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
touch "$outage/down"
PROMOTION_TREE="$tree" PROMOTION_SNAPSHOT="$before" FAKE_DOWN_FILE="$outage/down" LAKE_REMOTE_EXEC_FALLBACK=local \
  remote_build promote "$tree" T.M:elabArts
check_record_requests promote "$tree" on "${inventory[@]}"
test_cmd_eq $'executed T.M\nlocal T.A\nlocal T.I\nlocal T.W' remote_results promote
test_cmd_eq $'T.A\nT.I\nT.W\nT.M' run_targets promote
test_cmd "$PYTHON" "$RECORD_CHECK" promotion-inputs "$W/promote.requests" "$tree" "$before"

# I's old key bound a different input hash; the final key must bind the retraced hash.
usepack_part "$before/I.usepack" k > "$before/I.key"
test_exp "$(dep_hash "$before/I.trace")" = "$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["input"])' "$before/I.key")"
test_exp "$(dep_hash "$before/I.trace")" != "$(dep_hash "$tree/$OUT/I.trace")"
check_record_tree promote "$tree" "$LAKE_CACHE_DIR" promotion promote "${inventory[@]}"

# Without the outage variable a local compile reads the same values as the service did.
make_promotion "$W/reference"
LAKE_CACHE_DIR="$W/reference-cache" build_at reference "$W/reference" T.M:elabArts
check_record_tree reference "$W/reference" "$W/reference-cache" index - "${inventory[@]}"
compare_record_trees promote "$tree" reference "$W/reference" "${inventory[@]}"

# B was compiled on the service, then compiled here against A's rebuilt output: during the outage B's records, which
# stay with the service (`doc/dev/usepack.md`), cannot be fetched, so the cutoff cannot keep B. Recover only after that
# compile, promote B with A, and check B against the A that M would get.
write_recovery_a() {
  if [ "$1" = unchanged ]; then
    write_a "$2" "$3"
    return
  fi
  # the path of the arm's outage file (`check_recovery_keep`), which a compile reads instead of Lake's environment
  cat > "$2/T/A.lean" <<LEAN
import Lean
/-! This import can export a different constant after promotion. -/
elab "valueAfterRecovery" : term => do
  let localBuild ← System.FilePath.pathExists "$outage/$(basename "$2")-down"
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
    test_cmd_eq $'error T.M\nlocal T.A\nlocal T.B' remote_results "$arm"
    match_text "promoting T.B: the build service's run exited with code 1" "$W/$arm.out"
    cat > "$tree/Check.lean" <<'LEAN'
import T.A
/-! The import really changed; B's old proof could not have been kept against this output. -/
example : a = 2 := rfl
LEAN
    test_cmd "$LAKE" -d "$tree" env lean "$tree/Check.lean"
  else
    remote_build "$arm" "$tree" afterRecovery
    test_cmd_eq $'T.A\nT.B\nT.M' run_targets "$arm"
    test_cmd_eq $'executed T.M\nlocal T.A\nlocal T.B' remote_results "$arm"
  fi
)

check_recovery_keep changed
check_recovery_keep unchanged
rm -rf "$outage"
