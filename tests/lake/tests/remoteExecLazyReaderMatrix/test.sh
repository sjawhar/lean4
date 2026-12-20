#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ./lib.sh

# The reader matrix: every command that reads a held output and starts no build, against every fault, each with the
# usage cutoff off (c0) and on (c1), with the setting LAKE_REMOTE_EXEC_LAZY on against off from the same start. A reader
# fetches held files and checks each against its record's digest, and does nothing else: no compile, no service action
# (no `run` at all: a lost blob is not replayed), no trace, record, `.nobuild` or marker written, no restore from a
# cache. Every reader failure gives the reader message: `<module>: `, then the held file's absolute path under the
# package's `.lake/build`, then `` run `lake build <module>:<facet>` ``.
#
# Commands: the matrix takes its readers from the `reader` rows of ../remoteExecLazyReaders/commands.txt and fails on a
# reader row with no cells: `env` (`lake env lean T/C.lean`), `serve`, `pack`, `upload` (with a `gh` that logs and exits
# 0), `shake` (`lake shake T.C`) and `shake-force` (`lake shake --force T.C`). Two rows run without reader mode, the
# user's `--no-build`: `setup-file-nobuild` (`lake setup-file T/C.lean --no-build --no-cache`) and `pack-nobuild`; each
# of their cells expects the exit, error lines and writes that the same command gave at c180a1e4 for that fault
# (baseline.jsonl; a cell with no record prints the line to add, `BASELINE {...}`), and no run and no marker.
# Which file a failed fetch of several names, and which fetched outputs it leaves, follow the fetch order, so the
# records name no module of the chain in their error lines and hold no fetched output among their writes. Three build
# rows run against their records at c180a1e4 too, requests and fetched outputs included: `build-file-off`
# (`lake build T.B:olean`) and `setup-file-off` (`lake setup-file T/C.lean` with LAKE_RESTORE_ARTIFACTS=true), both
# with the setting off and under F11 `cache` only, and `build-file-nobuild` (`lake build --no-build T.B:olean`, F16
# `rst.lost.lac-t.pac-u` only, also with no run and no marker).
#
# Fixtures: the chain T.A <- T.B <- T.C of ../remoteExec/usage-cutoff.sh; the shake rows take the same chain of
# module-system files, which Shake needs, except under F15 and F17, whose keeps need plain files (a `lake shake` of plain
# files fetches its imports, then Shake refuses them: that is its success there). "Own blob": T.B's `.olean` and
# `.ilean`, which some reader reads. With the setting on, every start but F15u's, F16u's and `pack:F2:c0:cfile` has
# them deleted from the tree with their `.hash` files (with the cutoff on, T.B's own compile fetched its `.olean`), and
# the cell asserts them absent before the command, so that the reader must fetch them.
#
# Faults (the variant, if any, after the cutoff in the cell id):
#   F0 none: success.
#   F1 service down, LAKE_REMOTE_EXEC_FALLBACK=fail: exit 75, the reader message.
#   F2 service down, `local`: exit 1, the reader message. `pack:F2:c0:cfile`: only the `.c` files are held; the
#      message names the facet `c`.
#   F3 service down, `wait`, back after 5 s: success.
#   F4 a `materialize` of T.B's file answers TIMEOUT, under `local` and `fail`: exit 1, the reader message.
#   F5 own blob lost: exit 1, the reader message, no run, nothing written. After (d), the build that the message names
#      recovers alone with one run, T.B's action of today (the record's), and the command again succeeds with no run.
#   F7 own blob lost, T/A.lean edited (reverted before (d)): F5's message. Plain shake stops at its checkNoBuild ("there
#      are out of date oleans") with the setting off too, and fetches nothing.
#   F8 T.A's .olean fetched to disk first, then own and T.A's blob lost: F5's message.
#   F9 a hello whose toolchain is another Lean's, `local`: success if a materialize answers, else F2's result.
#   F10 the service's bytes of the own blob are not the record's: exit 1, the integrity message.
#   F11 a tree built with the setting off, T.B's .olean and .ilean deleted from it; service up (`up`: success) and
#      down (`down`, `local`: F2's result). (b) allows only the fetched files (and the archive of `lake pack` and
#      `lake upload`); (d) compares with the builds of the same start without the command, setting on. `cache`
#      (`build-file-off` and `setup-file-off` only): the start with LAKE_ARTIFACT_CACHE=true, so that the Lake cache
#      holds T.B's `.olean` entry, which the cell asserts before the command; a build with the setting off takes it as
#      at c180a1e4.
#   F12 own blob lost, T/B.lean edited (reverted before (d)): F7's result. (d) also compares a build of T.C with the edit
#      kept, on a copy of the cell after the command, with the same build from the same start without the command:
#      with the usage cutoff that build's decision reads T.B's old `.olean`, which a lazy start holds and whose blob is
#      lost, and an eager start has on disk, a difference of the build and not of the reader.
#   F13 own blob lost and the Lake cache (LAKE_ARTIFACT_CACHE=true) holding T.A's entry of its current source, while
#      T.A's trace is `missing`, `stale` (an edit built and reverted), current with no record and its outputs deleted
#      (`nrec`), current with its usage pack deleted (`usepack`), or T.A precompiled with its native file up to date
#      (`native`); `.ac` adds LAKE_RESTORE_ARTIFACTS=true. F5's message, and (b) compares with no change: the setting
#      off restores from the cache, a reader must not. Plain shake's checkNoBuild runs outside reader mode: its cells
#      expect the setting off's result, judged by (b) against the setting off's changes.
#   F14 F13 with LAKE_REMOTE_CACHE set to a mock shared cache that holds T.A (../remoteCache/lib.sh). Only at a head
#      with the shared cache's restore (../remoteExec/restore.sh); there every other cell also runs again with that
#      setting (variant `rc`).
#   F15 (c1) the usage cutoff keeps T.B, as in kept_case (../remoteExecLazyLost): `def unused : Nat := 0` in T/A.lean
#      from the first build, then 1, and the build executes T.A and keeps T.B (with LAKE_ARTIFACT_CACHE=true and
#      LAKE_RESTORE_ARTIFACTS=true when the combination turns the artifact cache on, whose cells then run with
#      LAKE_RESTORE_ARTIFACTS=true). `present`: success, the files fetched by digest, no run. `lost` (own blob lost):
#      F5's message, and after (d) the recovery below, whose build without a cache entry sends T.B's action of today,
#      exits 1, retires the record and names `lake build T.B`, which then compiles T.B on the service.
#   F16 a trace that a Lake without this change wrote (`rel`: a tree built by C_SOURCE_REFERENCE_LAKE, else the release
#      Lake `$BUILD_DIR/bin/lake`; the start fails when neither is an executable or it is the tested Lake) or that a
#      restore from the Lake cache wrote (`rst`). `present`: as F15's. `lost`: F5's message, and after (d) the
#      recovery below, whose build without a cache entry recovers alone with one run. The cell
#      `env:F16:c1:rst.lost.lac-t.pac-u.changedentry` changes one byte of T.B's `.olean` entry, at the same size,
#      before the recovery: the named build warns and fetches the file instead, so it sends one run of T.B's action of
#      today, and leaves no file with the changed bytes in the build directory.
#   F15u, F16u (pack, upload; c1) F15's and F16's starts with T.B's `.usage` blob lost and its `.olean` on disk:
#      success, no materialize of a usage record, and (b): the archive's members equal with the setting off. F16u has
#      no `rel` variant: a release Lake's record holds no usage output to lose.
#   F15, F16, F15u and F16u run in every combination of LAKE_ARTIFACT_CACHE (`lac-`) unset, true and false and the
#      package's `enableArtifactCache` (`pac-`) unset, true and false. Each start of F15 to F17 has a service record in
#      T.B's trace.
#   F17 (c1) a kept-module check's accept (`acceptKept`) under `local`, then F15's `present` and `lost`.
#
# The recovery of F5, F15, F16 and F17 after (d): `lake build T.B:<facet>`, as the reader message names it. Whether the
# Lake cache holds that file's entry follows from the cell's settings and start, and the cell asserts it before the
# build: an entry in a cache that the package reads (its `enableArtifactCache`, else LAKE_ARTIFACT_CACHE, else yes) makes
# the build send no run and link the entry into the build directory with its `.hash` and the record's digest; without
# one, the build takes the fault's chain above. Then the command again, and, while it fails with the reader message of
# another file of T.B or with plain shake's "there are out of date oleans", the build that it names and the command
# again, which at last succeeds with no run. After each build the cell log lists T.B's build-directory files, its Lake
# cache entries and the cache's quarantine, with SHA-256 and link count.
#
# Each cell asserts, of its command with the setting on: (a) the expected exit and message, and no `--no-build` text;
# (b) of a listing of every file under `.lake` with its SHA-256 and mode (stamp files by record, an archive by its
# members and their SHA-256, stamp files aside), of the Lake cache and of the command's LAKE_REMOTE_EXEC_LOG lines,
# before and after: its changes are the setting-off run's from the same start (a path that one run adds and the other
# changes or keeps counts as the same change when both end with the same bytes and mode), plus only fetched files with
# their record's digest, their `.hash` files, cache entries and stamp records, and log lines with no `local` and no
# `executed` result (a command expected to fail may leave out what the setting off's success writes); (c) the fake's
# requests are `hello` and `materialize` only, and no marker is written; (d) three builds of T.C after it give the
# verdict lines, module runs (a lazy build also asks for `<module>:hashes`), messages, summary lines and final traces of
# the builds of the setting off from the same start without the command (made once per start); (e) the fake's log shows
# the fault. The rows against a record at c180a1e4 take (a) and (b) from it, and a `*-off` row also (c) and no (d).
#
# MATRIX_CELLS: a regular expression of the cell ids to run (default: all). MATRIX_JOBS: cells at once (default: the
# CPUs of the cgroup). MATRIX_VERBOSE=1 prints the log of every cell, not only of those that fail.
# A cell id is `<command>:<fault>:c<cutoff>[:<variant>]`.

readers=$(reader_commands)
MATRIX_COMMANDS=($readers "${NOBUILD_COMMANDS[@]}" "${BUILD_COMMANDS[@]}")
RC_AVAILABLE=0
if [ -f ../remoteExec/restore.sh ] && "$PYTHON" -c 'import sys; sys.exit(sys.version_info < (3, 11))' &&
    curl --help all 2> /dev/null | grep -q -- '--aws-sigv4'; then
  RC_AVAILABLE=1
fi

CELLS=()
while read -r cell; do
  if [[ $cell =~ ${MATRIX_CELLS:-.} ]]; then CELLS+=("$cell"); fi
done < <(all_cells)
test_exp "${#CELLS[@]}" -gt 0
if [ "$RC_AVAILABLE" = 0 ]; then
  for cell in "${CELLS[@]}"; do
    if needs_rc "$cell"; then
      echo "FAILURE: $cell needs the shared cache's restore (../remoteExec/restore.sh), python 3.11 and curl --aws-sigv4"
      exit 1
    fi
  done
  echo 'NOT RUN: F14 and the `rc` cells: this head has no restore from the shared cache (../remoteExec/restore.sh)'
fi

JOBS=${MATRIX_JOBS:-}
if [ -z "$JOBS" ] && [ -r /sys/fs/cgroup/cpu.max ]; then
  JOBS=$(awk '$1 != "max" { print int($1 / $2) }' /sys/fs/cgroup/cpu.max)
fi
if [ -z "$JOBS" ] && [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then
  JOBS=$(awk -v p="$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us)" '$1 > 0 { print int($1 / p) }' \
    /sys/fs/cgroup/cpu/cpu.cfs_quota_us)
fi
JOBS=${JOBS:-$(nproc)}
[ "$JOBS" -ge 1 ] || JOBS=1

# `lake serve` runs with a `lean` that marks the start of the server (`SERVE_MARK`) and then runs the real one.
( with_toolchain serve-toolchain )
SERVE_LAKE="$W/serve-toolchain/bin/lake"
rm "$W/serve-toolchain/bin/lean"
printf '%s\n' '#!/usr/bin/env bash' 'if [ "${1:-}" = --server ] && [ -n "${SERVE_MARK:-}" ]; then : > "$SERVE_MARK"; fi' \
  'exec "$REAL_LEAN" "$@"' > "$W/serve-toolchain/bin/lean"
chmod +x "$W/serve-toolchain/bin/lean"
export REAL_LEAN="$LAKE_REMOTE_EXEC_SYSROOT/bin/lean"
# A precompiled module's build loads Lake's plugin, which must be under the sysroot that the actions see.
( with_toolchain native-toolchain )
NATIVE_LAKE="$W/native-toolchain/bin/lake"
GH_DIR="$W/gh"
mkdir -p "$GH_DIR"
printf '#!/bin/sh\necho "gh $*" >> "%s"\nexit 0\n' "$W/gh.log" > "$GH_DIR/gh"
chmod +x "$GH_DIR/gh"

# run_pool FUNCTION KIND ITEM...: FUNCTION on each ITEM, JOBS at once, each in a subshell (which keeps `set -e`) with its
# log in $W/logs/KIND/<item>.log and its seconds in <item>.seconds
run_pool() {
  local func=$1 kind=$2 item name
  shift 2
  mkdir -p "$W/logs/$kind"
  for item in "$@"; do
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n || true; done
    name=${item//:/_}
    (
      start=$SECONDS
      trap 'echo "$((SECONDS - start))" > "$W/logs/'"$kind/$name"'.seconds"' EXIT
      "$func" "$item"
    ) > "$W/logs/$kind/$name.log" 2>&1 &
  done
  wait
}

groups_of() {
  local cell
  for cell in "$@"; do
    key=$(group_of "$cell")
    [ -f "$W/g/$key/ready" ] || echo "$key"
  done | sort -u
}

plain=() rc=()
for cell in "${CELLS[@]}"; do
  if needs_rc "$cell"; then rc+=("$cell"); else plain+=("$cell"); fi
done
echo "reader matrix: ${#CELLS[@]} cells, $JOBS at once"
started=$SECONDS
if [ "${#plain[@]}" -gt 0 ]; then
  mapfile -t keys < <(groups_of "${plain[@]}")
  run_pool prep_group groups "${keys[@]}"
  echo "starts: ${#keys[@]} in $((SECONDS - started)) s"
  run_pool run_cell cells "${plain[@]}"
  echo "cells: ${#plain[@]} in $((SECONDS - started)) s"
fi
if [ "${#rc[@]}" -gt 0 ]; then
  source rc/start.sh
  export LAKE_ARTIFACT_CACHE=false
  unset LAKE_RESTORE_ARTIFACTS
  for fx in chain mchain; do
    make_fixture "$fx" "$W/rc-push-$fx" u ''
    push_build "rc-push-$fx" "$W/rc-push-$fx" T.C
  done
  mapfile -t keys < <(groups_of "${rc[@]}")
  if [ "${#keys[@]}" -gt 0 ]; then run_pool prep_group groups "${keys[@]}"; fi
  run_pool run_cell cells "${rc[@]}"
  echo "rc cells: ${#rc[@]} in $((SECONDS - started)) s"
fi

failed=()
for cell in "${CELLS[@]}"; do
  name=${cell//:/_}
  result=$(cat "$W/c/$name/result" 2> /dev/null || echo ERROR)
  if [ "$result" != PASS ] || [ "${MATRIX_VERBOSE:-0}" = 1 ]; then
    echo "=== log of $cell"
    cat "$W/logs/cells/$name.log"
    if [ -f "$W/c/$name/error" ]; then echo "error: $(cat "$W/c/$name/error")"; fi
  fi
  [ "$result" = PASS ] || failed+=("$cell")
done
for log in "$W"/logs/groups/*.log; do
  key=$(basename "$log" .log)
  if [ ! -f "$W/g/$key/ready" ]; then
    echo "=== log of the start $key"
    cat "$log"
    echo "error: $(cat "$W/g/$key/error" 2> /dev/null)"
  fi
done
echo '=== records of the cells against c180a1e4'
grep -h '^BASELINE ' "$W"/logs/cells/*.log 2> /dev/null || true
echo '=== cells'
for cell in "${CELLS[@]}"; do
  name=${cell//:/_}
  result=$(cat "$W/c/$name/result" 2> /dev/null || echo ERROR)
  why=''
  if [ -f "$W/c/$name/failures" ]; then why=$(paste -sd '|' "$W/c/$name/failures"); fi
  if [ "$result" = ERROR ]; then why=$(head -n 1 "$W/c/$name/error" 2> /dev/null || true); fi
  echo "CELL $cell: $result $(cat "$W/logs/cells/$name.seconds" 2> /dev/null)s [$(cat "$W/c/$name/summary" 2> /dev/null)]${why:+ $why}"
done
echo "MATRIX: ${#CELLS[@]} cells, ${#failed[@]} failed, $((SECONDS - started)) s"
test "${#failed[@]}" = 0
