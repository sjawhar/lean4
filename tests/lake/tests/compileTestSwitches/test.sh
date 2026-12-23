#!/usr/bin/env bash
# A switch that reaches a keyed compile is in its key (LINUX-2693, round 1 blocking finding 1). The usage recorders'
# test-only switches (`usageTestEnv`: `LEAN_USAGE_HEAP_RESERVE_TEST`, `LEAN_USAGE_HEAP_SHARED_FALLBACK_TEST`,
# `LEAN_USAGE_HEAP_COMPILE_HEAP_TEST`, `LEAN_USAGE_SEALED_DROP_TEST`) go to every compile and can change what it writes
# (the seal's drops readers from the record). Rows, each with the usage cutoff off and on:
#   set-then-unset  T.A builds with `LEAN_USAGE_SEALED_DROP_TEST` set, then with it unset: the second build must compile
#                   T.A again (else GAP: outputs built under the switch are kept under a key that does not hold it)
#   same            the same value twice: the second build compiles nothing (else COST: the switch's key is unstable)
source ../common.sh
./clean.sh
mkdir work
results=()
tree() {
  mkdir -p "$1/T"
  printf 'name = "t"\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  printf 'def a : Nat := 1\n' > "$1/T/A.lean"
}
for mode in plain cutoff; do
  if [ $mode = plain ]; then export LAKE_USAGE_CUTOFF=0; else export LAKE_USAGE_CUTOFF=1; fi
  d=work/$mode; tree $d
  (cd $d && LEAN_USAGE_SEALED_DROP_TEST=lakeTestNoSuchReader "$LAKE" build T.A) > work/$mode-1.log 2>&1
  cat work/$mode-1.log
  (cd $d && LEAN_USAGE_SEALED_DROP_TEST=lakeTestNoSuchReader "$LAKE" build T.A) > work/$mode-2.log 2>&1
  cat work/$mode-2.log
  if grep -q "Built T.A" work/$mode-2.log; then results+=("same-$mode: COST (the same switch rebuilt T.A)")
  else results+=("same-$mode: NO GAP"); fi
  (cd $d && env -u LEAN_USAGE_SEALED_DROP_TEST "$LAKE" build T.A) > work/$mode-3.log 2>&1
  cat work/$mode-3.log
  if grep -q "Built T.A" work/$mode-3.log; then results+=("set-then-unset-$mode: NO GAP")
  else results+=("set-then-unset-$mode: GAP (T.A kept after the switch was unset)"); fi
done
echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do case "$r" in *"NO GAP") ;; *) ok=0 ;; esac; done
[ "$ok" = 1 ]
