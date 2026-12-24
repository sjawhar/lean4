#!/usr/bin/env bash
source ../common.sh

./clean.sh

# The toolchain's simproc sets import their entries lazily (`Lean.Meta.Simp.toSimprocEntryLazy`): an entry whose
# declaration does not evaluate fails no import, and the first simp that runs it fails with the message the eager
# import gives. A set a library registers keeps the eager import (`toSimprocEntry`), so the same entry fails its
# importer at the import.

copy_to_work lakefile.toml Bad.lean UseNoSimp.lean UseSimp.lean LibSet.lean LibBad.lean LibUse.lean
test_run build UseNoSimp
test_err 'Unknown constant `noSuchSimproc`' build UseSimp
match_pat '^error: \./UseSimp\.lean:3:[0-9]+: Unknown constant .noSuchSimproc.' produced.out
test_err 'Unknown constant `noSuchSimproc`' build LibUse
match_pat '^error: \./LibUse\.lean:1:0: .*Unknown constant .noSuchSimproc.' produced.out
