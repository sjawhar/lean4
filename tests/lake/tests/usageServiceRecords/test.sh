#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A module compiled on the build service is keyed, and gets a usage store entry, only for the bytes its compile read:
# what binds its key and its entry is what the request handed the action, never a file here at the response. `CASES`
# names the rows to run (all by default):
#   f1path    An import whose blobs the service lost goes by path (`remakeLost`); while the action runs, another
#             workspace rebuilds that import (a module-system file, whose IR the importer's `#eval` loads) with another
#             value, and its first files are put back by rename before the response. The importer printed the other
#             value, so it gets no key: the next build sends it again and it prints the first value (a replay of the
#             other value is a stale keep).
#   f1plain   The control of f1path: the import goes by path the same way, with no race. The importer is keyed: it gets
#             an entry, and the next build sends no request for it.
#   f1digest  The import goes by digest; while the action runs, another workspace rebuilds it with another value and
#             leaves it so. The entry the compile gets binds the import it read: it is written, though the files here
#             now hold the other import; the next build compiles the importer (its question changed), and once the first
#             import is back the importer is kept from that entry, with the outputs of the raced compile.
#   f2race    A `needs` file is staged with other bytes during the request (the client reads it then) and put back in
#             place, with its old size and time, before the response: the record's digest of the bytes the compile read
#             is not the file's, so the module gets no key, and the next build prints the file's bytes.
#   f2entry   The entry of a compile that read a `needs` file binds the bytes it read: an edit of an import it does not
#             use keeps it (control), and a change of the file compiles it (rule `io`).
#   f6        A compile-time read of `PATH`, which the request does not fix, gives no key and no entry; a read of a
#             variable no environment sets (control) is keyed.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
: "${CASES=f1path f1plain f1digest f2race f2entry f6}"
want() { case " $CASES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# make_shared DIR: a path package `dep` with the module-system file D (`sharedValue` is 1), required by two workspaces,
# `first` (library T, whose T.M prints `sharedValue` with `#eval`, which loads D's IR) and `second`
make_shared() {
  local dir=$1
  mkdir -p "$dir/dep" "$dir/first/T" "$dir/second"
  printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n' > "$dir/dep/lakefile.toml"
  printf 'name = "first"\n[[require]]\nname = "shared"\npath = "../dep"\n[[lean_lib]]\nname = "T"\n' \
    > "$dir/first/lakefile.toml"
  printf 'name = "second"\n[[require]]\nname = "shared"\npath = "../dep"\n' > "$dir/second/lakefile.toml"
  write_d "$dir" 1
  printf 'import D\n/-! Prints the shared value. -/\n#eval s!"M-VALUE {sharedValue}"\n' > "$dir/first/T/M.lean"
}

write_d() {
  printf 'module\n/-! The shared module-system input. -/\npublic def sharedValue : Nat := %s\n' "$2" > "$1/dep/D.lean"
}

# edit_m DIR: a change of T.M's source alone, so that the next build compiles it
edit_m() {
  printf 'def mEdit : Nat := 0\n' >> "$1/first/T/M.lean"
}

# make_needs DIR: library T needs `data/data.txt`; T.N prints it at compile time
make_needs() {
  make_pkg "$1"
  cat >> "$1/lakefile.toml" <<'TOML'
needs = ["data"]

[[input_file]]
name = "data"
path = "data/data.txt"
text = false
TOML
  mkdir -p "$1/data"
  printf 'one\n' > "$1/data/data.txt"
  cat > "$1/T/N.lean" <<'LEAN'
/-! Reads the handed `data/data.txt` at compile time. -/
#eval show IO Unit from do IO.println s!"N-DATA {(← IO.FS.readFile "data/data.txt").trimAscii.copy}"
def n : Nat := 1
LEAN
}

if want f1path; then (
  export LAKE_CACHE_DIR="$W/f1p-cache" FAKE_CAS="$W/f1p-cas"
  shared="$W/f1p"
  make_shared "$shared"
  remote_build f1p-seed "$shared/first" T.M
  match_text 'M-VALUE 1' "$W/f1p-seed.out"
  edit_m "$shared"
  cp -a "$shared/dep/.lake" "$W/f1p-dep-lake"
  cp -p "$shared/dep/D.lean" "$W/f1p-D.lean"
  # Every output of D's record, space-separated (FAKE_DROP_ONCE)
  drop=$("$PYTHON" -c 'import json, sys; o = json.load(open(sys.argv[1]))["remote"]["outputs"]
print(" ".join(sorted({v["digest"] for v in o.values()})))' "$shared/dep/.lake/build/lib/lean/D.trace")
  barrier="$W/f1p"
  FAKE_DROP_ONCE="$drop" FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.M FAKE_INPUT_BARRIER_AFTER=1 \
    FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=T.M remote_build f1p-race "$shared/first" -v T.M &
  pid=$!
  trap 'touch "$barrier.go" "$barrier.answer"; wait "$pid" || true' EXIT
  await_marker "$barrier.ready" "$pid"
  write_d "$shared" 2
  remote_build f1p-dep "$shared/second" D
  touch "$barrier.go"
  await_marker "$barrier.ran" "$pid"
  # D's first files and source, back by rename: other objects with the first bytes and times
  mv "$shared/dep/.lake" "$W/f1p-raced-lake"
  cp -a "$W/f1p-dep-lake" "$shared/dep/.lake"
  cp -p "$W/f1p-D.lean" "$shared/dep/D.lean.new"
  mv "$shared/dep/D.lean.new" "$shared/dep/D.lean"
  touch "$barrier.answer"
  wait "$pid"
  trap - EXIT
  "$PYTHON" - "$W/f1p-race.requests" $drop <<'PY'
import json, sys
from pathlib import Path

log, drops = Path(sys.argv[1]), set(sys.argv[2:])
runs = [r['params'] for r in map(json.loads, log.read_text().splitlines())
        if r.get('method') == 'run' and r['params'].get('target') == 'T.M']
assert len(runs) == 2, f'UNKNOWN: {len(runs)} runs of T.M, not a first run by digest and a second by path'
again = [i for i in runs[1]['inputs'] if i['rel'].rsplit('/', 1)[-1].startswith('D.')]
assert again and all('path' in i for i in again), f'UNKNOWN: the second run took D not by path: {again}'
PY
  match_text 'M-VALUE 2' "$W/f1p-race.out"
  remote_build f1p-next "$shared/first" -v T.M
  test_cmd_eq T.M run_targets f1p-next
  match_text 'M-VALUE 1' "$W/f1p-next.out"
  no_match_text 'M-VALUE 2' "$W/f1p-next.out"
); fi

if want f1plain; then (
  export LAKE_CACHE_DIR="$W/f1pl-cache" FAKE_CAS="$W/f1pl-cas"
  shared="$W/f1pl"
  make_shared "$shared"
  remote_build f1pl-seed "$shared/first" T.M
  edit_m "$shared"
  drop=$("$PYTHON" -c 'import json, sys; o = json.load(open(sys.argv[1]))["remote"]["outputs"]
print(" ".join(sorted({v["digest"] for v in o.values()})))' "$shared/dep/.lake/build/lib/lean/D.trace")
  FAKE_DROP_ONCE="$drop" remote_build f1pl "$shared/first" -v T.M
  "$PYTHON" - "$W/f1pl.requests" <<'PY'
import json, sys
from pathlib import Path

runs = [r['params'] for r in map(json.loads, Path(sys.argv[1]).read_text().splitlines())
        if r.get('method') == 'run' and r['params'].get('target') == 'T.M']
assert len(runs) == 2, f'UNKNOWN: {len(runs)} runs of T.M, not a first run by digest and a second by path'
again = [i for i in runs[1]['inputs'] if i['rel'].rsplit('/', 1)[-1].startswith('D.')]
assert again and all('path' in i for i in again), f'UNKNOWN: the second run took D not by path: {again}'
PY
  match_text 'M-VALUE 1' "$W/f1pl.out"
  test_cmd entry_binds "$(usage_store)" "$shared/first" T.M
  remote_build f1pl-next "$shared/first" -v T.M
  test_cmd_eq '' run_targets f1pl-next
); fi

if want f1digest; then (
  export LAKE_CACHE_DIR="$W/f1d-cache" FAKE_CAS="$W/f1d-cas"
  shared="$W/f1d"
  make_shared "$shared"
  remote_build f1d-seed "$shared/first" T.M
  edit_m "$shared"
  barrier="$W/f1d"
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.M remote_build f1d-race "$shared/first" -v T.M &
  pid=$!
  trap 'touch "$barrier.go"; wait "$pid" || true' EXIT
  await_marker "$barrier.ready" "$pid"
  write_d "$shared" 2
  remote_build f1d-dep "$shared/second" D
  touch "$barrier.go"
  wait "$pid"
  trap - EXIT
  "$PYTHON" - "$W/f1d-race.requests" <<'PY'
import json, sys
from pathlib import Path

req, = (r['params'] for r in map(json.loads, Path(sys.argv[1]).read_text().splitlines())
        if r.get('method') == 'run' and r['params'].get('target') == 'T.M')
imp = [i for i in req['inputs'] if i['rel'].rsplit('/', 1)[-1].startswith('D.')]
assert imp and all('path' not in i for i in imp), f'UNKNOWN: the run took D not by digest: {imp}'
PY
  match_text 'M-VALUE 1' "$W/f1d-race.out"
  test_cmd entry_binds "$(usage_store)" "$shared/first" T.M
  cp "$shared/first/$OUT/M.olean" "$W/f1d-race-M.olean"
  remote_build f1d-next "$shared/first" -v T.M
  test_cmd usage_compiled "$(decisions f1d-next)" T.M question
  match_text 'M-VALUE 2' "$W/f1d-next.out"
  write_d "$shared" 1
  remote_build f1d-back-dep "$shared/second" D
  remote_build f1d-back "$shared/first" -v T.M
  test_cmd usage_kept "$(decisions f1d-back)" T.M
  test_cmd cmp "$W/f1d-race-M.olean" "$shared/first/$OUT/M.olean"
); fi

if want f2race; then (
  export LAKE_CACHE_DIR="$W/f2r-cache" FAKE_CAS="$W/f2r-cas"
  tree="$W/f2r"
  make_needs "$tree"
  remote_build f2r-seed "$tree" T.N
  match_text 'N-DATA one' "$W/f2r-seed.out"
  printf 'def nEdit : Nat := 0\n' >> "$tree/T/N.lean"
  cp -p "$tree/data/data.txt" "$W/f2r-data.txt"
  barrier="$W/f2r"
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.N \
    FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=T.N remote_build f2r-race "$tree" -v T.N &
  pid=$!
  trap 'touch "$barrier.go" "$barrier.answer"; wait "$pid" || true' EXIT
  await_marker "$barrier.ready" "$pid"
  printf 'two\n' > "$tree/data/data.txt"
  touch "$barrier.go"
  await_marker "$barrier.ran" "$pid"
  # Put back in place: the same inode, size and modification time as before the request
  cp -p "$W/f2r-data.txt" "$tree/data/data.txt"
  touch "$barrier.answer"
  wait "$pid"
  trap - EXIT
  test_cmd cmp "$W/f2r-data.txt" "$tree/data/data.txt"
  match_text 'N-DATA two' "$W/f2r-race.out"
  remote_build f2r-next "$tree" -v T.N
  test_cmd_eq T.N run_targets f2r-next
  match_text 'N-DATA one' "$W/f2r-next.out"
  no_match_text 'N-DATA two' "$W/f2r-next.out"
); fi

if want f2entry; then (
  export LAKE_CACHE_DIR="$W/f2e-cache" FAKE_CAS="$W/f2e-cas"
  tree="$W/f2e"
  make_needs "$tree"
  write_a "$tree"
  printf 'import T.A\n' | cat - "$tree/T/N.lean" > "$tree/T/N.lean.new"
  mv "$tree/T/N.lean.new" "$tree/T/N.lean"
  remote_build f2e-seed "$tree" T.N
  match_text 'N-DATA one' "$W/f2e-seed.out"
  test_cmd usage_has_entry "$(usage_store)" T.N
  unused_edit "$tree"
  remote_build f2e-unused "$tree" -v T.N
  test_cmd usage_kept "$(decisions f2e-unused)" T.N
  printf 'two\n' > "$tree/data/data.txt"
  remote_build f2e-changed "$tree" -v T.N
  test_cmd usage_compiled "$(decisions f2e-changed)" T.N io
  match_text 'N-DATA two' "$W/f2e-changed.out"
); fi

if want f6; then (
  export LAKE_CACHE_DIR="$W/f6-cache" FAKE_CAS="$W/f6-cas"
  unset LAKE_TEST_NEVER_SET
  tree="$W/f6"
  make_pkg "$tree"
  cat > "$tree/T/P.lean" <<'LEAN'
/-! Reads `PATH`, which the build service's request does not fix. -/
#eval show IO Unit from do IO.println s!"P-PATH {(← IO.getEnv "PATH").getD "unset"}"
def p : Nat := 1
LEAN
  cat > "$tree/T/Q.lean" <<'LEAN'
/-! Reads a variable that no compile's environment sets. -/
#eval show IO Unit from do IO.println s!"Q-VAR {(← IO.getEnv "LAKE_TEST_NEVER_SET").getD "unset"}"
def q : Nat := 1
LEAN
  remote_build f6-1 "$tree" T.P T.Q
  match_text "T.P: its compile observed 'PATH' (getenv), which its key does not determine" "$W/f6-1.out"
  test_cmd usage_no_entry "$(usage_store)" T.P
  test_cmd usage_has_entry "$(usage_store)" T.Q
  remote_build f6-2 "$tree" T.P T.Q
  test_cmd_eq T.P run_targets f6-2
); fi
