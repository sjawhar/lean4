#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE
# fc1e763d sends each module's read record in its own materialize: the request-count assertion fails there.
test_cmd "$PYTHON" "$HERE/record_batch.py" "$W"
