#!/usr/bin/env bash
# S5a's slice of the fault suite (`../cases-s5a.sh`, run by `../harness.sh`).
source ../cases.sh
CASES=${CASES:-$s5a_cases}
source ../harness.sh
