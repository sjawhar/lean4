#!/usr/bin/env bash
source ../common.sh

copy_to_work lakefile.toml Use.lean alloy

# Prime the dependency so the check does not depend on Lake's scheduling order.
test_run build alloy
test_run build Use

printf '\nmodule\n@[expose] public def hidden : Nat := 19\n' > alloy/Hidden.lean
test_err 'imported value changed' build Use
