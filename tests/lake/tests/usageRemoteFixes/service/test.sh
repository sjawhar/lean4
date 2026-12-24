#!/usr/bin/env bash
source ../../common.sh
./clean.sh
source ../../remoteExec/usage-cutoff.sh
source ../../remoteExec/usage-keep.sh

# The decision's records on the build service's paths: the store entry of a promotion, the key of a compile that loads
# a module library its request hands, and the fallback with a toolchain that is not admitted. The fake service and the
# helpers are `../../remoteExec`'s; usage-cutoff.sh names them from a suite one level up.
export LAKE_REMOTE_EXEC_CLIENT="$HERE/../../remoteExec/fake_lean_remote.py"
LINES_CHECK="$HERE/../../remoteExec/lines_check.py"

# lean_sent LABEL: the Lean modules whose action the build LABEL ran on the service or found in its action cache
lean_sent() { remote_results "$1" | grep -E '^(cached|executed) ' || true; }

# A promotion's store entry binds the records it materialized. A evaluates to 1 when it compiles here and to 2 on the
# service, by `LAKE_TEST_PROMOTION_SIDE`, which `LAKE_LEAN_ENV` names (so A keeps its key) and which the fake sets to
# `service` for every action. While the service is down, A and I compile here; then M's request promotes them, A first,
# so that I's promotion compiles against A's service outputs and contribution record. Each promotion's entry, and M's,
# must bind the records in the tree: the importers' records name A's promoted contribution record, not the one its
# compile here made.
case_promoted() (
  export LAKE_LEAN_ENV=LAKE_TEST_PROMOTION_SIDE LAKE_TEST_PROMOTION_SIDE=local
  export FAKE_ACTION_ENV=LAKE_TEST_PROMOTION_SIDE=service
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/promoted.cache"
  local tree="$W/promoted" mod
  make_pkg "$tree"
  cat > "$tree/T/A.lean" <<'LEAN'
import Lean
/-! 1 in a compile on this machine, 2 on the service (see the suite). -/
elab "sideValue" : term => do
  let here := (← IO.getEnv "LAKE_TEST_PROMOTION_SIDE") != some "service"
  return Lean.mkNatLit (if here then 1 else 2)
def a : Nat := sideValue
LEAN
  printf 'import T.A\n/-! A plain importer of `A`. -/\ndef i : Nat := a + 1\n' > "$tree/T/I.lean"
  printf 'import T.I\n/-! The module whose request promotes `I` and `A`. -/\ndef m : Nat := i + 1\n' > "$tree/T/M.lean"
  touch "$W/promoted.down"
  FAKE_DOWN_FILE="$W/promoted.down" LAKE_REMOTE_EXEC_FALLBACK=local remote_build promoted-here "$tree" T.I:elabArts
  test_cmd_eq $'local T.A\nlocal T.I' remote_results promoted-here
  cp "$tree/$OUT/A.qcontrib" "$W/promoted-here-A.qcontrib"
  rm "$W/promoted.down"
  remote_build promoted "$tree" -v T.M:elabArts
  test_cmd_eq $'T.A\nT.I\nT.M' eval 'run_targets promoted | sort'
  if cmp -s "$W/promoted-here-A.qcontrib" "$tree/$OUT/A.qcontrib"; then
    echo "UNKNOWN: A's promotion left its contribution record as its compile here wrote it: no importer's record can \
name another one"
    return 1
  fi
  no_match_text 'no store entry' "$W/promoted.out"
  for mod in T.A T.I T.M; do
    test_cmd entry_binds "$LAKE_CACHE_DIR/usage/v1" "$tree" "$mod"
  done
)

# A compile on the service that loads a module library its request hands it (the library of a `precompileModules`
# import, by digest) is keyed by that library: its outputs get a key and a store entry, and the next build sends no
# Lean module to the service again. Loading the library maps no host library, which no key binds: it names only the
# libraries its own code calls. The C compiler runs as the fake runs it, with only `LAKE_REMOTE_EXEC_PATH`, so that
# the module libraries have one set of bytes here and there.
case_precompiled() (
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/precompiled.cache"
  LAKE_REMOTE_EXEC_CC=$(command -v cc)
  export LAKE_REMOTE_EXEC_CC LAKE_REMOTE_EXEC_PATH=/usr/bin:/bin
  if lld=$(command -v ld.lld); then
    LAKE_REMOTE_EXEC_PATH="$(dirname "$lld"):$LAKE_REMOTE_EXEC_PATH"
  fi
  printf '#!/bin/sh\nexec env -i PATH=%q %q "$@"\n' "$LAKE_REMOTE_EXEC_PATH" "$LAKE_REMOTE_EXEC_CC" > "$W/cc"
  chmod +x "$W/cc"
  export LEAN_CC="$W/cc"
  local tree="$W/precompiled" syslib="$LAKE_REMOTE_EXEC_SYSROOT/lib"
  make_pkg "$tree"
  cat >> "$tree/lakefile.toml" <<TOML

[[lean_lib]]
name = "P"
precompileModules = true
weakLinkArgs = ["-L", "$syslib"]

[[lean_lib]]
name = "U"
weakLinkArgs = ["-L", "$syslib"]
TOML
  printf '/-! An ordinary dependency of the precompiled module. -/\ndef u : Nat := 1\n' > "$tree/U.lean"
  printf 'import U\n/-! A module whose library Lake loads while compiling its importer. -/\ndef p : Nat := u + 1\n' \
    > "$tree/P.lean"
  printf 'import P\n/-! An importer of the precompiled module. -/\ndef b : Nat := p + u\n' > "$tree/T/B.lean"
  remote_build precompiled "$tree" T.B:elabArts
  test_cmd_eq $'executed P\nexecuted T.B\nexecuted U' remote_results precompiled
  no_match_text 'which its key does not determine' "$W/precompiled.out"
  test_cmd entry_binds "$LAKE_CACHE_DIR/usage/v1" "$tree" T.B
  remote_build precompiled-again "$tree" T.B:elabArts
  test_cmd_eq '' lean_sent precompiled-again
)

# A toolchain that is not admitted turns off every reuse route, the service's action cache included, so a module that
# needs a compile can only compile on this machine: under the fallback `fail` or `wait` it fails instead (line `error`,
# code `toolchain-unverified`), and under `local` it compiles here. The toolchain is a copy whose `bin/lean` runs the
# real one: its `--githash` is the real one's, so the service verifies it and the session is in use.
case_unadmitted() (
  local sysroot="$W/unadmitted-sysroot" mode tree label
  mkdir -p "$sysroot/bin"
  ln -s "$LAKE_REMOTE_EXEC_SYSROOT/lib" "$sysroot/lib"
  printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$LAKE_REMOTE_EXEC_SYSROOT/bin/lean" > "$sysroot/bin/lean"
  chmod +x "$sysroot/bin/lean"
  for mode in fail wait local; do
    label="unadmitted-$mode" tree="$W/unadmitted-$mode"
    make_pkg "$tree"
    write_a "$tree"
    printf 'import T.A\n/-! An importer of `A`. -/\ndef p : Nat := a + 1\n' > "$tree/T/P.lean"
    if [ "$mode" = local ]; then
      LAKE_OVERRIDE_LEAN=1 LEAN_SYSROOT="$sysroot" LAKE_REMOTE_EXEC_FALLBACK=$mode LAKE_CACHE_DIR="$W/$label.cache" \
        remote_build "$label" "$tree" T.P
      test_cmd "$PYTHON" "$LINES_CHECK" "$W/$label.jsonl" --modules T.A,T.P --expect 'T.A|T.P:result=local'
      test_exp -s "$tree/$OUT/A.olean"
    else
      LAKE_OVERRIDE_LEAN=1 LEAN_SYSROOT="$sysroot" LAKE_REMOTE_EXEC_FALLBACK=$mode LAKE_CACHE_DIR="$W/$label.cache" \
        remote_status 1 "$label" "$tree" T.P
      match_text 'is not admitted' "$W/$label.out"
      test_cmd "$PYTHON" "$LINES_CHECK" "$W/$label.jsonl" --modules T.A,T.P \
        --expect 'T.A:result=error,code=toolchain-unverified' --expect 'T.P:result=import-failed,rest=null'
      test_exp ! -e "$tree/$OUT/A.olean"
    fi
    no_match_text 'did not verify its toolchain' "$W/$label.out"
    test_cmd_eq '' run_targets "$label"
  done
)
# A module whose service route falls back to this machine is decided once: the fallback's local build compiles on the
# decision made before the request (`ModuleLine.compileDecided`), so each module writes one decision record; deciding
# again in the fallback wrote a second.
case_fallback_once() (
  local tree="$W/fallback" mod n
  make_pkg "$tree"
  write_a "$tree"
  printf 'import T.A\n/-! An importer of `A`. -/\ndef p : Nat := a + 1\n' > "$tree/T/P.lean"
  touch "$W/fallback.down"
  FAKE_DOWN_FILE="$W/fallback.down" LAKE_REMOTE_EXEC_FALLBACK=local LAKE_CACHE_DIR="$W/fallback.cache" \
    remote_build fallback "$tree" T.P
  test_cmd_eq $'local T.A\nlocal T.P' remote_results fallback
  for mod in T.A T.P; do
    n=$("$PYTHON" - "$(decisions fallback)" "$mod" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(sum(1 for r in rows if r.get("record") == "decision" and r.get("module") == sys.argv[2]))
PY
)
    echo "decision records of $mod after the fallback: $n"
    test_exp "$n" = 1
  done
)

# The cases named by `USAGE_REMOTE_FIXES_CASES` (separated by commas), else all of them; each runs alone
cases=${USAGE_REMOTE_FIXES_CASES:-case_promoted,case_precompiled,case_unadmitted,case_fallback_once}
for c in ${cases//,/ }; do
  echo "# ${c#case_}"
  "$c"
done
