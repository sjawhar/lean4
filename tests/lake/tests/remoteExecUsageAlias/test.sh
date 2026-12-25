#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteCache/lib.sh

# The service compiles T.B; then, outside service mode, an edit of T.A that T.B does not use keeps T.B from the usage
# store, where the service compile left its entry (C4), with the `.olean` the service gave it. A keep writes no Lake
# cache mapping and queues nothing for the remote cache under T.B's new input hash, so that no cache route takes the
# kept outputs without the decision.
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
test_exp ! -e "$LAKE_CACHE_DIR/outputs/cutoff/$new.json"
"$PYTHON" - "$LAKE_CACHE_DIR/push.jsonl" "$new" <<'PY'
import json, sys
from pathlib import Path

path, new = sys.argv[1:]
rows = [json.loads(line) for line in Path(path).read_text().splitlines() if line.strip()]
assert [r for r in rows if r['target'] == 'T.A'], ('the control: T.A, compiled here, is queued', rows)
assert not [r for r in rows if r['target'] == 'T.B' and r['inputHash'] == new], rows
PY
