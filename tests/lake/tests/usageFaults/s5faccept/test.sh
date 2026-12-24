#!/usr/bin/env bash
# S5f's acceptance cases (`../cases-s5f-accept.sh`, run by `../harness.sh`).
source ../cases.sh
source ../cases-s5f-accept.sh
CASES=${CASES:-$acc_cases}
source ../harness.sh
