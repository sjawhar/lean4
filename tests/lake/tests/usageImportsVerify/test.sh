#!/usr/bin/env bash
source ../common.sh

# The red team's attacks on `lake usage-imports verify` (INTERFACE.md, section `verify`), one workspace each
# (case.sh). Every case runs, whatever the others give, so that a run shows each one's verdict; any failure fails the
# test.

./clean.sh
mkdir work

# CASES, when set (the fast loop's `CASES=`), runs only those cases
ALL="executable glob-excluded omitted-root-import unbuilt-consumer custom-target module-facet diagnostics"
ALL="$ALL file-output environment determinism patch mtime mtime-nosha duplicate-rows bisect"
ALL="$ALL apply-readonly late-watcher delayed-writer outside-writer hardlink source-rewrite dynamic-env"
ALL="$ALL apply-input foreign-trace generated rewrite-before-compile cross-package symlinked-srcdir symlinked-root"
ALL="$ALL progress apply-temp-name apply-temp-symlink apply-mode apply-crash max-rounds"
ALL="$ALL scope-importer scope-target-outside scope-exe-outside scope-target-inside scope-exe-inside"
ALL="$ALL scope-trace-clear scope-trace-failed scope-trace-escaped dep-exe-missing coverage"
ALL="$ALL sigterm killed-compile memory-progress"
ALL="$ALL roots-other-target roots-outside-importer roots-graph-gap roots-malformed"
ALL="$ALL roots-graph-empty roots-graph-lacks-edit roots-gen-outside generated-edit"
ALL="$ALL roots-graph-stale roots-unescaped roots-gen-inside"
ALL="$ALL roots-graph-stale-outside roots-graph-aliased roots-glob-root roots-exe-root roots-gen-missing"
ALL="$ALL restored-log restored-olean restored-log-subset restored-olean-after-log restored-trace-missing"
ALL="$ALL restored-trace-malformed restored-log-limit"
ALL="$ALL excepted-olean restored-subset-instance restored-log-plant scope-hidden lib-binary cut-reach"
ALL="$ALL round-repeat-verified apply-guard restored-log-cap round-repeat-queued cut-bystander replace-fallback"
ALL="$ALL log-outside log-inside olean-outside so-log so-src so-warn so-noise seen-olean"
ALL="$ALL panic-outside rv7-noise-edit rv7-noise-edit2 rv7-coincide rv7-step-olean rv7-orig-coincide"
ALL="$ALL apply-ops restored-log-step"
ALL="$ALL apply-new-file gen-env scope-env determinism-outside sampling-noise sampling-reader"
CASES=${CASES:-$ALL}
failed=""
for c in $CASES; do
  if bash ./case.sh "$c" > "work/$c.log" 2>&1; then
    echo "case $c: ok"
  else
    echo "case $c: FAILED"
    sed 's/^/  | /' "work/$c.log"
    failed="$failed $c"
  fi
done
if [ -n "$failed" ]; then
  echo "FAILURE: the cases$failed failed"
  exit 1
fi
echo "all cases ok"
