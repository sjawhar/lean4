#!/usr/bin/env bash
source ../common.sh

# The hashes of the outputs that a lazy build leaves with the build service come from actions of their own
# (`<target>:hashes`). Lake's summary line and LAKE_REMOTE_EXEC_LOG count and log each one that the service ran for the
# build, as they do its other actions: in `other actions`, with a `hash` row that is `executed`, or `timeout` for a run
# past its deadline. A cached answer counts nowhere. An answer whose result streams the client could not fetch is
# `unknown`: neither cached nor executed, it is counted on a line of its own.
#
# The build service is the worker of ../remoteExec behind the reclient tools that Lake starts
# (../remoteExecPromotedReplay/client.py), which write the status of each action to REWRAPPER_STATUS_LOG.
./clean.sh
W="$PWD/work"
mkdir -p "$W"
"${PYTHON:-python3}" ../remoteExecPromotedReplay/client.py --install "$W/tools"
export LAKE_REMOTE_EXEC_RECLIENT_DIR="$W/tools"
unset LAKE_REMOTE_EXEC_CLIENT LAKE_REMOTE_EXEC_LAUNCHER LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR LAKE_USAGE_CUTOFF
unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS FAKE_TIMEOUT_TARGET STREAM_LOST_TARGET
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"
export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LAZY=1 LAKE_REMOTE_EXEC_FALLBACK=fail

MODULES="P P.A P.B"
# build NAME CAS: a lazy build of the library P (P imports P.B, which imports P.A) and its static library, in the tree
# NAME, with a Lake cache of its own and the service's store CAS. NAME.jsonl is its LAKE_REMOTE_EXEC_LOG, NAME.status
# the actions' statuses, NAME.out its output.
build() {
  local t="$W/$1"
  mkdir -p "$t/P"
  printf 'name = "hashes"\n[[lean_lib]]\nname = "P"\n' > "$t/lakefile.toml"
  printf 'def a : Nat := 1\n' > "$t/P/A.lean"
  printf 'import P.A\ndef b : Nat := a + 1\n' > "$t/P/B.lean"
  printf 'import P.B\ndef p : Nat := b\n' > "$t/P.lean"
  local rc=0
  LAKE_CACHE_DIR="$t.cache" FAKE_CAS="$W/$2" LAKE_REMOTE_EXEC_LOG="$t.jsonl" REWRAPPER_STATUS_LOG="$t.status" \
    lake_out -d "$t" build P P:static || rc=$?
  cp produced.out "$t.out"
  return $rc
}
# statuses NAME KIND STATUS: the number of NAME's actions with STATUS (SUCCESS, CACHE_HIT, TIMEOUT, REMOTE_ERROR) of
# KIND: `hash` (`<target>:hashes`), `lean` (a module) or `other` (the rest)
statuses() {
  awk -F'\t' -v kind="$2" -v status="$3" -v mods=" $MODULES " '
    { k = $1 ~ /:hashes$/ ? "hash" : index(mods, " " $1 " ") ? "lean" : "other" }
    k == kind && $2 == status { n++ } END { print n + 0 }' "$W/$1.status"
}
# rows NAME KIND RESULT [TARGET]: the number of rows of NAME's log of KIND (`other`: neither `lean` nor `hash`) with
# RESULT, for the target TARGET if given
rows() {
  "${PYTHON:-python3}" -c '
import json, sys
log, kind, result, target = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
n = 0
for line in open(log):
    r = json.loads(line)
    k = r["kind"] if r["kind"] in ("lean", "hash") else "other"
    n += k == kind and r["result"] == result and (not target or r["target"] == target[0])
print(n)' "$W/$1.jsonl" "${@:2}"
}
# summary NAME: the counts of NAME's `other actions`: `<cached> <executed> <local>`
summary() {
  sed -n 's/.*; other actions: \([0-9]*\) cached, \([0-9]*\) executed, \([0-9]*\) local$/\1 \2 \3/p' "$W/$1.out"
}

# HASH_CASES selects cases (default: all of them). `cached` reuses the store of `fresh`, whose build always runs.
read -ra CASES <<< "${HASH_CASES:-fresh cached timeout lost}"
selected() { [[ " ${CASES[*]} " == *" $1 "* ]]; }

# A first build on an empty store runs every action: one hash action for each module, and one for each object file
build fresh cas
hashes=$(statuses fresh hash SUCCESS)
test_exp "$hashes" -ge 3
if selected fresh; then
  test_cmd_eq 0 statuses fresh hash CACHE_HIT
  test_cmd_eq "$hashes" rows fresh hash executed
  test_cmd_eq "$(statuses fresh lean SUCCESS)" rows fresh lean executed
  test_cmd_eq "0 $(($(statuses fresh other SUCCESS) + hashes)) 0" summary fresh
  no_match_text 'unknown hash actions' "$W/fresh.out"
fi

# A second tree with the same sources and another Lake cache gets cached answers from the service, hash actions
# included: these count nowhere
if selected cached; then
  build cached cas
  test_cmd_eq "$hashes" statuses cached hash CACHE_HIT
  test_cmd_eq 0 statuses cached hash SUCCESS
  test_cmd_eq 0 rows cached hash executed
  test_cmd_eq 0 rows cached hash cached
  test_cmd_eq "$(statuses cached other CACHE_HIT) 0 0" summary cached
fi

# The hash action of P.A runs past its deadline on a new store: its row is `timeout`, and it counts as executed. Lake
# then reads P.A's files to hash them itself.
if selected timeout; then
  FAKE_TIMEOUT_TARGET=P.A:hashes build timeout cas-timeout
  test_cmd_eq 1 statuses timeout hash TIMEOUT
  test_cmd_eq 1 rows timeout hash timeout P.A:hashes
  test_cmd_eq "$(statuses timeout hash SUCCESS)" rows timeout hash executed
  test_cmd_eq "0 $(($(statuses timeout other SUCCESS) + $(statuses timeout hash SUCCESS) + 1)) 0" summary timeout
fi

# The client cannot fetch the streams of P.A's hash action on a new store: its row is `unknown`, it counts as neither
# cached nor executed, and a line of the summary counts it. The build fails as before, as Lake has no hashes for P.A.
if selected lost; then
  STREAM_LOST_TARGET=P.A:hashes build lost cas-lost || true
  test_cmd_eq 1 statuses lost hash REMOTE_ERROR
  test_cmd_eq 1 rows lost hash unknown P.A:hashes
  test_cmd_eq "$(statuses lost hash SUCCESS)" rows lost hash executed
  match_text 'lake: unknown hash actions: 1' "$W/lost.out"
  test_cmd_eq "0 $(($(statuses lost other SUCCESS) + $(statuses lost hash SUCCESS))) 0" summary lost
fi
