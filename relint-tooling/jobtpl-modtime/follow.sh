#!/usr/bin/env bash
# follow.sh RUN_DIR: follows the log of the Job in RUN_DIR/job-record.txt into RUN_DIR/pod.log, waits for its end on
# the manager (RUN_DIR/ended.txt), then deletes the Job (its outputs are in the build bucket).
set -uo pipefail
RUN=$1
# shellcheck source=/dev/null
source /work/job-helpers.sh
grade_kubeconfig || exit 1
job=$(cat "$RUN/job-record.txt")
job_log_follow builds-linux "$job" "$RUN/pod.log" 2> "$RUN/follow.err" &
follow=$!
grade_wait builds-linux "$job" > "$RUN/ended.txt"
echo "wait_exit=$? at $(date -u +%FT%TZ)" >> "$RUN/ended.txt"
wait "$follow"
echo "follow_exit=$?" >> "$RUN/ended.txt"
manager_kubectl -n builds-linux delete "${job#*$'\t'}" >> "$RUN/ended.txt" 2>&1
cat "$RUN/ended.txt"
