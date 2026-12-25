#!/usr/bin/env bash
# Probe for S1Faults (LINUX-2693), never merged: S1AttrJoin's cl_parser fixture (an edit of `aOther`, which nothing
# uses, moves the node digests of `tokStr` and every later node of A). Builds A in both states with the node trace of
# `ownNodes` on (`LEAN_USAGE_NODE_TRACE`, passed to the compile by `LAKE_LEAN_ENV`) and prints, per traced node, each
# input of its local digest (kernel hash, every `compiledEnc` component of the node and its folded names, mentions with
# their owners, refs), then the lines that differ between the states.
source ../common.sh
export LAKE_ARTIFACT_CACHE=false
unset LAKE_USAGE_DECISIONS
export LAKE_LEAN_ENV=LEAN_USAGE_NODE_TRACE
export LEAN_USAGE_NODE_TRACE=T.aRef,T.aUsed,T.aOther,T.tokStr,T.aUsedP
rm -rf work
mkdir -p work/T
cd work
cl_a() {
  { echo 'namespace T'
    echo '@[noinline] def aRef (n : Nat) : Nat := n + 1'
    echo 'def aUsed (n : Nat) : Nat := aRef n'
    echo "def aOther : Nat := $1"
    echo 'def tokStr (_ : Unit) : String := "aused!"'
    echo '@[term_parser] def aUsedP : Lean.ParserDescr := Lean.ParserDescr.node `T.aUsedP 1024 (Lean.ParserDescr.symbol (tokStr ()))'
    echo 'macro_rules | `(aused!) => `(7)'
    echo 'end T'; } > T/A.lean
}
printf 'name = "test"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
printf 'import T.A\ndef b0 : Lean.Name := ``T.aUsed\n' > T/B.lean
printf 'import T.B\n' > T.lean
dump() {
  "$LAKE" build -v T.A > "build.$1.log" 2>&1 || { cat "build.$1.log"; echo "PROBE state $1: build failed"; }
  grep -o 'NODEDUMP.*' "build.$1.log" > "dump.$1.txt" || echo "UNKNOWN: state $1 printed no NODEDUMP line"
  echo "== state $1: $(wc -l < "dump.$1.txt") NODEDUMP lines"
}
cl_a 1; dump 0
cl_a 2; dump 1
echo "== NODEDUMP lines without hex, state 0"
sed 's/ hex=.*//' dump.0.txt
echo "== lines that differ, state 0 -> 1 (hex kept)"
diff dump.0.txt dump.1.txt || true
echo "PROBE done"
