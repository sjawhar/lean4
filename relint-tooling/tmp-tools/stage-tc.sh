#!/usr/bin/env bash
# stage-tc.sh RUN_DIR NAME: copies RUN_DIR's uploaded toolchain (result/toolchain-receipt.json, under out/, which a Job
# cannot read) to in/linux/release-integration/toolchains/NAME.tar.zst and prints OBJECT@GENERATION.
set -euo pipefail
run=$1 name=$2
obj=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["object"])' "$run/result/toolchain-receipt.json")
sha=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sha256"])' "$run/result/toolchain-receipt.json")
dst=in/linux/release-integration/toolchains/$name.tar.zst
gcloud storage cp -q "gs://theorem-build-io/$obj" "gs://theorem-build-io/$dst" >&2
gen=$(gcloud storage objects describe "gs://theorem-build-io/$dst" --format='value(generation)')
echo "$dst@$gen sha256=$sha" >&2
echo "$dst@$gen"
