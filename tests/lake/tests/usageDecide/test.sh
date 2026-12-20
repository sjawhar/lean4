#!/usr/bin/env bash
# The Lake side of the usage cutoff's shared case table (LINUX-2693): every row of cases.json through Lake's build
# (run.py). CASES selects rows by name.
set -euo pipefail
cd "$(dirname "$0")"
exec python3 run.py
