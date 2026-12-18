#!/usr/bin/env bash
source ../common.sh

# LINUX-2683: a check's binding of an importee gives the body of the record it bound, or no body once that record
# changed: a binding of a `.usekey` keeps the key's path and digest, a module-system `.usage` its parse.
# `samebinding.lean` binds one importee in each of 20 cases (its record alone or in a pack, a key or a module-system
# `.usage`; replaced, removed or, for a key, left alone after the binding; bound with `kept` or without) in one action
# of a production build context, and reads the held binding's body only after the change.
./clean.sh
mkdir work
cd work

# The interpreter runs only the code of the modules the file imports with `import all`; it calls the rest of Lake
# (loading the workspace, the build context) natively, from the library of the Lake under test
lake_plugin
test_out "ok" env lean "${LAKE_PLUGIN_ARGS[@]}" --run ../samebinding.lean
test_exp "$(grep -c '^samebinding: case ' produced.out)" = 20
