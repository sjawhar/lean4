#!/usr/bin/env bash
# Slice S5b of the fault suite: the parser table and the keyed attribute tables (`../cases-s5b.sh`, run by
# `../harness.sh`).
source ../cases.sh
CASES=${CASES:-$s5b_cases}
source ../harness.sh
