#!/usr/bin/env bash
# A module of a `precompileModules` library is never kept by the usage cutoff (`UsageDecide.usageEligible`). When its
# trace is stale, its decision record (`noVerdict`) names that cause, not missing outputs: library `Meta`
# (`precompileModules`) has `Meta.A`, which `T.B` imports; `Meta.A` gains a definition.
set -euo pipefail
cd "$(dirname "$0")"
source ../common.sh
rm -rf work && mkdir -p work/Meta work/T && cd work
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
cat > lakefile.toml <<'EOF'
name = "test"
defaultTargets = ["T"]
[[lean_lib]]
name = "Meta"
precompileModules = true
[[lean_lib]]
name = "T"
EOF
printf 'import T.B\n' > T.lean
printf 'def a : Nat := 1\n' > Meta/A.lean
printf 'import Meta.A\n' > Meta.lean
printf 'import Meta.A\ndef b : Nat := a\n' > T/B.lean
"$LAKE" build > 0.log 2>&1 || { cat 0.log; echo "FAILURE: state 0 does not build"; exit 1; }
printf 'def a : Nat := 1\ndef a2 : Nat := 2\n' > Meta/A.lean
dec=$PWD/1.decisions.jsonl
LAKE_USAGE_DECISIONS=$dec "$LAKE" build > 1.log 2>&1 || { cat 1.log; echo "FAILURE: state 1 does not build"; exit 1; }
reason=$(python3 - "$dec" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    r = json.loads(line)
    if r.get('kind') == 'noVerdict' and r.get('module') == ['Meta', 'A']:
        print(r.get('reason'))
PY
)
echo "Meta.A noVerdict reason: $reason"
test "$reason" = "it is precompiled, which the usage cutoff does not keep"
