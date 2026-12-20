#!/usr/bin/env bash
# LINUX-2693, seal hardening: the planted control of the log-only design B′1 prototype (src/Lean/Elab/SealProto.lean).
# K holds an `unsafe def` that `unsafeCast`s, behind a safe `@[implemented_by]` wrapper. N runs it with `#eval`: N's
# compile must report flagged=1 with K's declaration as the source. M imports K but runs none of its code, and C imports
# nothing: both must report flagged=0. K's own compile holds the unsafe declaration: flagged=1. E evaluates with a
# witness that denotes its result type (`evalExpr Nat (mkConst ``Nat)`): flagged=0; F with one that does not: flagged=1.
# H runs G's `g2`, whose value depends on a sorried theorem: the whole-value axiom rule names `T.g2`. Prints one
# `CASE <name>: PASS|FAIL` line per check and exits 1 if any fails.
unset LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
# the prototype reports only for a compile that writes a usage record, which the cutoff asks for
export LAKE_USAGE_CUTOFF=1
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
rm -rf work && mkdir -p work/T && cd work
printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
printf 'import T.K\nimport T.N\nimport T.M\nimport T.C\nimport T.E\nimport T.F\nimport T.G\nimport T.H\n' > T.lean
printf 'unsafe def T.leakImpl (x : Nat) : Nat := unsafeCast x\n@[implemented_by T.leakImpl] opaque T.leak (x : Nat) : Nat\n' > T/K.lean
printf 'import T.K\n#eval T.leak 1\n' > T/N.lean
printf 'import T.K\ndef T.m : Nat := 2\n' > T/M.lean
printf 'def T.c : Nat := 3\n' > T/C.lean
printf 'theorem T.bad : False := sorry\ndef T.g2 (x : Nat) : Nat := (fun (_ : False) => x) T.bad\n' > T/G.lean
printf 'import T.G\n#eval T.g2 1\n' > T/H.lean
printf 'import Lean\nopen Lean Meta\nunsafe def T.okImpl (e : Expr) : MetaM Nat := evalExpr Nat (mkConst ``Nat) e\n' > T/E.lean
printf 'import Lean\nopen Lean Meta\nunsafe def T.badImpl (e : Expr) : MetaM String := evalExpr String (mkConst ``Nat) e\n' > T/F.lean
"${LAKE:-lake}" build -v > build.log 2>&1; rc=$?
echo "build exit $rc"
grep -E 'SEAL-B1' build.log || echo "no SEAL-B1 line in the build log"
failed=0
check() { # NAME PATTERN
  if grep -qE "$2" build.log; then echo "CASE $1: PASS"; else echo "CASE $1: FAIL"; failed=1; fi
}
check n_flagged 'SEAL-B1 module=T\.N .*flagged=1 '
check n_source 'SEAL-B1-SRC module=T\.N src=T\.leakImpl .*why=uses unsafeCast'
check k_flagged 'SEAL-B1 module=T\.K .*flagged=1 '
check m_clean 'SEAL-B1 module=T\.M .*flagged=0 '
check c_clean 'SEAL-B1 module=T\.C .*flagged=0 '
check h_axiom_value 'SEAL-B1-SRC module=T\.H src=T\.g2 .*whole value depends on sorry'
check m_no_axiom 'SEAL-B1 module=T\.M .*flagged=0 '
check e_checked_eval_clean 'SEAL-B1 module=T\.E .*flagged=0 '
check f_mismatched_eval 'SEAL-B1-SRC module=T\.F src=T\.badImpl .*evalExpr with a witness that does not denote'
exit $failed
