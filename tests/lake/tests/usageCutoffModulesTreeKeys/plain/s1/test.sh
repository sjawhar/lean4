#!/usr/bin/env bash
# Slice 1 of 4 of the cases of ../../forms.sh, B a non-`module` file.
SLICE=1 SLICES=4
export MODULE_PLAIN=T.B
source ../../forms.sh
