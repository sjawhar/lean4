#!/usr/bin/env bash
# f0-regress.sh REV TC_B [MERGES]: the standing F0 regression run of the usage cutoff for `module` files (SIFT,
# 2026-12-19): on machcsl-riscv a821da12's F0 slice (root VectorNullA), the base arm U (TC_U, by default the toolchain of
# f8e5508560, the approved import-callback fix the module branch sits on, so that the comparison isolates the module
# changes) and the arm B (TC_B, the toolchain of REV, an `in/...@GENERATION` object) each build the tree cold and
# measure the merges MERGES (default c9ef5706 and 6ee97898) undone and made again, with the cutoff on and Lake's
# decisions traced (LAKE_LOG_LEVEL=trace). Acceptance: B rebuilds exactly U's modules on each build. Prints the run
# directory; compare the per-build `built` sets in RUN/result/F0{U,B}1/*.json, and read reasons with
# decision-reasons.py RUN LABEL (it streams the logs; never extract a traced archive whole).
set -euo pipefail
J=$(cd "$(dirname "$0")" && pwd)
REV=$1 TC_B=$2 MERGES=${3:-c9ef5706 6ee97898}
TC_U=${TC_U:-in/linux/cutoff-modules/toolchains/f8e5508560.tar.zst@1797705642767171}
H=in/linux/cutoff-modules/slice/harness-e489ae560fc8.tar.gz@1797699673618941
cd "$J"
ARMS="U B" FORWARD=1 LAKE_LOG_LEVEL=trace SLICE_HARNESS=$H \
  SLICE_EDITS=in/linux/cutoff-modules/slice/edits-f4d04391587d.tar.gz@1797673458722895 \
  SLICE_TREE=in/linux/cutoff-modules/slice/f0-a821da12.tar.gz@1797683143487701 \
  TC_U="$TC_U" TC_B="$TC_B" \
  ROOT=Linux.UnitTest.Early.Audit439.ProofsP1.HubT1.T14.VectorNullA ONLY="$MERGES" \
  TC_NAME=theorem-labs/lean4:v4.36-r24-2a14131aee RUNS=1 ./submit.sh slice "$REV" 2>&1 | tail -1
