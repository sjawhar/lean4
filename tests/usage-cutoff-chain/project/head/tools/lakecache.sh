# tools/lakecache.sh -- sourced (not run) by tools/lb.sh and the other build/check wrappers: turn on Lake's shared
# artifact cache (docs/BUILD-PERF.md §15, docs/PARALLEL-PROVING-WORKFLOW.md §4).
#
# Every module's outputs (olean/ilean/c/.so, packages included) are stored in $LAKE_CACHE_DIR keyed by the hash of
# its inputs (source, imports, plugins, options, Lean version; no absolute paths) and hard-linked back into
# `.lake/build` on a hit, so every tree on the VM reuses every module any tree (or the base) has built: a fresh
# worktree with an empty `.lake/build` is ready in seconds, the integrator never rebuilds a subagent's unchanged
# modules, switching commits restores instead of rebuilding.  The cache must be on the same filesystem as the trees
# (hard links; otherwise Lake copies), hence /theorem/lakecache, one per VM, shared by every agent.
#   LAKE_ARTIFACT_CACHE=false   turn it off for one command (perf tools that delete outputs to force a rebuild:
#                               with the cache on, the deleted outputs would just be restored)
#   LAKE_CACHE_DIR=<dir>        another cache (experiments)
#   MACHCSL_LAKE_REMOTE=off     no shared remote cache for this command, also when the caller's environment names one
#                               (LAKE_REMOTE_CACHE and the variables beside it). tools/lcheck's daemon sources this file
#                               with it: a check must not wait on the network.
# LAKE_RESTORE_ARTIFACTS=true is required: without it the outputs stay in the cache only and `lake env lean`
# (tools/lenv.sh) cannot find the oleans.
# 2026-10-17: the unit briefs told every agent to build with LAKE_ARTIFACT_CACHE=false "so the module is really rebuilt";
# in a fresh sparse worktree that recompiles Batteries, Iris, Qq, MachCSL and the whole import cone from source (74 of
# 300 unit logs on gcp-2 rebuilt the framework, ~30% of the live lean processes were Iris/LeanRV64D modules). A changed
# source is rebuilt with the cache on anyway (new input hash). User ruling 2026-10-17 ("no cache-off"): the cache is
# never turned off for a build; LAKE_ARTIFACT_CACHE=false is honoured only under LB_BENCHMARK=1 (tools/perf and
# tools/lean4 measurement tools that delete outputs to time a rebuild). A module that is red from source but green
# from the cache is a cache BUG to fix (tools/lean4, the Lake fork), not a reason to build cache-off.
if [ "${LAKE_ARTIFACT_CACHE:-}" = false ] && [ -z "${LB_BENCHMARK:-}" ]; then
  echo "${0##*/}: artifact cache stays ON (no cache-off builds or checks; LB_BENCHMARK=1 is for the measurement tools only)" >&2
  unset LAKE_ARTIFACT_CACHE
fi
if [ "${LAKE_ARTIFACT_CACHE:-}" != false ]; then
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR=${LAKE_CACHE_DIR:-/theorem/lakecache}
  [ -d "$LAKE_CACHE_DIR" ] || mkdir -p "$LAKE_CACHE_DIR" 2>/dev/null || true
fi
# LAKE_USAGE_CUTOFF=true by default (Lean's usage cutoff on for every build through this file): Nickolai answered
# "Turn it on now" to dispatch://LINUX-1399/ask/a30fad6e-f5b8-4678-88fc-6e4b16fd648e (2026-12-03 12:40Z). A caller
# that sets LAKE_USAGE_CUTOFF itself (true or false) keeps its value. The setting is part of Lake's cache key: the
# first build on each VM after the switch restores nothing from the earlier entries.
export LAKE_USAGE_CUTOFF=${LAKE_USAGE_CUTOFF:-true}
if [ "${MACHCSL_LAKE_REMOTE:-}" = off ]; then
  unset LAKE_REMOTE_CACHE LAKE_REMOTE_CACHE_QUEUE LAKE_REMOTE_CACHE_CLAIMS LAKE_CACHE_TOKEN_CMD
fi
