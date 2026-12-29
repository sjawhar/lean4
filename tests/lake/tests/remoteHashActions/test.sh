#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# With LAKE_REMOTE_EXEC_LAZY=1 Lake takes the Lake hashes of a module's held outputs from a hash action on the build
# service (`<module>:hashes`, mnemonic `LakeHash`; the service is ../remoteExec/fake_lean_remote.py). Each worker run of
# one counts in the build summary's `other actions` and writes a `hash` line to LAKE_REMOTE_EXEC_LOG; an answer from
# the action cache counts and writes nothing.
#
#   fresh: a lazy build of T.C: the worker runs the hash actions of T.A, T.B and T.C
#   cached: the same build in another tree, with fresh's action cache, which answers all three
#   timeout: as fresh with a service of its own, which ends T.A's hash action at its deadline (FAKE_TIMEOUT_TARGET):
#     a `timeout` line, counted; Lake then fetches and hashes T.A's outputs itself
#   eager: as fresh without LAKE_REMOTE_EXEC_LAZY: no hash action, no count
#
# HASH_CASES selects cases (default: all of them); cached runs fresh first.
read -ra CASES <<< "${HASH_CASES:-fresh cached timeout eager}"
selected() { [[ " ${CASES[*]} " == *" $1 "* ]]; }

# hash_rows LABEL: `<result> <target>` of each `hash` line of build LABEL's LAKE_REMOTE_EXEC_LOG, in target order
hash_rows() {
  "$PYTHON" - "$W/$1.jsonl" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
rows = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
for r in sorted(rows, key=lambda r: (r['target'], r['result'])):
    if r['kind'] == 'hash':
        print(r['result'], r['target'])
PY
}
# hash_answers LABEL: `<target> cached|ran|<code>` of each answer of a hash action in build LABEL, in target order
hash_answers() {
  "$PYTHON" - "$W/$1.requests" <<'PY'
import json, sys
out = []
for r in map(json.loads, open(sys.argv[1])):
    if r.get('answer') == 'run':
        if 'error' in r:
            out.append(f"{r['target']} {r['error']['code']}")
        else:
            out.append(f"{r['target']} {'cached' if r['result'].get('cached') else 'ran'}")
print('\n'.join(sorted(out)))
PY
}
# other LABEL: `<cached> <executed> <local>` of the `other actions` of build LABEL's summary
other() { sed -n 's/.*other actions: \([0-9]*\) cached, \([0-9]*\) executed, \([0-9]*\) local.*/\1 \2 \3/p' "$W/$1.out"; }

if selected fresh || selected cached; then
  new_chain fresh
  LAKE_REMOTE_EXEC_LAZY=1 remote_build fresh "$W/fresh" T.C
  # The instrument: the service's own log shows the three runs
  test_cmd_eq $'T.A:hashes ran\nT.B:hashes ran\nT.C:hashes ran' hash_answers fresh
  if selected fresh; then
    test_cmd_eq $'executed T.A:hashes\nexecuted T.B:hashes\nexecuted T.C:hashes' hash_rows fresh
    test_cmd_eq '0 3 0' other fresh
  fi
fi

if selected cached; then
  new_chain cached
  LAKE_REMOTE_EXEC_LAZY=1 remote_build cached "$W/cached" T.C
  test_cmd_eq $'T.A:hashes cached\nT.B:hashes cached\nT.C:hashes cached' hash_answers cached
  test_cmd_eq '' hash_rows cached
  test_cmd_eq '0 0 0' other cached
fi

if selected timeout; then
  new_chain timeout
  FAKE_CAS="$W/timeout-cas" FAKE_TIMEOUT_TARGET=T.A:hashes LAKE_REMOTE_EXEC_LAZY=1 remote_build timeout "$W/timeout" T.C
  test_cmd_eq $'T.A:hashes TIMEOUT\nT.B:hashes ran\nT.C:hashes ran' hash_answers timeout
  test_cmd_eq $'timeout T.A:hashes\nexecuted T.B:hashes\nexecuted T.C:hashes' hash_rows timeout
  test_cmd_eq '0 3 0' other timeout
fi

if selected eager; then
  new_chain eager
  FAKE_CAS="$W/eager-cas" LAKE_REMOTE_EXEC_LAZY=0 remote_build eager "$W/eager" T.C
  test_cmd_eq '' hash_answers eager
  test_cmd_eq '' hash_rows eager
  test_cmd_eq '0 0 0' other eager
fi
