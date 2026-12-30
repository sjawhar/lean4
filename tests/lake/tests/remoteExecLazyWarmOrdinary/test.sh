#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExecLazyReaderReplay/lib.sh

# A lazy cache hit at a timeout other than the default keeps T.A's outputs that an ordinary build left, when their bytes
# and executable bit match the service's record, and writes `retainedOrdinaryHash` into T.A's trace when that build's
# trace binds them to T.A's current inputs; the next plain `lake build` then replays T.A. In each row, T.A of a chain
# tree is built without the service (or not at all), the row changes the tree, T/B.lean is edited, and `lake build T.B`
# runs with the service and LAKE_REMOTE_EXEC_LAZY=1, so that T.A is a cache hit of the fake's store and T.B runs; then
# T/B.lean is edited again and `lake build T.B` runs without the service. Rows:
#   ordinary: T.A's `.olean`, `.ilean` and `.c` and their `.hash` files stay (the same inodes, no download), the trace
#     has `retainedOrdinaryHash`, the plain build's depHash of T.A, and the plain build does not compile T.A.
#   tampered-after: as `ordinary`, then a byte of T.A's `.ilean` changes before the plain build, which compiles T.A.
#   changed-bytes, changed-mode: T.A's `.ilean` has another byte or executable bit; it goes, the rest stay, no
#     `retainedOrdinaryHash`, and the plain build compiles T.A.
#   stale-input: the ordinary build ran with other options, so its trace binds nothing: the files stay, no
#     `retainedOrdinaryHash`, and the plain build compiles T.A.
#   malformed-trace: T.A's trace does not parse: the same as `stale-input`.
#   empty: no ordinary build: nothing to keep, the files stay held.
#   default-timeout: `stale-input` with the default timeout, which this change leaves as it was: the files go.
#   usage-by-path: `ordinary` with usage cutoff on and the source sent by path, so the lazy hit's result is untraced and
#     Lake makes T.A's artifacts a second time. The `.hash` files of T.A's outputs are read-only before the lazy build:
#     the build must succeed and leave each kept output and its correct `.hash` file as they were (the same inode, mode
#     and text).
#   usage-by-path-rehash: `usage-by-path` with `lake build --rehash` for the lazy build, which must not write a kept
#     output's correct `.hash` file again either.
export LAKE_REMOTE_EXEC_LAZY=1
LONG=21600
A_FILES=(lib/lean/T/A.olean lib/lean/T/A.ilean ir/T/A.c)

# at_timeout TIMEOUT COMMAND...: COMMAND with LAKE_REMOTE_EXEC_TIMEOUT for TIMEOUT seconds, unset for 3600, the default
at_timeout() {
  local t=$1
  shift
  if [ "$t" = 3600 ]; then (unset LAKE_REMOTE_EXEC_TIMEOUT; "$@"); else LAKE_REMOTE_EXEC_TIMEOUT=$t "$@"; fi
}

# edit_b TREE N: T/B.lean with another text for each tree and N, so that T.B builds again (also on the service, whose
# store the rows share) and T.A does not
edit_b() {
  printf 'import T.A\n/-! A user of `a`, edit %s of %s. -/\ndef b : Nat := a + %s\n' "$2" "${1##*/}" "$2" > "$1/T/B.lean"
}

# trace_field TREE FIELD: FIELD of T.A's saved trace, or `none`
trace_field() {
  "$PYTHON" - "$1/$OUT/A.trace" "$2" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    print('none'); sys.exit()
print(data.get(sys.argv[2], 'none'))
PY
}

# a_materialized LABEL: each file of T.A that a request of LABEL materialized
a_materialized() {
  "$PYTHON" - "$W/$1.requests" <<'PY'
import json, sys
from pathlib import Path
log = Path(sys.argv[1])
for r in (map(json.loads, log.read_text().splitlines()) if log.exists() else []):
    if r.get('method') == 'materialize':
        for f in r['params']['files']:
            rel = ('/' + f['path']).split('/.lake/build/', 1)[-1]
            if rel.startswith(('lib/lean/T/A.', 'ir/T/A.')):
                print(rel)
PY
}

# file_state TREE FILE: the inode, mode, digest and `.hash` text of TREE/.lake/build/FILE, or `missing`
file_state() {
  local path=$1/.lake/build/$2
  if [ -e "$path" ]; then
    echo "$(stat -c '%i %a' "$path") $(file_digest "$path") $(cat "$path.hash" 2>/dev/null || echo no-hash)"
  else
    echo missing
  fi
}

# seed TIMEOUT: the fake's store ($W/cas) holds T.A's and T.B's actions at TIMEOUT, from an eager service build
seed() {
  new_chain "seed-$1"
  LAKE_REMOTE_EXEC_LAZY=0 at_timeout "$1" remote_build "seed-$1" "$W/seed-$1" T.B
}

# warm_case NAME TIMEOUT: the row NAME (see above) at TIMEOUT
warm_case() {
  local name=$1 t=$2 tree=$W/$1 plain_hash= f i
  local -a kept=() fds=()
  new_chain "$name"
  local stale=false
  case $name in stale-input | default-timeout) stale=true ;; esac
  if $stale; then
    cp "$tree/lakefile.toml" "$tree/lakefile.orig"
    { echo 'moreLeanArgs = ["-DmaxRecDepth=700"]'; cat "$tree/lakefile.orig"; } > "$tree/lakefile.toml"
  fi
  if [ "$name" != empty ]; then
    build_at "$name-plain" "$tree" T.B
    plain_hash=$(trace_field "$tree" depHash)
    test_exp "$(trace_field "$tree" remote)" = none
  fi
  if $stale; then mv -f "$tree/lakefile.orig" "$tree/lakefile.toml"; fi
  case $name in
    changed-bytes) printf '\0' >> "$tree/.lake/build/lib/lean/T/A.ilean" ;;
    changed-mode) chmod +x "$tree/.lake/build/lib/lean/T/A.ilean" ;;
    malformed-trace) printf '{"depHash":' > "$tree/$OUT/A.trace" ;;
  esac
  case $name in
    empty | default-timeout) ;;
    changed-bytes | changed-mode) kept=(lib/lean/T/A.olean ir/T/A.c) ;;
    *) kept=("${A_FILES[@]}") ;;
  esac
  for f in "${A_FILES[@]}"; do file_state "$tree" "$f" > "$W/$name.$(basename "$f").before"; done
  # Keep each old inode in use, so that a new file in its place cannot get its number
  for f in "${kept[@]}"; do exec {i}< "$tree/.lake/build/$f"; fds+=("$i"); done
  edit_b "$tree" 1
  at_timeout "$t" remote_build "$name-lazy" "$tree" T.B
  test_cmd_eq "cached T.A
executed T.B" remote_results "$name-lazy"
  for f in "${A_FILES[@]}"; do
    file_state "$tree" "$f" > "$W/$name.$(basename "$f").after"
    if [[ " ${kept[*]} " == *" $f "* ]]; then
      test_cmd diff "$W/$name.$(basename "$f").before" "$W/$name.$(basename "$f").after"
    else
      test_cmd_eq missing file_state "$tree" "$f"
      test_exp ! -e "$tree/.lake/build/$f.hash"
    fi
  done
  test_cmd_eq '' a_materialized "$name-lazy"
  for i in "${fds[@]}"; do exec {i}<&-; done
  if [ "$name" = ordinary ] || [ "$name" = tampered-after ]; then
    test_exp "$(trace_field "$tree" retainedOrdinaryHash)" = "$plain_hash"
    test_exp "$(trace_field "$tree" depHash)" != "$plain_hash"
  else
    test_exp "$(trace_field "$tree" retainedOrdinaryHash)" = none
  fi
  if [ "$name" = tampered-after ]; then flip_last "$tree/.lake/build/lib/lean/T/A.ilean"; fi
  edit_b "$tree" 2
  build_at "$name-after" "$tree" T.B
  match_text 'Built T.B' "$W/$name-after.out"
  if [ "$name" = ordinary ]; then
    no_match_text 'Built T.A' "$W/$name-after.out"
    test_cmd diff "$W/$name.A.olean.before" <(file_state "$tree" lib/lean/T/A.olean)
  else
    match_text 'Built T.A' "$W/$name-after.out"
  fi
}

# usage_by_path_case NAME [ARG...]: the row NAME (`usage-by-path` above), with its own seed of the fake's store; each ARG
# goes to the lazy `lake build`
usage_by_path_case() {
  local name=$1 tree=$W/$1 f
  shift
  export LAKE_USAGE_CUTOFF=1 FAKE_INLINE_SOURCE_PATH=0 LAKE_REMOTE_EXEC_TIMEOUT=$LONG
  new_chain "seed-$name"
  LAKE_REMOTE_EXEC_LAZY=0 remote_build "seed-$name" "$W/seed-$name" T.B
  new_chain "$name"
  build_at "$name-plain" "$tree" T.B
  for f in "${A_FILES[@]}"; do
    test_exp -f "$tree/.lake/build/$f.hash"
    chmod a-w "$tree/.lake/build/$f.hash"
    file_state "$tree" "$f" > "$W/$name.$(basename "$f").before"
    stat -c '%i %a' "$tree/.lake/build/$f.hash" > "$W/$name.$(basename "$f").hash.before"
  done
  edit_b "$tree" 1
  remote_build "$name-lazy" "$tree" T.B "$@"
  test_cmd_eq "cached T.A
executed T.B" remote_results "$name-lazy"
  for f in "${A_FILES[@]}"; do
    test_cmd diff "$W/$name.$(basename "$f").before" <(file_state "$tree" "$f")
    test_cmd diff "$W/$name.$(basename "$f").hash.before" <(stat -c '%i %a' "$tree/.lake/build/$f.hash")
  done
}

seed "$LONG"
seed 3600
for name in ordinary tampered-after changed-bytes changed-mode stale-input malformed-trace empty; do
  row "$name" warm_case "$name" "$LONG"
done
row default-timeout warm_case default-timeout 3600
row usage-by-path usage_by_path_case usage-by-path
row usage-by-path-rehash usage_by_path_case usage-by-path-rehash --rehash
finish_rows
