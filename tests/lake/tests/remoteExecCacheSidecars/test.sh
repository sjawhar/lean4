#!/usr/bin/env bash
source ../common.sh
./clean.sh
HERE=$(pwd)
W="$HERE/work"
mkdir -p "$W/seed/T" "$W/readonly/T"
printf 'name = "sidecars"\n[[lean_lib]]\nname = "T"\n' > "$W/seed/lakefile.toml"
printf '/-! A dependency for service-cache sidecar tests. -/\ndef m : Nat := 1\n' > "$W/seed/T/M.lean"
printf 'import T.M\n/-! A cached user of the dependency. -/\ndef d : Nat := m + 1\n' > "$W/seed/T/D.lean"
cp "$W/seed/lakefile.toml" "$W/readonly/"
cp "$W/seed/T/"*.lean "$W/readonly/T/"
export LAKE_CACHE_DIR="$W/cache"
LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true test_run -d "$W/seed" build T.D
B="$W/seed/.lake/build/lib/lean/T"
# Each compile writes its question trace and contribution record beside its outputs
for f in M.qtrace M.qcontrib D.qtrace D.qcontrib; do test_exp -s "$B/$f"; done
cp "$B/D.olean" "$W/D.olean"
MAP=$(python3 - "$B/D.trace" "$LAKE_CACHE_DIR" <<'PY'
import json, pathlib, sys
trace = json.loads(pathlib.Path(sys.argv[1]).read_text())
print(pathlib.Path(sys.argv[2])/'outputs/sidecars'/f"{trace['depHash']}.json")
PY
)
test_exp -f "$MAP"
cp "$MAP" "$W/mapping-before.json"
python3 - "$MAP" <<'PY'
import json, sys
mapping = json.load(open(sys.argv[1]))['data']
assert not any(key in mapping for key in ('p', 'u', 'v', 'k')), mapping
PY
export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail
export LAKE_REMOTE_EXEC_CLIENT="$HERE/../remoteExec/fake_lean_remote.py"
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)" FAKE_CAS="$W/cas"

# Force the trace-based cache path. The service does not answer, so only a restore builds the tree.
rm "$B/D.olean"
LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=false FAKE_UNREACHABLE=1 FAKE_LOG="$W/writable.log" \
  test_out '0 cached (0 from manifest), 0 executed, 0 local;' -d "$W/seed" build T.D
python3 - "$W/mapping-before.json" "$MAP" <<'PY'
import json, sys
before, after = [json.load(open(path))['data'] for path in sys.argv[1:]]
assert after == before, (before, after)
PY

# A read-only cache restores all artifacts to the tree even when restoreAllArtifacts is false. The service does not
# answer, so the step reaches the restore.
env -u LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS=false FAKE_UNREACHABLE=1 FAKE_LOG="$W/readonly.log" \
  "$LAKE" -d "$W/readonly" build T.D > "$W/readonly.out" 2>&1
cat "$W/readonly.out"
match_text '0 cached (0 from manifest), 0 executed, 0 local;' "$W/readonly.out"
for f in M.olean D.olean D.ilean; do
  test_exp -f "$W/readonly/.lake/build/lib/lean/T/$f"
done
test_cmd cmp "$W/D.olean" "$W/readonly/.lake/build/lib/lean/T/D.olean"
python3 - "$W/writable.log" "$W/readonly.log" <<'PY'
import json, sys
for path in sys.argv[1:]:
    rows = [json.loads(line) for line in open(path) if line.strip()]
    assert [row['method'] for row in rows if 'method' in row] == ['hello'], (path, rows)
PY

# The writable restore above deliberately left ordinary outputs in the cache.
unset LAKE_REMOTE_EXEC
LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  test_not_out 'Built T.D' -d "$W/seed" build T.D
test_exp -f "$B/D.olean"

# With T.D's question records gone from the tree, an edit of T.M that T.D does not use keeps T.D from the usage store
# (C4), which holds the entry of its compile, and the keep puts the records back.
rm -f "$B/D.qtrace" "$B/D.qcontrib"
printf '/-! A dependency for service-cache sidecar tests. -/\ndef m : Nat := 1\ndef unused : Nat := 2\n' > "$W/seed/T/M.lean"
LAKE_USAGE_DECISIONS="$W/keep.decisions.jsonl" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  lake_out -d "$W/seed" build -v T.D
match_text 'Built T.M' produced.out
match_text 'Replayed T.D' produced.out
no_match_text 'Built T.D' produced.out
test_cmd usage_kept "$W/keep.decisions.jsonl" T.D
for f in D.qtrace D.qcontrib; do test_exp -s "$B/$f"; done
