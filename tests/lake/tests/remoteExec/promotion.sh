# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A and I finish locally. W brings the service back during its own local compile (the test holds it from outside),
# so M's service request has to promote A, I and W instead of reusing their local files.
# A's value is 1 when it compiles locally and 2 on the service. It tells them apart by `LAKE_TEST_PROMOTION_SIDE`, a
# variable `LAKE_LEAN_ENV` names, so its value (`local`) is in the key and A keeps its key; the fake service runs every
# action with `service` in its place (`FAKE_ACTION_ENV`), as a service whose outputs differ from a local compile's
# under the same key. A read of anything the key does not hold (the working directory, or probing the outage file)
# would leave A with no key (LINUX-2693). The outage's down file is the fake's signal, not A's input.
export LAKE_LEAN_ENV=LAKE_TEST_PROMOTION_SIDE LAKE_TEST_PROMOTION_SIDE=local
export FAKE_ACTION_ENV=LAKE_TEST_PROMOTION_SIDE=service
make_promotion() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<LEAN
import Lean
/-! A dependency with intentionally different local and service outputs: 1 when it compiles locally, 2 on the
service (see \`promotion.sh\`). -/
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
  # W's compile finishes the outage from outside it: the runtime holds it at a probe under the toolchain (keyed) while
  # `promote_watcher` snapshots I's outputs, removes the down file and waits for a successful probe (LINUX-2693: a
  # compile that wrote the snapshot or removed the down file itself would have no key)
  cat > "$1/T/W.lean" <<'LEAN'
import T.I
/-! Finish the outage only after `I` has compiled locally, then wait for a successful probe: the test holds it. -/
#eval show IO Unit from do discard ((← IO.appPath).withFileName "lake-test-hold-promote").pathExists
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

# promote_watcher TREE BEFORE OUTAGE REQUESTS [LINK]: run in the background beside a build of TREE (`make_promotion`)
# that has `LAKE_TEST_HOLD_AFTER=lake-test-hold-promote=OUTAGE/promote` and `FAKE_DOWN_FILE=OUTAGE/down`. Once W's
# compile holds (`OUTAGE/promote.waiting`), it hard-links A's `.olean` to LINK if given (so a promotion that wrote the
# file in place would show in LINK), copies A's and I's outputs and I's trace into BEFORE, removes the down file, waits
# until the fake answered a `hello` as reachable in the log REQUESTS and 2 s more (so that Lake processes it before the
# importer starts), then releases W. Gives up after 150 s without W holding.
promote_watcher() {
  local tree=$1 before=$2 outage=$3 requests=$4 link=${5:-} out pair
  out="$tree/.lake/build/lib/lean/T"
  for _ in $(seq 1 3000); do
    if [ -e "$outage/promote.waiting" ]; then
      [ -z "$link" ] || ln "$out/A.olean" "$link"
      for pair in "A.olean T.A.olean" "I.olean T.I.olean" "I.trace I.trace"; do
        set -- $pair
        cp "$out/$1" "$before/$2"
      done
      rm -f "$outage/down"
      for _ in $(seq 1 1200); do grep -q '"reachable": true' "$requests" 2>/dev/null && break; sleep 0.1; done
      sleep 2
      touch "$outage/promote"
      return 0
    fi
    sleep 0.05
  done
  echo "promote_watcher: W's compile never held"
  return 1
}
