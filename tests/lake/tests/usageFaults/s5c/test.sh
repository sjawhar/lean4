#!/usr/bin/env bash
# S5c's slice of the fault suite (`../cases-s5c.sh`, run by `../harness.sh`).
source ../cases.sh
CASES=${CASES:-$s5c_cases}
source ../harness.sh
