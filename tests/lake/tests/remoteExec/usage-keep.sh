# Assertions for fixtures driven by usage-cutoff.sh.

remote_status() {
  local want=$1 status=0
  shift
  remote_build "$@" || status=$?
  test_exp "$status" = "$want"
}

hello_only() {
  "$PYTHON" - "$W/$1.requests" "${2:-required}" <<'PY'
import json, sys
from pathlib import Path

path, mode = Path(sys.argv[1]), sys.argv[2]
rows = [json.loads(s) for s in path.read_text().splitlines()] if path.exists() else []
work = [r for r in rows if r.get('method') in ('run', 'materialize', 'digest')]
assert not work, (path, work)
probes = [r for r in rows if r.get('answer') == 'hello' or r.get('method') == 'hello']
assert probes or mode == 'optional', f'UNKNOWN: no revision probe in {path}'
PY
}

# assert_kept LABEL TREE MOD SEED_OLEAN: the build LABEL (`build_at`) kept MOD of TREE: its decision keeps an entry, its
# trace is a keep's (`usageKeep`), its `.olean` holds the bytes of SEED_OLEAN, the compile whose entry it kept, and, when
# the build logged lines (LAKE_REMOTE_EXEC_LOG), MOD's line is `kept` with no exit code.
assert_kept() {
  local label=$1 tree=$2 mod=$3 seed=$4 stem
  stem="$tree/$OUT/$(echo "${3#T.}" | tr . /)"
  test_cmd usage_kept "$(decisions "$label")" "$mod"
  test_cmd usage_trace_kept "$stem.trace"
  test_cmd cmp "$seed" "$stem.olean"
  if [ -f "$W/$label.jsonl" ]; then
    "$PYTHON" - "$W/$label.jsonl" "$mod" <<'PY'
import json, sys
row, = (r for r in map(json.loads, open(sys.argv[1]).read().splitlines()) if (r['kind'], r['target']) == ('lean', sys.argv[2]))
assert row['result'] == 'kept' and row['exitCode'] is None, row
PY
  fi
}

# clean_compare LABEL TREE MOD...: each MOD of TREE (package `cutoff`, library `T`) has the `.olean` and `.ilean` that
# a clean local build of TREE's sources gives, in $W/LABEL-clean with a Lake cache of its own: a keep's outputs are
# accepted only when they equal a fresh compile's.
clean_compare() {
  local label=$1 tree=$2 clean="$W/$1-clean" mod rel ext
  shift 2
  rm -rf "$clean" "$clean.cache"
  mkdir -p "$clean"
  cp "$tree/lakefile.toml" "$clean/"
  cp -r "$tree/T" "$clean/"
  (unset LAKE_REMOTE_EXEC; LAKE_CACHE_DIR="$clean.cache" LAKE_ARTIFACT_CACHE=false build_at "$label-clean" "$clean" "$@")
  for mod in "$@"; do
    rel=$(echo "$mod" | tr . /)
    for ext in olean ilean; do
      test_cmd cmp "$clean/.lake/build/lib/lean/$rel.$ext" "$tree/.lake/build/lib/lean/$rel.$ext"
    done
  done
}

# entry_binds STORE TREE MOD: an entry of MOD in the usage store STORE binds TREE's `.qtrace`, `.qcontrib` and `.olean`
# of MOD as they are now (C4).
entry_binds() {
  "$PYTHON" - "$1" "$2/.lake/build/lib/lean/$(echo "$3" | tr . /)" "$3" <<'PY'
import hashlib, json, os, sys
store, stem, mod = sys.argv[1:]
sha = lambda ext: hashlib.sha256(open(f'{stem}.{ext}', 'rb').read()).hexdigest()
want = {'trace': sha('qtrace'), 'contrib': sha('qcontrib'), 'olean': sha('olean')}
idx = os.path.join(store, 'idx')
assert os.path.isdir(idx), f'UNKNOWN: {store} has no idx directory'
for listing in os.listdir(idx):
    if '.tmp.' in listing:
        continue
    for name in json.load(open(os.path.join(idx, listing))):
        e = json.load(open(os.path.join(store, 'cas', name)))
        if e['module'] == mod and {'trace': e['trace'], 'contrib': e['contrib'], 'olean': e['outputs']['olean']} == want:
            sys.exit(0)
sys.exit(f'no entry of {mod} in {store} binds {want}')
PY
}

# kept_mapping CACHE TREE MOD: the keep of MOD in TREE published its outputs by input hash, as a compile does (task
# 1.14, `Module.publishKept`): the Lake cache CACHE maps the input hash of MOD's kept trace to the outputs that trace
# describes, with the keep's control generation (`usageKeep`, C4) and no service record, and the cache's artifact of
# the `.olean` holds TREE's bytes. Fails, printing UNKNOWN, when MOD's trace is not a keep's.
kept_mapping() {
  echo "? kept_mapping $3 ($1)"
  "$PYTHON" - "$1" "$2/.lake/build/lib/lean/$(echo "$3" | tr . /)" <<'PY'
import json, os, sys
cache, stem = sys.argv[1:]
trace = json.load(open(f'{stem}.trace'))
if 'usageKeep' not in trace:
    sys.exit(f'UNKNOWN: {stem}.trace is not the trace of a keep')
path = os.path.join(cache, 'outputs', 'cutoff', f"{trace['depHash']}.json")
if not os.path.isfile(path):
    sys.exit(f'no mapping of the kept input hash: {path}')
mapping = json.load(open(path))
assert mapping.get('usageKeep') == trace['usageKeep'], (mapping.get('usageKeep'), trace['usageKeep'])
assert mapping.get('remote') is None, mapping
outputs = lambda d: {k: v for k, v in d.items() if k != 'l'}
assert outputs(mapping['data']) == outputs(trace['outputs']), (mapping['data'], trace['outputs'])
art = os.path.join(cache, 'artifacts', mapping['data']['o'][0])
assert open(art, 'rb').read() == open(f'{stem}.olean', 'rb').read(), (art, f'{stem}.olean')
print(f"{path}: the kept outputs, generation {mapping['usageKeep']['generation']}")
PY
}
