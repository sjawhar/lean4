#!/usr/bin/env bash
# What the usage cutoff stores, checked on variants of index-key cases of ../usageCutoffTreeKeys (LINUX-4034; cases in
# ../usageCutoffCompiled/treekeys.sh, modes in `run_case` of its harness.sh):
#   NAME:stale         a covered case, with B's state-0 outputs put in place of those of its state-1 compile: the
#                      comparisons with a fresh compile and with a clean build must fail on them, and only on them
#   NAME:keyoff        an uncovered case: state 1 built with every key on keeps B, and built so again serves that keep
#                      (the control); the next build, with B's key named in LAKE_USAGE_KEYS_OFF, must not serve it: B
#                      is decided again and compiles, for the cause `key-off`, with the outputs of a fresh compile
#   NAME:keyoff-cache  the same, with the control and that build each in a new tree that restores through the
#                      artifact cache of the tree that kept B
# Each `sN/test.sh` runs slice N of them; `CASES` runs a chosen subset.
export SLICED_CASES="tk_simp_hit:stale tk_grind_hit:stale tk_inst_hit:stale
  tk_simp_other:keyoff tk_simp_other:keyoff-cache tk_grind_other:keyoff tk_grind_other:keyoff-cache
  tk_inst_other:keyoff tk_inst_other:keyoff-cache"
# The key-off variants need a toolchain that keeps B by key, which the base (TREEKEYS_BASE=1) does not; the first slice
# names them as skipped
if [ "${TREEKEYS_BASE:-}" = 1 ]; then
  if [ "${SLICE:-1}" = 1 ]; then
    for c in $SLICED_CASES; do case $c in *:keyoff*) echo "CASE $c: SKIP (head only: the base never keeps B)" ;; esac; done
  fi
  SLICED_CASES=$(for c in $SLICED_CASES; do case $c in *:keyoff*) ;; *) echo "$c" ;; esac; done)
  export SLICED_CASES
fi
# B's key in each key-off case (`CASE_key`)
tk_simp_other_key() { echo simp; }
tk_grind_other_key() { echo grind; }
tk_inst_other_key() { echo inst; }
export LAKE_USAGE_CUTOFF_TRACE=1
source "$(dirname "${BASH_SOURCE[0]}")/../usageCutoffCompiled/harness.sh"
