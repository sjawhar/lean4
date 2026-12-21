#!/usr/bin/env bash
# The cases of ../usageCutoffRefusals, each written as `module` files, with the cutoff's decisions traced, so that a
# case's reason check (`rf_decision`) applies and a failed case shows why each module compiled.
export MODULE_FIXTURES=1 LAKE_USAGE_CUTOFF_TRACE=1
source ../usageCutoffRefusals/test.sh
