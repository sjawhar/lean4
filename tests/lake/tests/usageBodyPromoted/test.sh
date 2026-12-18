#!/usr/bin/env bash
source ../common.sh

# LINUX-2683: a binding of an importee that a promotion of this process can still rewrite (`Module.promote`) keeps the
# key's bytes, so a body read after the promotion gives the body it bound; once the promotion is ruled out before the
# binding, or outside service mode, the binding keeps the key's path and digest instead. `promoted.lean` binds an
# importee, rewrites its pack as a promotion does, and then reads the bindings' bodies, in four cases.
./clean.sh
mkdir work
cd work

# The interpreter runs only the code of the modules the file imports with `import all`; it calls the rest of Lake
# natively, from the library of the Lake under test (see `usageBodyChanged`)
lake_plugin
test_out "ok" env lean "${LAKE_PLUGIN_ARGS[@]}" --run ../promoted.lean
test_exp "$(grep -c '^promoted: case ' produced.out)" = 4
