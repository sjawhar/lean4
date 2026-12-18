#!/usr/bin/env bash
source ../common.sh

# LINUX-2265's condition on LINUX-2683's binding of a usage record: no reader can read a body field without the accessor
# (`access.lean`, six cases).
./clean.sh
mkdir work
cd work

# Cases 5 and 6 run in a build context, whose Lake code the interpreter calls natively, from the library of the Lake
# under test (see `usageBodyChanged`)
lake_plugin
test_out "ok" env lean "${LAKE_PLUGIN_ARGS[@]}" --run ../access.lean
test_exp "$(grep -c '^access: case [1-6] holds$' produced.out)" = 6
