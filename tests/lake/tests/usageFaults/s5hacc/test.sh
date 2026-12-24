#!/usr/bin/env bash
# S5h's acceptance cases (`../cases-s5hacc.sh`, run by `../harness.sh`).
source ../cases.sh
source ../cases-s5hacc.sh
CASES=${CASES:-$s5hacc_cases}
source ../harness.sh
