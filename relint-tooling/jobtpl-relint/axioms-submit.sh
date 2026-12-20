#!/usr/bin/env bash
# axioms-submit.sh NAME REV EXPECT_DIRECT EXPECT_THROUGH: an axioms Job on REV (a mutation of the integration head): the
# build, then usageCutoffReads with the four axiom cases alone. EXPECT_* (pass or fail) are the predicted verdicts of
# rd_axioms_direct and rd_axioms_through; their controls must pass either way. Appends NAME and the run dir to
# runs/axioms-runs.txt.
set -euo pipefail
NAME=$1 REV=$2 ED=$3 ET=$4
J=$(cd "$(dirname "$0")" && pwd)
expect=pass
if [ "$ED" = fail ] || [ "$ET" = fail ]; then expect=fail; fi
TESTS_JSON=$(python3 -c 'import json,sys; print(json.dumps([{"label": "usageCutoffReads-axioms", "dir": "usageCutoffReads",
  "env": {"CASES": "rd_axioms_direct rd_axioms_direct_control rd_axioms_through rd_axioms_through_control"},
  "expect": sys.argv[1]}]))' "$expect")
CASE_EXPECT="rd_axioms_direct=$ED rd_axioms_direct_control=pass rd_axioms_through=$ET rd_axioms_through_control=pass"
CTEST_REGEX='' FULL='' FULL_ALLOWED='' TEST_PARALLEL=1
export TESTS_JSON CASE_EXPECT CTEST_REGEX FULL FULL_ALLOWED TEST_PARALLEL
run=$("$J/submit.sh" axioms "$REV" "scratch/relint/$NAME")
printf '%s %s %s\n' "$NAME" "$REV" "$run" >> "$J/runs/axioms-runs.txt"
echo "$run"
