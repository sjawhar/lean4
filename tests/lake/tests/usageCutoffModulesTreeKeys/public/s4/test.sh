#!/usr/bin/env bash
# Slice 4 of 4 of the cases of ../../forms.sh, B importing A with `public import`.
SLICE=4 SLICES=4
export MODULE_IMPORT='public import'
source ../../forms.sh
