# v5-inputs.sh: the environment of a main Job on release integration v5 (v4 with the seal-breach fix) (source it, then ./submit.sh main REV BRANCH).
# v2's suite (main-inputs.sh), #24's and #31's Lake suites, c-cover's 62 named tests and the seal tests of c7059a4e54
# (CTEST_REGEX), and Lean's full suite.
TESTS_JSON=$(python3 - <<'PY'
import json
dirs = ('usageCutoffRefusals usageCutoffReads usageCutoffRawReads usageCutoff usageCutoffFacts usageCutoffOleanKeep '
        'usageCutoffCrossTree usageCutoffDigestLog usageCutoffEvalCompiles usageCutoffHashes usageCutoffLocalTrace '
        'usageCutoffObserved usageCutoffPack usageCutoffPackPaths usageCutoffRemote usageCutoffSharedDep '
        'usageCutoffSidecarRestore noopOutputs orderedTagImported').split() + \
       [f'usageCutoffCompiled/s{i}' for i in range(1, 9)] + \
       ['remoteCachePush', 'inputPathTrace', 'srcHash', 'usageCutoffSealedReader', 'r24ImportCallback'] + \
       ('remoteExec remoteExecStamp remoteExecStampSound remoteExecUsageAlias remoteExecUsageDeclared '
        'remoteExecUsageKeep remoteExecUsageLog remoteExecUsageNoKeep remoteExecUsagePrecompiled '
        'remoteExecUsagePromoted remoteExecUsageRecords remoteExecUsageRecordsCached remoteExecUsageSource '
        'remoteExecUsageSourceLocal').split()
tests = [{'label': d.replace('/', '_'), 'dir': d, 'expect': 'pass'} for d in dirs]
for d in ('moduleServerTrace', 'module'):
    tests.append({'label': f'{d}-cutoff-off', 'dir': d, 'expect': 'pass'})
    tests.append({'label': f'{d}-cutoff-on', 'dir': d, 'env': {'LAKE_USAGE_CUTOFF': 'true'}, 'expect': 'pass'})
print(json.dumps(tests))
PY
)
CASE_EXPECT='rf_import_entry=pass rf_import_entry_control=pass rf_import_entries_raw=pass rf_import_entries_raw_control=pass rf_replay_filter=pass rf_replay_filter_control=pass rd_axioms_direct=pass rd_axioms_direct_control=pass rd_axioms_through=pass rd_axioms_through_control=pass'
# c-cover's 62 named tests (selected-tests.txt of linux2693-r24-port-build-5gn7t-jh845), c7059a4e54's
# elab/sealedDataSeal.lean, and v2's regex
CTEST_REGEX=$(python3 - <<'PY'
import re
names = open('/work/jobtpl-relint/c-cover-selected-tests-v5.txt').read().split() + ['elab/sealedDataSeal.lean']
alts = '|'.join(re.escape(n) for n in names)
print(f'^({alts})$|^elab/(moduleUsage[A-Za-z]*|collectAxioms[A-Za-z]*|printAxiomsModule|spawnInheritFds|handleInheritable)\\.lean$|^pkg/(collectAxioms|rebuild)$')
PY
)
FULL=1
FULL_ALLOWED='elab/async_tcp_server_client.lean elab/async_udp_sockets.lean elab/uv_udp_truncated_datagram.lean'
TEST_PARALLEL=10
export TESTS_JSON CASE_EXPECT CTEST_REGEX FULL FULL_ALLOWED TEST_PARALLEL
