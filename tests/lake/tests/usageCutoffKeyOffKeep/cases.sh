#!/usr/bin/env bash
# The planted controls of the comparisons with a fresh and a clean build, on compile cases of the `index` questions
# (S5a of LINUX-2693, carried from LINUX-4034's stored-keep cases; cases in ../usageCutoffCompiled/treekeys.sh, the mode
# in `run_case` of its harness.sh): `NAME:stale` runs case NAME with B's state-0 outputs put in place of those of its
# state-1 compile, and the comparisons must fail on them, and only on them. LINUX-4034's `NAME:keyoff` and
# `NAME:keyoff-cache` cases served or refused a keep by the per-key switch (LAKE_USAGE_KEYS_OFF), which the plan
# deletes. `s1/test.sh` runs them; `CASES` runs a chosen subset.
: "${CASES:=tk_simp_hit:stale tk_grind_hit:stale tk_inst_hit:stale}"
export CASES
source "$(dirname "${BASH_SOURCE[0]}")/../usageCutoffCompiled/harness.sh"
