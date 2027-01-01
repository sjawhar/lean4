#!/usr/bin/env bash
# The reader matrix's F4 cells (`../harness.sh`), whose fault reaches Lake as `remotetool`'s error: each checks that the
# reader message names its cause and the command to run on one line. They run here as well as in their slices, so that
# one test checks all of them.
SLICE=1 SLICES=1 MATRIX_CELLS=':F4:' MATRIX_CELLS_MIN=32
source ../harness.sh
