#!/usr/bin/env bash
# The usage cutoff's refusals (LINUX-2693 step 2): a module whose `.usage` says `noskip`, or whose `.usage`, `.resolved`
# or `.usekey` is missing or describes other outputs, compiles again; so does one whose closure loses a module it
# names, or for which a new declaration shadows a name it resolved. `rf_control` and `rf_noskip_control` keep their
# module after the same edits, so each refusal is what makes the other cases compile.
export CASES=${CASES:-"rf_control rf_no_usage rf_no_resolved rf_no_usekey rf_foreign_usage rf_foreign_resolved
  rf_foreign_usekey rf_foreign_olean rf_noskip rf_noskip_control rf_closure_loss rf_shadow"}
source ../usageCutoffCompiled/harness.sh
