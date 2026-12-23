#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
source ../remoteCache/lib.sh
source "$HERE/../remoteExec/restore.sh"

# A service-mode restore from the shared Lake cache takes the mapping that it downloaded and checked, also when another
# Lake process writes the local mapping of the same input first. The local cache keeps the first writer's mapping
# (`Cache.writeOutputs` with `overwrite := false`), and none of the restore's checks read that mapping's outputs. Here
# the first writer is a compile of A on the build service, whose machine gives A other bytes than this one, and B holds
# only with the shared cache's A. With the usage cutoff off and on.

# A's compile writes 1 on this machine and 2 on the service. It tells them apart by `LAKE_TEST_PROMOTION_SIDE`, which
# `LAKE_LEAN_ENV` names, so its value (`local`) is in A's key and A keeps its key; the fake service runs every action
# with `service` in its place (`FAKE_ACTION_ENV`), as `../remoteExec/promotion.sh` does. So a compile here and one on
# the service of one input write other bytes.
export LAKE_LEAN_ENV=LAKE_TEST_PROMOTION_SIDE LAKE_TEST_PROMOTION_SIDE=local
export FAKE_ACTION_ENV=LAKE_TEST_PROMOTION_SIDE=service
make_race() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<'LEAN'
import Lean
/-! A dependency whose compile writes a value that the machine it runs on chooses. -/
elab "raceValue" : term => do
  let localBuild := (← IO.getEnv "LAKE_TEST_PROMOTION_SIDE") != some "service"
  return Lean.mkNatLit (if localBuild then 1 else 2)
def a : Nat := raceValue
LEAN
  printf 'import T.A\n/-! It holds only for the value of `a` that the shared cache holds. -/\nexample : a = 1 := rfl\n' \
    > "$1/T/B.lean"
}

# A `curl` for the restore: in the run that downloads the shared cache's mapping of input RACE_HASH, it first moves
# RACE_STASH to RACE_DEST, that input's local mapping, as a writer that comes first does, and logs `installed` (after
# `present` if RACE_DEST already existed). The move ends before the download starts, so before the restore writes the
# downloaded mapping: the order does not depend on timing.
REAL_CURL=$(type -P curl)
cat > "$W/race-curl.sh" <<'EOF'
#!/usr/bin/env bash
prev=
for arg in "$@"; do
  if [ "$prev" = --config ] && [ -e "$RACE_STASH" ] && grep -qF "/in/$RACE_HASH.json\"" "$arg"; then
    if [ -e "$RACE_DEST" ]; then echo present >> "$RACE_LOG"; fi
    mkdir -p "$(dirname "$RACE_DEST")"
    mv "$RACE_STASH" "$RACE_DEST"
    echo installed >> "$RACE_LOG"
  fi
  prev=$arg
done
exec "$REAL_CURL" "$@"
EOF
chmod +x "$W/race-curl.sh"

for cutoff in ${RESTORE_CUTOFFS:-0 1}; do
  export LAKE_USAGE_CUTOFF=$cutoff
  s=c$cutoff
  echo "# usage cutoff $cutoff"

  # The plain route compiles A here and pushes it with the value 1.
  make_race "$W/push-$s"
  push_build "push-$s" "$W/push-$s" T.A
  test_exp -f "$(mapping_of "$W/push-$s" T.A)"
  hash=$(dep_hash "$W/push-$s/$OUT/A.trace")

  # A compile of the same input on the service, with a Lake cache and a store of its own, writes the value 2 and maps
  # the input to its outputs in that cache.
  make_race "$W/first-$s"
  LAKE_CACHE_DIR="$W/first-$s.cache" FAKE_CAS="$W/first-$s.cas" remote_build "first-$s" "$W/first-$s" T.A
  test_cmd_eq "$hash" dep_hash "$W/first-$s/$OUT/A.trace"
  test_cmd_fails cmp -s "$W/push-$s/$OUT/A.olean" "$W/first-$s/$OUT/A.olean"
  first=$(find "$W/first-$s.cache/outputs" -name "$hash.json")
  test_exp -f "$first"

  # The restore's Lake cache holds the service compile's outputs, and that compile's mapping takes its name when the
  # restore, which found no local mapping, downloads the shared cache's mapping.
  mkdir -p "$W/race-$s.cache"
  cp -R "$W/first-$s.cache/artifacts" "$W/race-$s.cache/"
  cp "$first" "$W/race-$s.stash"
  make_race "$W/race-$s"
  CURL="$W/race-curl.sh" REAL_CURL="$REAL_CURL" RACE_HASH="$hash" RACE_STASH="$W/race-$s.stash" \
    RACE_DEST="$W/race-$s.cache/${first#"$W/first-$s.cache/"}" RACE_LOG="$W/race-$s.log" \
    restore_build "race-$s" "race-$s" "$W/race-$s" T.B
  test_cmd_eq installed cat "$W/race-$s.log"

  # A is restored with the shared cache's bytes: the service gets no request for A, and B's request takes the restored
  # files by path.
  line_result "race-$s" T.A bucket
  test_cmd_eq T.B run_targets "race-$s"
  restore_check untouched "$W/race-$s.requests" "$W/race-$s" T.A
  restore_check by-path "$W/race-$s.requests" T.B "$W/race-$s" "$W/push-$s" T.A
  restore_check mark "$W/race-$s/$OUT/A.trace"
  test_cmd diff <("$PYTHON" "$RESTORE_CHECK" outputs "$W/push-$s" T.A) \
    <("$PYTHON" "$RESTORE_CHECK" outputs "$W/race-$s" T.A)
done
