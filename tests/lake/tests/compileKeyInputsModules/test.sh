#!/usr/bin/env bash
# LINUX-2693: the cases of ../compileKeyInputs with every Lean file a `module` file (MODULE_FIXTURES=1), so that the
# cutoff way decides under the module-file cutoff. Cases as there.
export MODULE_FIXTURES=1
source ../compileKeyInputs/test.sh
