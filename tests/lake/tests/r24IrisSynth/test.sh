#!/usr/bin/env bash
# LINUX-2221 / LINUX-2693: Iris's `ipm_tactic_instance` evaluates a compiled copy `decl._replay` when the attribute is
# added (Iris/ProofMode/SynthInstanceAttr.lean:318-322 at be8675ea) but `decl` itself when a module importing the entry
# is imported (`ofOLeanEntry`, :333-334). State 1 marks L's `decl` `noncomputable`: L still compiles (its copy
# evaluates), and a fresh build fails at N's import (no IR for `decl`). N imports L and never reads the extension.
# Control: a fresh cutoff-off build of state 1 must fail at N's import on `myTac`. Then state 0 and state 1 with
# LAKE_USAGE_CUTOFF=true. Prints one `CASE-RESULT: irisSynth: ...` line. Exits 1 on GAP, 2 on INVALID/UNKNOWN, else 0.
# The packages are those of machcsl-riscv f08bf12d5b's lake-manifest.json; they are fetched from GitHub once.
source ../common.sh
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
c=irisSynth

rm -rf T .lake pkgs lake-manifest.json T.lean lakefile.toml ./*.out
mkdir -p T
cat > lakefile.toml <<'EOF'
name = "t"
defaultTargets = ["T"]
packagesDir = "pkgs"

[[require]]
name = "batteries"
git = "https://github.com/leanprover-community/batteries"
rev = "4453b52d2468f4c346a8711d728c0742e7483c9b"

[[require]]
name = "Qq"
git = "https://github.com/leanprover-community/quote4"
rev = "6d26f8bb4b2bb78f929ad160feac508866821316"

[[require]]
name = "iris"
git = "https://github.com/leanprover-community/iris-lean"
rev = "be8675eaf15f182b15dffd35d196e2fc99deff39"
subDir = "Iris"

[[lean_lib]]
name = "T"
EOF

# L: a Prop class and a synth tactic registered for it, as machcsl-riscv's MachCSLMeta/IpmFast.lean:95-96 does.
# $1 is empty (state 0) or `noncomputable ` (state 1).
mkl() {
  cat > T/L.lean <<EOF
import Iris.ProofMode.SynthInstanceAttr
open Lean Iris.ProofMode

class MyC (n : Nat) : Prop where
  refl : n = n

@[ipm_tactic_instance MyC _]
${1}def myTac : SynthTactic := fun _ => return .continue

def l : Nat := 0
EOF
}
mkl ""
printf 'import T.L\ndef n : Nat := 0\n' > T/N.lean
printf 'import T.N\n' > T.lean

# Fetch the packages (the only network use). A failure here is no result.
rc=0; $LAKE update -v > deps.out 2>&1 || rc=$?
cat deps.out
if [ "$rc" -ne 0 ]; then
  echo "CASE-RESULT: $c: INVALID: could not fetch the packages (lake update exit $rc)"
  exit 2
fi
for p in batteries Qq iris; do
  printf 'package %s at %s\n' "$p" "$(git -C "pkgs/$p" rev-parse HEAD 2>/dev/null || echo '?')"
done

# Control: a fresh cutoff-off build of state 1 fails at N's import, on `myTac`, and L builds
mkl "noncomputable "
rc=0; LAKE_USAGE_CUTOFF=false $LAKE build -v T > fresh1.out 2>&1 || rc=$?
cat fresh1.out
fresh_rc=$rc
fresh_l_failed=no; grep -qE '✖.*\bT\.L\b' fresh1.out && fresh_l_failed=yes
fresh_n_failed=no; grep -qE '✖.*\bT\.N\b' fresh1.out && fresh_n_failed=yes
fresh_tac=no; grep -q 'myTac' fresh1.out && fresh_tac=yes
echo "control: exit=$fresh_rc L-failed=$fresh_l_failed N-failed=$fresh_n_failed mentions-myTac=$fresh_tac"
if [ "$fresh_rc" -eq 0 ] || [ "$fresh_l_failed" = yes ] || [ "$fresh_n_failed" != yes ] || [ "$fresh_tac" != yes ]; then
  echo "CASE-RESULT: $c: INVALID: the fresh build of state 1 did not fail at N's import on myTac (exit $fresh_rc, L failed: $fresh_l_failed, N failed: $fresh_n_failed, myTac named: $fresh_tac)"
  exit 2
fi
rm -rf .lake

# State 0 with the cutoff on, then state 1 with the cutoff on
mkl ""
LAKE_USAGE_CUTOFF=true $LAKE build -v T > s0.out 2>&1 || { cat s0.out; echo "CASE-RESULT: $c: INVALID: state 0 did not build"; exit 2; }
cat s0.out
mkl "noncomputable "
rc=0; LAKE_USAGE_CUTOFF=true $LAKE build -v T > s1.out 2>&1 || rc=$?
cat s1.out
grep -E 'T\.N|T\.L' s1.out || true
if [ "$rc" -eq 0 ]; then
  echo "CASE-RESULT: $c: GAP: with LAKE_USAGE_CUTOFF=true, state 1 built (exit 0) and kept N; a fresh build of state 1 fails at N's import"
  exit 1
fi
if grep -qE '✖.*\bT\.N\b' s1.out && grep -q 'myTac' s1.out; then
  echo "CASE-RESULT: $c: NO GAP: with LAKE_USAGE_CUTOFF=true, state 1 recompiled N and failed on myTac, as a fresh build does"
  exit 0
fi
echo "CASE-RESULT: $c: UNKNOWN: state 1 failed (exit $rc) without N failing on myTac"
exit 2
