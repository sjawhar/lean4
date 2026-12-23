#!/usr/bin/env bash
# Slice 4 of 4 of the cases of ../../forms.sh, B importing A with `import`.
SLICE=4 SLICES=4
export MODULE_IMPORT=import
source ../../forms.sh
