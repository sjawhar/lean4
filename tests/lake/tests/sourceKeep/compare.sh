#!/usr/bin/env bash
# Shared fixture and same-path build assertions.
SOURCE_KEEP_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SOURCE_KEEP_DIR/../common.sh"

export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_KEEP=true LAKE_USAGE_CUTOFF_TRACE=1
export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
unset LAKE_REMOTE_EXEC LAKE_REMOTE_EXEC_LOG
BASELINE=${SOURCE_KEEP_BASELINE:-0}
# `SOURCE_KEEP_SERVICE=1` runs every row through the fake build service, with `LAKE_REMOTE_EXEC_LAZY` as set.
SERVICE=${SOURCE_KEEP_SERVICE:-0}
PYTHON=${PYTHON:-python3}
REMOTE_DIR="$SOURCE_KEEP_DIR/../remoteExec"
LIB=.lake/build/lib/lean/T
mkdir -p work
SUITE=$(mktemp -d "$PWD/work/source-keep.XXXXXXXX")
trap 'rm -rf -- "$SUITE"' EXIT

# Do not invoke the row in an `if`: Bash would disable errexit inside it.
run_row() {
  local name=$1 status
  shift
  set +e
  (
    set -eE
    trap 'printf "INVALID FIXTURE %s: %s:%s (exit %s): %s\n" "$ROW" "${BASH_SOURCE[0]}" "$LINENO" "$?" "$BASH_COMMAND" >&2; exit 2' ERR
    ROW=$name
    FAILED=0
    BASELINE_MISSES=0
    echo "=== $ROW"
    CASE="$SUITE/$ROW"
    mkdir -p "$CASE/pkg/T"
    cd "$CASE/pkg"
    export LAKE_CACHE_DIR="$CASE/cache"
    if [[ $SERVICE == 1 ]]; then configure_remote; fi
    printf 'name = "test"\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
    "$@"
    if ((FAILED)); then echo "FAIL $ROW"; exit 1; fi
    if ((BASELINE_MISSES)); then echo "BASELINE FAIL $ROW"; exit 1; fi
    echo "PASS $ROW"
  )
  status=$?
  set -e
  if ((status)); then FAILURES+=("$name:$status"); fi
}
FAILURES=()
run_stamp_row() {
  if [[ $OS == Windows_NT ]]; then
    echo "SKIP $1: source stamps are unavailable on Windows"
  else
    run_row "$@"
  fi
}

finish_rows() {
  if ((${#FAILURES[@]})); then
    printf 'Failed rows (1: assertion, 2: invalid fixture): %s\n' "${FAILURES[*]}"
    return 1
  fi
}

check() {
  if ! "$@"; then
    printf 'ASSERTION FAILED %s: %s\n' "$ROW" "$*" >&2
    FAILED=1
  fi
}

# For a row whose fixture acts on the local compile. The service compiles elsewhere.
local_row() {
  if [[ $SERVICE == 1 ]]; then
    echo "SKIP $ROW in service mode: $1"
    exit 0
  fi
}

# Whether the build service holds outputs until a reader needs them (`LAKE_REMOTE_EXEC_LAZY`).
lazy_service() {
  [[ -n ${LAKE_REMOTE_EXEC:-} ]] || return 1
  case $(printf '%s' "${LAKE_REMOTE_EXEC_LAZY:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]') in
    1|y|yes|t|true|on) ;;
    *) return 1 ;;
  esac
}

# With lazy service outputs, fetches every output the service holds for the tree's traced modules (`lake pack` reads
# them all), so that a comparison reads their bytes.
fetch_held() {
  lazy_service || return 0
  lake_out pack "$CASE/held.tgz" && rm -f -- "$CASE/held.tgz"
}

# The clean build's own Lake cache and, in service mode, its own action cache, which has no result of the edits.
fresh_env() {
  export LAKE_CACHE_DIR="$CASE/fresh-cache" LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
  if [[ -n ${LAKE_REMOTE_EXEC:-} ]]; then export FAKE_CAS="$CASE/fresh-cas" FAKE_LOG="$CASE/fresh.requests"; fi
}

fresh_build() { ( fresh_env; lake_out build "$@" ); }

fresh_fetch_held() { ( fresh_env; fetch_held ); }

# `fetch_held` in the tree at DIR.
fetch_held_in() { ( cd -- "$1" && fetch_held ); }

seed() {
  lake_out build -v "$@"
  cp produced.out "$CASE/seed.log"
  match_text 'Built T.B' "$CASE/seed.log"
  if lazy_service && [[ ! -e $LIB/B.olean ]]; then
    # The service still holds B's `.olean` when no reader needed it (with no usage cutoff). As `held_only`
    # (../remoteExec/lazy.sh) checks, B's trace then records it as a service output and the tree has no copy.
    test ! -e "$LIB/B.olean.hash"
    "$PYTHON" - "$LIB/B.trace" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    assert json.load(f)['remote']['outputs']['olean']['digest'], sys.argv[1]
PY
  else
    test -s "$LIB/B.olean"
  fi
}

build_edit() {
  BUILD_RC=0
  lake_out build -v "$@" || BUILD_RC=$?
  cp produced.out "$CASE/edit.log"
}

check_action() {
  local action=$1 mod=${2:-B}
  check match_pat "(${action}) T\\.${mod}([ :()]|$)" "$CASE/edit.log"
}

check_no_build() {
  check no_match_pat "Built T\\.$1([ :()]|$)" "$CASE/edit.log"
}

check_verdict() {
  local reason=$1
  if [[ $BASELINE != 1 && $OS != Windows_NT ]]; then
    check match_pat "source keep: decision T\\.B (${reason})([[:space:]:),]|$)" "$CASE/edit.log"
  fi
}

check_keep() {
  # Windows has no source stamp, so an equal-width edit must compile the module.
  if [[ $OS == Windows_NT ]]; then
    check test "$BUILD_RC" = 0
    check_action Built
    return
  fi
  if [[ $BASELINE == 1 && $BUILD_RC == 0 ]] && grep -qE 'Built T\.B([ :()]|$)' "$CASE/edit.log"; then
    echo "EXPECTED BASELINE FAILURE $ROW: T.B built instead of replaying"
    BASELINE_MISSES=1
  else
    check_action Replayed
    check_no_build B
  fi
  check_verdict kept
}

replace_once() {
  "$PYTHON" - "$@" <<'PY'
from pathlib import Path
import sys

p = Path(sys.argv[1])
old, new = (s.encode() for s in sys.argv[2:])
data = p.read_bytes()
assert data.count(old) == 1, (p, old, data.count(old))
p.write_bytes(data.replace(old, new))
PY
}

# The common K-1 fixture (also used by H-1 and SR). The log is an observable output.
keep_fixture() {
  printf '%s\n' '/-! Source-only rebuilds. -/' 'def first := 3' '-- red' \
    'def answer := first + 4' '#eval IO.println "B-log: seven"' > T/B.lean
  printf '%s\n' 'import T.B' '/-! Use the edited module. -/' 'def result := answer' > T/A.lean
  printf '%s\n' 'import T.A' '/-! Observe the built importer. -/' '#eval IO.println result' > Check.lean
}

read_record() {
  local stem=$1 part=$2 extension=$3
  if [[ -f $stem.$extension ]]; then
    cat -- "$stem.$extension"
  else
    usepack_part "$stem.usepack" "$part"
  fi
}

json_field() {
  "$PYTHON" -c 'import json,sys; print(json.loads(sys.stdin.read())[sys.argv[1]])' "$1"
}

observe() {
  "$LAKE" env lean Check.lean > "$1" 2>&1
}

source_kept() {
  local log=$1 mod=$2
  grep -qE -- "source keep: decision ${mod//./\\.} kept([[:space:]:),]|$)" "$log"
}

import_cutoff_action() {
  local log=$1 mod=$2 line
  local job="^[^[]*\\[[0-9]+/[0-9]+\\] (Built|Replayed) ${mod//./\\.}([ ()]|$)"
  grep -Fxq -- "trace: usage cutoff: decision $mod" "$log" || return 1
  if source_kept "$log" "$mod"; then return 1; fi
  line=$(grep -E -- "$job" "$log") || return 1
  [[ $line != *$'\n'* && $line =~ $job ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# Both histories see the same source edit and build at the original path.
# Compare the compiler outputs regardless of the action Lake chose for the importer.
repeat_import_cutoff() {
  local edit=$1
  shift
  local mod=$1 build=.lake/build kept="$CASE/kept" fresh="$CASE/fresh"
  local history log incremental_action clean_action retained_importer=
  "$edit"
  for history in incremental clean; do
    log="$CASE/repeat-$history.log"
    if [[ $history == clean ]]; then
      check fetch_held
      mv -- "$build" "$kept"
      mv -- "$fresh" "$build"
      check fresh_build -v "$@"
    else
      check lake_out build -v "$@"
    fi
    cp produced.out "$log"
    check match_pat 'Built T\.B([ :()]|$)' "$log"
  done
  check fresh_fetch_held
  incremental_action=$(import_cutoff_action "$CASE/repeat-incremental.log" "$mod") || incremental_action=
  clean_action=$(import_cutoff_action "$CASE/repeat-clean.log" "$mod") || clean_action=
  check test -n "$incremental_action"
  check test "$incremental_action" = "$clean_action"
  printf 'IMPORT CUTOFF %s %s repeat: incremental=%s clean=%s\n' \
    "$ROW" "$mod" "$incremental_action" "$clean_action"
  if [[ $incremental_action == Replayed && $clean_action == Replayed ]]; then retained_importer=$mod; fi
  compare_outputs "$kept" "$build" 0 "$CASE/repeat-incremental.log" "$retained_importer"
  mv -- "$build" "$fresh"
  mv -- "$kept" "$build"
}

# Move only the build tree, not source files: paths and mtimes must stay identical.
# Use a separate, empty cache so a precompiled dependency also has to build again.
# Optional environment overrides for the scratch build are inherited from the row.
# --repeat-import-cutoff EDIT requires the first target to replay via the import
# cutoff, then applies EDIT once to compare both histories after a further change.
compare_fresh() {
  local incremental=$BUILD_RC clean=0
  local build=.lake/build kept="$CASE/kept"
  local repeat_edit= initial_action retained_importer=
  if [[ $1 == --repeat-import-cutoff ]]; then
    repeat_edit=$2
    shift 2
  fi
  [[ ! -e $kept ]]
  if [[ $incremental == 0 && -f Check.lean ]]; then
    if ! observe "$CASE/edit.obs"; then cat "$CASE/edit.obs"; check false; fi
  fi
  if [[ -d $build ]]; then check fetch_held; mv -- "$build" "$kept"; else mkdir "$kept"; fi
  fresh_build -v "$@" || clean=$?
  cp produced.out "$CASE/fresh.log"
  if [[ -d $build ]]; then check fresh_fetch_held; fi
  if [[ -f $LIB/B.trace ]]; then cp "$LIB/B.trace" "$CASE/clean.trace"; fi
  if [[ $clean == 0 && -f Check.lean ]]; then
    if ! observe "$CASE/fresh.obs"; then cat "$CASE/fresh.obs"; check false; fi
  fi
  check test "$incremental" = "$clean"
  # Check that the incremental build emitted the compiler messages, not just
  # that the trace kept them. The trace comparison below also checks multiline text.
  local diagnostics='^(info|warning|error): .*\.lean:[0-9]+:[0-9]+:'
  check diff -u \
    <( (grep -E "$diagnostics" "$CASE/fresh.log" || true) | LC_ALL=C sort ) \
    <( (grep -E "$diagnostics" "$CASE/edit.log" || true) | LC_ALL=C sort )
  if [[ $incremental == 0 && $clean == 0 && -f Check.lean ]]; then
    check diff -u "$CASE/fresh.obs" "$CASE/edit.obs"
  fi
  if [[ -n $repeat_edit ]]; then
    initial_action=$(import_cutoff_action "$CASE/edit.log" "$1") || initial_action=
    check test "$initial_action" = Replayed
    printf 'IMPORT CUTOFF %s %s initial: %s\n' "$ROW" "$1" "$initial_action"
    if [[ $initial_action == Replayed && $incremental == 0 && $clean == 0 ]]; then
      retained_importer=$1
    fi
  fi
  compare_outputs "$kept" "$build" "$clean" "$CASE/edit.log" "$retained_importer"
  if [[ -d $build ]]; then mv -- "$build" "$CASE/fresh"; fi
  mv -- "$kept" "$build"
  if [[ -n $retained_importer ]]; then repeat_import_cutoff "$repeat_edit" "$@"; fi
  rm -rf -- "$CASE/fresh" "$CASE/fresh-cache" "$CASE/fresh-cas"
}

compare_outputs() {
  local kept=$1 fresh=$2 clean=$3 log=$4 retained_importer=$5 f rel stem mod part ext
  local -a roots=("$fresh")
  # A failed build can leave unrelated outputs from the previous successful build.
  # The clean build identifies which modules produced outputs in this state.
  if [[ $clean == 0 ]]; then roots+=("$kept"); fi
  while IFS= read -r rel; do
    check cmp "$kept/$rel" "$fresh/$rel"
  done < <(for f in "${roots[@]}"; do
    if [[ -d $f ]]; then
      (cd "$f" && find . -type f \( -name '*.olean' -o -name '*.olean.private' -o -name '*.olean.server' \
        -o -name '*.ilean' -o -name '*.ir' -o -name '*.ir.sig' -o -name '*.c' -o -name '*.bc' \))
    fi
  done | LC_ALL=C sort -u)
  if [[ ! -d $fresh/lib/lean ]]; then return 0; fi
  while IFS= read -r f; do
    stem=${f#"$fresh/"}
    stem=${stem%.olean}
    mod=${stem#lib/lean/}
    mod=${mod//\//.}
    for part in u v k; do
      case $part in u) ext=usage;; v) ext=resolved;; k) ext=usekey;; esac
      if [[ $mod == "$retained_importer" ]]; then
        check read_record "$fresh/$stem" "$part" "$ext" > "$CASE/fresh.record"
        check read_record "$kept/$stem" "$part" "$ext" > "$CASE/kept.record"
        check test -s "$CASE/fresh.record"
        check test -s "$CASE/kept.record"
        # The import cutoff does not rewrite the digests from the last compile.
        if [[ $part != v ]]; then continue; fi
      elif read_record "$fresh/$stem" "$part" "$ext" > "$CASE/fresh.record" 2>/dev/null; then
        check read_record "$kept/$stem" "$part" "$ext" > "$CASE/kept.record"
      else
        check test ! -f "$kept/$stem.$ext"
        if usepack_has "$kept/$stem.usepack" "$part"; then check false; fi
        continue
      fi
      # The source check rewrites the input and local hashes. Compare them too.
      if [[ $part == k ]] && ! source_kept "$log" "$mod"; then
        check "$PYTHON" - "$CASE/kept.record" "$CASE/fresh.record" <<'PY'
import json
import sys

def relevant(path):
    with open(path) as f:
        data = json.load(f)
    for key in ('local', 'input'):
        data.pop(key, None)
    return data

assert relevant(sys.argv[1]) == relevant(sys.argv[2]), 'usekey differs from fresh build'
PY
      else
        echo "Comparing $stem.$ext"
        check cmp "$CASE/kept.record" "$CASE/fresh.record"
      fi
    done
    # Compare decoded log lines from the trace, including continuation lines.
    check "$PYTHON" - "$kept/$stem.trace" "$fresh/$stem.trace" <<'PY'
import json
import sys

def messages(path):
    with open(path) as f:
        return [entry for entry in json.load(f)['log'] if entry['level'] != 'trace']

assert messages(sys.argv[1]) == messages(sys.argv[2]), f'compiler logs differ: {sys.argv[1:]}'
PY
  done < <(find "$fresh/lib/lean" -type f -name '*.olean' | LC_ALL=C sort)
}

configure_remote() {
  export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail
  export LAKE_REMOTE_EXEC_CLIENT="$REMOTE_DIR/fake_lean_remote.py"
  export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
  export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"
  export FAKE_CAS="$CASE/cas" FAKE_LOG="$CASE/requests.jsonl"
}

# Makes Lake run a wrapper `lean` (`LAKE_OVERRIDE_LEAN`) from a copy of the real sysroot whose other entries, and those
# of its `bin`, link to the real ones: Lake takes the same headers, libraries and C tools from it. The wrapper runs the
# hook script that `$CASE/after-compile` names, if any (`with_hook`), after real Lean writes B's sidecars and
# before Lake reads them. A service compile has neither this directory nor this environment: the wrapper names its
# programs by absolute path. `wrap_lean GITHASH` also answers `lean --githash` with GITHASH.
wrap_lean() {
  local githash=${1:-} sysroot entry
  sysroot=$(norm_path "$("$LAKE" env printenv LEAN_SYSROOT)")
  export LAKE_OVERRIDE_LEAN=true LEAN_SYSROOT="$CASE/sysroot"
  # The service runs `$LAKE_REMOTE_EXEC_SYSROOT/bin/lean`, and `configure_remote` set that to the real sysroot.
  if [[ $SERVICE == 1 ]]; then export LAKE_REMOTE_EXEC_SYSROOT=$LEAN_SYSROOT; fi
  mkdir -p "$LEAN_SYSROOT/bin"
  for entry in "$sysroot"/*; do [[ ${entry##*/} == bin ]] || ln -s "$entry" "$LEAN_SYSROOT/"; done
  for entry in "$sysroot"/bin/*; do [[ ${entry##*/} == lean ]] || ln -s "$entry" "$LEAN_SYSROOT/bin/"; done
  {
    printf '#!%s\n' "$(command -v bash)"
    printf 'lean=%q python=%q hook=%q githash=%q\n' \
      "$sysroot/bin/lean" "$(command -v "$PYTHON")" "$CASE/after-compile" "$githash"
    cat <<'BASH'
if [[ -n $githash && $# == 1 && $1 == --githash ]]; then
  printf '%s\n' "$githash"
  exit 0
fi
if [[ -f $hook ]]; then
  for arg in "$@"; do
    case "$arg" in
      --usage=*/T/B.usage)
        "$lean" "$@" || exit $?
        exec "$python" "$(<"$hook")" "${arg#--usage=}"
        ;;
    esac
  done
fi
exec "$lean" "$@"
BASH
  } > "$LEAN_SYSROOT/bin/lean"
  chmod +x "$LEAN_SYSROOT/bin/lean"
}

# with_hook HOOK CMD...: runs CMD with `wrap_lean`'s hook set to the script HOOK, then unsets it.
with_hook() {
  printf '%s\n' "$1" > "$CASE/after-compile"
  "${@:2}"
  rm -- "$CASE/after-compile"
}
