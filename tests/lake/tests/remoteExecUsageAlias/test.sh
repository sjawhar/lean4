#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
source ../remoteCache/lib.sh

# The service compiles T.B; then, outside service mode, an edit of T.A that T.B does not use keeps T.B from the usage
# store, where the service compile left its entry (C4), with the `.olean` the service gave it. The keep publishes the
# kept outputs under T.B's new input hash as a compile does (task 1.14): a Lake cache mapping and a line in the remote
# cache's queue, each with the keep's control generation (`usageKeep`), which a build of another generation takes as
# stale.
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
export LAKE_CACHE_DIR="$W/alias-cache"
tree="$W/alias"
make_chain "$tree"
remote_build service "$tree" T.B
test_cmd_eq $'executed T.A\nexecuted T.B' remote_results service
stem="$tree/$OUT/B"
compiled=$(dep_hash "$stem.trace")
cp "$stem.olean" "$W/original.olean"
unused_edit "$tree"
export LAKE_REMOTE_CACHE=ok LAKE_REMOTE_CACHE_QUEUE=true LAKE_REMOTE_CACHE_CLAIMS=false
build_at writer "$tree" -v T.B
match_text 'Replayed T.B' "$W/writer.out"
test_cmd usage_kept "$(decisions writer)" T.B
test_cmd usage_trace_kept "$stem.trace"
new=$(dep_hash "$stem.trace")
test_exp "$new" != "$compiled"
test_cmd cmp "$W/original.olean" "$stem.olean"
kept_mapping "$LAKE_CACHE_DIR" "$tree" T.B
"$PYTHON" - "$LAKE_CACHE_DIR/push.jsonl" "$new" "$stem.trace" <<'PY'
import json, sys
from pathlib import Path

path, new, trace = sys.argv[1:]
keep = json.loads(Path(trace).read_text())['usageKeep']
rows = [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]
assert [r for r in rows if r['target'] == 'T.A' and 'usageKeep' not in r], ('the control: T.A, compiled here', rows)
kept = [r for r in rows if r['target'] == 'T.B' and r['inputHash'] == new]
assert len(kept) == 1 and kept[0].get('usageKeep') == keep, (kept, keep)
PY
