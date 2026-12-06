#!/usr/bin/env bash
source ../common.sh

# LINUX-2683, row F (form F1): a check's binding of an importee gives the body of the record it bound, whatever happens
# to the record's file after the binding. `samebinding.lean` binds one importee in each of 16 cases (its record alone
# or in a pack, a key or a module-system `.usage`; replaced or removed after the binding; bound with `kept` or
# without) in one action of a production build context, and reads the held binding's body only after the change.
./clean.sh
mkdir work
cd work

# The interpreter runs only the code of the modules the file imports with `import all`; it calls the rest of Lake
# (loading the workspace, the build context) natively, from the library of the Lake under test
lake_plugin
test_out "ok" env lean "${LAKE_PLUGIN_ARGS[@]}" --run ../samebinding.lean
test_exp "$(grep -c '^samebinding: case ' produced.out)" = 16
