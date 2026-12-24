#!/usr/bin/env bash
# S3 acceptance cases of the fault suite: reads of imported data through paths the census does not list (`../s3acc.sh`,
# run by `../harness.sh`).
source ../cases.sh
source ../s3acc.sh
CASES=${CASES:-$s3acc_cases}
source ../harness.sh
