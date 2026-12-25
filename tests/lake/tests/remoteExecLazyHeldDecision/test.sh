#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# The usage decision never keeps a module over an import part that the build service holds (LAKE_REMOTE_EXEC_LAZY=1):
# the decision cannot read the part, so `Lake.Usage.checkClosure` refuses with rule `binding` and the module compiles
# (LINUX-2693 task 4.9; the four conditions of S1's review of held import parts). Rows:
#   control  the setting off: T.B has a store entry from an eager seed, T.A changes in a way B's answers do not see
#            (`unused_edit`), and the next eager build keeps T.B: the decision can keep it here
#   held     the same with the setting on for the build after the edit: T.A's new outputs stay held, so T.B's decision
#            refuses with `binding` naming T.A's `.olean`, and T.B is not kept
# Mutant (mutant.patch): checkClosure skips a part it cannot read instead of refusing; then `held` keeps T.B and fails.
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# seeded NAME: the chain NAME with T.B's store entry from an eager service build, then T.A edited
seeded() {
  new_chain "$1"
  LAKE_REMOTE_EXEC_LAZY=0 remote_build "$1-seed" "$W/$1" T.B
  unused_edit "$W/$1"
}

# control
seeded control
LAKE_REMOTE_EXEC_LAZY=0 remote_build control-edit "$W/control" T.B
match_pat '^kept T\.B$' <(remote_results control-edit)

# held
seeded held
LAKE_REMOTE_EXEC_LAZY=1 remote_build held-edit "$W/held" -v T.B
test_exp ! -e "$W/held/$OUT/A.olean"
match_pat '^trace: Compiling T\.B: binding: .*/T/A\.olean' "$W/held-edit.out"
no_match_pat '^kept T\.B$' <(remote_results held-edit)
