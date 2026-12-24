#!/usr/bin/env bash
# Slice s5f of the fault suite: other modules' private names (`../cases-s5f.sh`, run by `../harness.sh`).
source ../cases.sh
CASES=${CASES:-$s5f_cases}
source ../harness.sh
