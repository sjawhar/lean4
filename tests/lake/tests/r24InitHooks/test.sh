#!/usr/bin/env bash
# LINUX-2693: the two exposure paths CallbackSurvey found through imported `initialize` hooks. For each case: a
# control (a fresh cutoff-off build of state 1 must differ from state 0), then state 0 and state 1 with
# LAKE_USAGE_CUTOFF=true. Prints one `CASE-RESULT: <case>: ...` line per case. Exits 1 if any case keeps a stale
# importer, 2 if a control is invalid, 0 otherwise.
source ../common.sh
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
status=0

setup() {
  rm -rf T .lake lake-manifest.json T.lean lakefile.toml ./*.out
  mkdir -p T
  cat > lakefile.toml <<'EOF'
name = "t"
defaultTargets = ["T"]

[[lean_lib]]
name = "T"
EOF
}

# Case dupAttr: A and B are unrelated; each registers a builtin attribute from an `initialize`. State 1 renames B's
# attribute to A's name. A fresh build of C (imports both) fails at import; a kept C is stale.
dup_attr() {
  printf 'import Lean\nopen Lean in\ninitialize registerBuiltinAttribute { name := `%s, descr := "t", add := fun _ _ _ => pure () }\n' "$2" > "T/$1.lean"
}
case_dupAttr_s0() { setup; dup_attr A my_attr; dup_attr B other_attr; printf 'import T.A\nimport T.B\ndef c : Nat := 0\n' > T/C.lean; printf 'import T.C\n' > T.lean; }
case_dupAttr_s1() { dup_attr B my_attr; }
case_dupAttr_stale() { [ "$1" -eq 0 ]; }                                         # cutoff build of state 1 succeeded

# Case initRef: X declares a ref and an elaborator that reads it; S sets the ref from an `initialize`; N elaborates
# `def n : Nat := readref`. State 1 changes the value S sets. A fresh N has n = 2; a kept N still has n = 1.
case_initRef_s0() {
  setup
  cat > T/X.lean <<'EOF'
import Lean
open Lean Elab Term
initialize hookRef : IO.Ref Nat ← IO.mkRef 0
elab "readref" : term => do return toExpr (← hookRef.get)
EOF
  printf 'import T.X\ninitialize hookRef.set 1\n' > T/S.lean
  printf 'import T.X\nimport T.S\ndef n : Nat := readref\n#eval n\n' > T/N.lean
  printf 'import T.N\n' > T.lean
}
case_initRef_s1() { printf 'import T.X\ninitialize hookRef.set 2\n' > T/S.lean; }

# Case addInit: the same shape, but S starts with no `initialize` at all and state 1 adds `initialize hookRef.set 2`
# (S stays in N's closure, so the import graph is unchanged). A fresh N has n = 2; a kept N still has n = 0.
case_addInit_s0() {
  case_initRef_s0
  printf 'import T.X\ndef s : Nat := 0\n' > T/S.lean
}
case_addInit_s1() { printf 'import T.X\ndef s : Nat := 0\ninitialize hookRef.set 2\n' > T/S.lean; }

run_case() {
  local c=$1 rc
  "case_${c}_s0"; "case_${c}_s1"
  rc=0; LAKE_USAGE_CUTOFF=false $LAKE build -v T > fresh1.out 2>&1 || rc=$?
  cat fresh1.out
  local fresh_rc=$rc
  local fresh_n; fresh_n=$(grep -oE 'N\.lean:[0-9]+:[0-9]+: [0-9]+' fresh1.out | tail -1 | awk '{print $NF}' || true)
  local fresh_dup=no; grep -q "my_attr. has already been used" fresh1.out && fresh_dup=yes
  rm -rf .lake
  "case_${c}_s0"
  LAKE_USAGE_CUTOFF=true $LAKE build -v T > s0.out 2>&1 || { cat s0.out; echo "CASE-RESULT: $c: INVALID: state 0 did not build"; status=2; return; }
  cat s0.out
  "case_${c}_s1"
  rc=0; LAKE_USAGE_CUTOFF=true $LAKE build -v T > s1.out 2>&1 || rc=$?
  cat s1.out
  case $c in
    dupAttr)
      if [ "$fresh_rc" -eq 0 ] || [ "$fresh_dup" != yes ]; then echo "CASE-RESULT: $c: INVALID: the fresh build of state 1 did not fail on the duplicate name (exit $fresh_rc)"; status=2
      elif case_dupAttr_stale "$rc"; then echo "CASE-RESULT: $c: GAP: cutoff build of state 1 exited 0 (C kept: $(grep -E 'Replayed T.C|Built T.C' s1.out | head -1))"; status=1
      else echo "CASE-RESULT: $c: NO GAP: cutoff build of state 1 failed (exit $rc) as a fresh build does"; fi ;;
    initRef|addInit)
      local s1_n; s1_n=$(grep -oE 'N\.lean:[0-9]+:[0-9]+: [0-9]+' s1.out | tail -1 | awk '{print $NF}' || true)
      if [ "$fresh_rc" -ne 0 ] || [ "$fresh_n" != 2 ]; then echo "CASE-RESULT: $c: INVALID: fresh state 1 did not build with n = 2 (exit $fresh_rc, n=$fresh_n)"; status=2
      elif grep -q 'Replayed T.N' s1.out; then echo "CASE-RESULT: $c: GAP: N replayed in state 1 (its n is stale; fresh gives 2)"; status=1
      elif [ "$s1_n" = 2 ]; then echo "CASE-RESULT: $c: NO GAP: N recompiled in state 1 and prints n = 2"
      else echo "CASE-RESULT: $c: UNKNOWN: state 1 exit $rc, N's printed n = '$s1_n'"; [ "$status" -eq 0 ] && status=2; fi ;;
  esac
}
run_case dupAttr
run_case initRef
run_case addInit
exit $status
