#!/usr/bin/env bash
# Slice s5i of the fault suite: `code` and `inits` (`../cases-s5i.sh`, run by `../harness.sh`).
source ../cases.sh
CASES=${CASES:-$s5i_cases}
source ../harness.sh
