#!/usr/bin/env bash
source ../common.sh

# The decision's records (COMPILE, ENTRY, DECISION) parse and print back byte for byte, and the compile identity holds
# exactly the module's own inputs (see `Test.lean`). `decide`'s rules, the githash pair among them, are checked in
# `usageAnswer/Decide.lean`.
test_run env lean --run Test.lean

# `lake decide` decides nothing without admitting the compile's toolchain: compile.json names the toolchain `/tc`,
# which has no manifest, so the decision is `compile` with `toolchain-unverified` naming it, whatever the store holds
# (an empty store would otherwise give `no-entry`)
rm -rf work-decide && mkdir -p work-decide/store
test_run decide --compile compile.json --store work-decide/store --out work-decide/decision.json
cat work-decide/decision.json
test_cmd python3 -c "import json, sys
d = json.loads(open('work-decide/decision.json').read())
sys.exit(0 if d.get('verdict') == 'compile' and d.get('rule') == 'toolchain-unverified' else 1)"
