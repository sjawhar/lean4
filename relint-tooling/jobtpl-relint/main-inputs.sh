# main-inputs.sh: the environment of a main Job on the integration head (source it, then ./submit.sh main REV BRANCH)
TESTS_JSON=$(python3 - <<'PY'
import json
dirs = ('usageCutoffRefusals usageCutoffReads usageCutoffRawReads usageCutoff usageCutoffFacts usageCutoffOleanKeep '
        'usageCutoffCrossTree usageCutoffDigestLog usageCutoffEvalCompiles usageCutoffHashes usageCutoffLocalTrace '
        'usageCutoffObserved usageCutoffPack usageCutoffPackPaths usageCutoffRemote usageCutoffSharedDep '
        'usageCutoffSidecarRestore').split() + [f'usageCutoffCompiled/s{i}' for i in range(1, 9)] + \
       ['axiomsOnDemand', 'collectAxiomsLock', 'remoteCachePush', 'inputPathTrace', 'srcHash']
tests = [{'label': d.replace('/', '_'), 'dir': d, 'expect': 'pass'} for d in dirs]
for d in ('moduleServerTrace', 'module'):
    tests.append({'label': f'{d}-cutoff-off', 'dir': d, 'expect': 'pass'})
    tests.append({'label': f'{d}-cutoff-on', 'dir': d, 'env': {'LAKE_USAGE_CUTOFF': 'true'}, 'expect': 'pass'})
print(json.dumps(tests))
PY
)
CASE_EXPECT='rf_import_entry=pass rf_import_entry_control=pass rf_import_entries_raw=pass rf_import_entries_raw_control=pass rf_replay_filter=pass rf_replay_filter_control=pass rd_axioms_direct=pass rd_axioms_direct_control=pass rd_axioms_through=pass rd_axioms_through_control=pass'
CTEST_REGEX='^elab/(moduleUsage[A-Za-z]*|collectAxioms[A-Za-z]*|printAxiomsModule|spawnInheritFds|handleInheritable)\.lean$|^pkg/(collectAxioms|rebuild)$'
FULL=1
FULL_ALLOWED='elab/async_tcp_server_client.lean elab/async_udp_sockets.lean elab/uv_udp_truncated_datagram.lean'
TEST_PARALLEL=10
export TESTS_JSON CASE_EXPECT CTEST_REGEX FULL FULL_ALLOWED TEST_PARALLEL
