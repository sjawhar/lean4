#!/usr/bin/env bash
# Slice 2 of 4 of the cases of ../../forms.sh, B a non-`module` file.
SLICE=2 SLICES=4
export MODULE_PLAIN=T.B
source ../../forms.sh
