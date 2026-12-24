#!/usr/bin/env bash
# Slice 2 of 4 of the cases of ../../forms.sh, B importing A with `import all`.
SLICE=2 SLICES=4
export MODULE_IMPORT='import all'
source ../../forms.sh
