#!/usr/bin/env bash
# The Lake side of the usage cutoff's shared case table (LINUX-2693): every row of cases.json through Lake's build
# (run.py). CASES selects rows by name.
set -euo pipefail
cd "$(dirname "$0")"
python3 run.py
# the same rows with the eager reader's edges from the usage tools' header records, as the gate takes them
USAGE_DECIDE_EAGER=records python3 run.py
