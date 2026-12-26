#!/usr/bin/env bash
# collect_runs2.sh RUN...: collects each l22-laketests run in parallel into gate-logs/<run>.collect.log, then prints
# each run's collect exit code.
cd /legion/scratch/tmp/impl-3839/lbp || exit 1
export POOL_STATE=/legion/scratch/tmp/impl-3839/pool-state POOL_CACHE=/legion/scratch/tmp/impl-3839/pool-cache \
  POOL_MANAGER_KUBECONFIG=/legion/scratch/tmp/multikueue-kubeconfig OMP_SESSION_ID=01a27165-e401-75d1-9146-605110249f07
mkdir -p ../gate-logs
pids=()
for r in "$@"; do
  pool/submit.sh --collect "$r" > "../gate-logs/$r.collect.log" 2>&1 &
  pids+=("$!:$r")
done
for p in "${pids[@]}"; do
  wait "${p%%:*}"; echo "${p#*:} collect_rc=$?"
done
