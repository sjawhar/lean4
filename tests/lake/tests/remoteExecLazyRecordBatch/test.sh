#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE
# Before the in-flight rule, T.L1 to T.L3's records go while T.L0's batch is held (fc1e763d: one request per record;
# 5723f3d6: after a 20 ms timer), and the wave row fails there.
test_cmd "$PYTHON" "$HERE/record_batch.py" "$W"
