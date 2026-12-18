#!/usr/bin/env bash
source ../common.sh

# LINUX-2683: a decision that bound an importee whose `.usekey` was replaced before a check read the importee's body
# compiles the module, and the usage index's pre-filter rejects the candidate it reads. `verdict.lean` runs the decision
# (`Module.usageVerdict`) and the pre-filter (`usagePrefilter`) of a module's records, written by the file, with an
# importee's key renamed over after the binding or left alone, in four fixtures whose first body read is each a
# different reader's (14 runs).
./clean.sh
mkdir work
cd work

# The interpreter runs only the code of the modules the file imports with `import all`; it calls the rest of Lake
# natively, from the library of the Lake under test (see `usageBodyChanged`)
lake_plugin
test_out "ok" env lean "${LAKE_PLUGIN_ARGS[@]}" --run ../verdict.lean
test_exp "$(grep -c '^verdict: ' produced.out)" = 14
