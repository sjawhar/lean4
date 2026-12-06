#!/usr/bin/env bash
# Trace, input hash and local hash agree with a clean build.
# Capture the base requests on the commit before the source keep, with this test applied and a built non-LLVM stage1
# toolchain:
#   SOURCE_KEEP_BASELINE=1 SOURCE_KEEP_REQUESTS=/absolute/path/base-requests.jsonl \
#     ctest --test-dir build/release/stage1 -R '^tests/lake/tests/sourceKeepKeys/test[.]sh$' -V
# Keep the fake's unmodified request log. Compare every argument and output name
# except the executable directory and Windows' .exe suffix. Check LLVM's extra
# argument pair and output separately before comparing with the non-LLVM capture.
source ../sourceKeep/compare.sh
BASE_REQUESTS="$PWD/base-requests.jsonl"

request_shape() {
  "$PYTHON" - "$1" "${2:-}" <<'PY'
import json
from pathlib import Path, PureWindowsPath
import sys

path = Path(sys.argv[1])
llvm = 'LLVM' in sys.argv[2]
runs = {}
for line in path.read_text().splitlines():
    row = json.loads(line)
    if row.get('method') != 'run':
        continue
    params = row['params']
    target = params['target']
    assert target not in runs, f'{path}: multiple runs of {target}'
    argv, outputs = params['argv'], params['outputs']
    assert argv and outputs, (target, argv, outputs)
    executable = PureWindowsPath(argv[0]).name
    if sys.platform in ('win32', 'cygwin', 'msys') and executable.endswith('.exe'):
        executable = executable[:-4]
    if llvm:
        bc = f"ir/test.0/{target.replace('.', '/')}.bc"
        assert argv[-5:-3] == ['-b', bc], (path, target, argv)
        assert outputs[0] == bc, (path, target, outputs)
        argv = argv[:-5] + argv[-3:]
        outputs = outputs[1:]
    runs[target] = {'argv': [executable, *argv[1:]], 'outputs': outputs}
assert set(runs) == {'T.A', 'T.B'}, f'{path}: expected T.A and T.B, got {sorted(runs)}'
print(json.dumps(runs, sort_keys=True, indent=2))
PY
}

keys_requests() {
  keep_fixture
  replace_once T/B.lean '-- red' '-- tan'
  configure_remote
  # The base requests have no usage arguments, which a service action carries with the cutoff on. Turn the cutoff off
  # here so the comparison holds.
  LAKE_USAGE_CUTOFF=0 lake_out build -v T.A
  test -s "$LIB/B.olean"
  local features
  features=$("$LAKE" env lean --features)
  request_shape "$FAKE_LOG" "$features" > "$CASE/current.json"
  if [[ $BASELINE == 1 ]]; then
    case ${SOURCE_KEEP_REQUESTS:-} in
      /*) cp -- "$FAKE_LOG" "$SOURCE_KEEP_REQUESTS" ;;
      *) echo 'H-1: SOURCE_KEEP_REQUESTS must be an absolute output path' >&2; return 2 ;;
    esac
    printf 'KEYS H-1 captured %s\n' "$SOURCE_KEEP_REQUESTS"
  else
    if [[ ! -s $BASE_REQUESTS ]]; then
      echo "H-1: missing base request fixture: $BASE_REQUESTS" >&2
      return 2
    fi
    request_shape "$BASE_REQUESTS" > "$CASE/base.json"
    check diff -u "$CASE/base.json" "$CASE/current.json"
    echo 'KEYS H-1 compared the argv and outputs for T.A and T.B'
  fi
}

keys_trace() {
  keep_fixture
  seed T.A
  replace_once T/B.lean '-- red' '-- tan'
  build_edit T.A
  check_keep
  check_no_build A
  read_record "$LIB/B" k usekey > "$CASE/kept.usekey"
  compare_fresh T.A
  check "$PYTHON" - "$LIB/B.trace" "$CASE/clean.trace" "$CASE/kept.usekey" <<'PY'
import json
from pathlib import Path
import sys

kept, fresh, key = [json.loads(Path(p).read_text()) for p in sys.argv[1:]]
for field, key_field in [('depHash', 'input'), ('localHash', 'local')]:
    print(f'KEYS H-1 {field}: incremental {kept[field]}, fresh {fresh[field]}, usekey {key[key_field]}')
    assert kept[field] == fresh[field] == key[key_field], (field, kept, fresh, key)
PY
}

run_row H-1-requests keys_requests
run_row H-1-trace keys_trace
finish_rows
