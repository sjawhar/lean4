#!/usr/bin/env bash
source ../common.sh

./clean.sh

# A module's question trace travels with its outputs in Lake's cache, as the cache artifact `qt`
# (`ModuleOutputDescrs.qtrace?`) and inside the module's archive: a restore reuses outputs only with a trace that has
# `searchFree` (C2), and the outputs' mapping names that trace by its SHA-256 (`qts`). A build whose usage store never
# held the trace, as on another machine or with another Lake cache, restores the outputs from the mapping and from the
# archive, and reuses them; a mapping whose `qts` names another trace than the one that travels restores nothing.

TEST_DIR="$(norm_path "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)")"
WORK_DIR="$TEST_DIR/work"
A="$WORK_DIR/cache-a"
B="$WORK_DIR/cache-b"
mkdir -p "$WORK_DIR"
cp -r lakefile.toml Test.lean Test "$WORK_DIR/"
cd "$WORK_DIR"
init_git
export ELAN_TOOLCHAIN=

# The seed build: Lake cache A, whose usage store holds each module's trace; `-o` packs each module's archive
LAKE_CACHE_DIR="$A" test_run build Test -o outputs.jsonl
test_exp -s outputs.jsonl
test_cmd_eq 2 bash -c "find '$A/artifacts' -name '*.qtrace' | wc -l | tr -d ' '"

# B: A's artifacts, mappings and build records, but no usage store, so no trace but the ones that travel
fresh() {
  rm -rf .lake/build "$B"
  cp -r "$A" "$B"
  rm -rf "$B/usage"
}

echo "# ROW mapping: the outputs and their trace restore from a mapping into a fresh store, and are reused"
fresh
LAKE_CACHE_DIR="$B" test_not_out 'Built Test' build Test -v
no_match_text 'not reused' produced.out
test_exp -f .lake/build/lib/lean/Test/Basic.qtrace
test_exp -f .lake/build/lib/lean/Test.qtrace
# The store took the two traces (blobs that start with the `.qtrace` magic), and the next build replays them
test_cmd_eq 2 bash -c "grep -rl '^QTRC' '$B/usage' | wc -l | tr -d ' '"
LAKE_CACHE_DIR="$B" test_not_out 'Built Test' build Test

echo "# ROW archive: the outputs and their trace restore from the archive into a fresh store, and are reused"
fresh
find "$B/artifacts" -type f ! -name '*.ltar' -delete
rm -rf "$B/outputs"
LAKE_CACHE_DIR="$B" test_run cache add outputs.jsonl
LAKE_CACHE_DIR="$B" test_not_out 'Built Test' build Test -v
match_text 'Unpacked Test.Basic' produced.out
no_match_text 'not reused' produced.out
test_exp -f .lake/build/lib/lean/Test/Basic.qtrace
LAKE_CACHE_DIR="$B" test_not_out 'Built Test' build Test

echo "# ROW named: a mapping whose qts names the other module's trace restores nothing, and each module compiles"
fresh
# Each module's mapping names the other module's trace (`qts`), while its own trace travels with it (`qt`)
test_cmd python3 - "$B/outputs" << 'EOF'
import json, os, sys
files = []
for root, _, names in os.walk(sys.argv[1]):
    for n in names:
        if n.endswith('.json'):
            p = os.path.join(root, n)
            out = json.load(open(p))
            if isinstance(out.get('data'), dict) and 'qts' in out['data']:
                files.append((p, out))
if len(files) != 2:
    sys.exit(f'expected 2 mappings with qts, found {len(files)}')
(p0, o0), (p1, o1) = files
o0['data']['qts'], o1['data']['qts'] = o1['data']['qts'], o0['data']['qts']
for p, o in files:
    json.dump(o, open(p, 'w'))
EOF
LAKE_CACHE_DIR="$B" test_out 'Built Test.Basic' build Test -v
match_text 'the question trace that came with them has SHA-256' produced.out

echo "# ROW tampered: a qt artifact whose bytes changed (its header still decodes) restores nothing"
fresh
# The cache's artifacts are read-only; B is a copy, so making its traces writable changes nothing of A's
for f in $(find "$B/artifacts" -name '*.qtrace'); do chmod u+w "$f"; printf 'x' >> "$f"; done
LAKE_CACHE_DIR="$B" test_out 'Built Test.Basic' build Test -v
no_match_text 'Unpacked Test.Basic' produced.out
