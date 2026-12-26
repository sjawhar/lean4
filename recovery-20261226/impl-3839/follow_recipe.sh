#!/usr/bin/env bash
# follow_recipe.sh JOB RECORD_PREFIX: waits for the Job to end on the manager, then copies its record.
set -uo pipefail
job=$1 record=$2
export KUBECONFIG=/legion/scratch/tmp/multikueue-kubeconfig
while true; do
  state=$(kubectl -n builds-linux get job "$job" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}' 2>&1)
  case "$state" in
    *Complete=True*|*Failed=True*) break ;;
    *NotFound*) break ;;
  esac
  sleep 60
done
echo "job $job: $state"
dest=/legion/scratch/tmp/impl-3839/recipe-records/$(basename "$record")
mkdir -p "$dest"
gcloud storage rsync -r -q "$record" "$dest" 2>&1 | tail -3
ls "$dest"
