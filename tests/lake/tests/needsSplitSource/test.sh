#!/usr/bin/env bash
source ../common.sh
./clean.sh

# `genOut`, which `Gen` needs, writes the split module `Gen.Out` one second after it starts, and
# `Main` (library `Main`) imports it plainly. Lake decides that `Main` takes only the `.olean` of
# `Gen.Out` after `genOut` has finished, as it reads the source only then: `Main` elaborates once
# the public file is elaborated, while the private file waits for the marker that `Main` writes
# (and fails after 60 s without it), and also when the private file fails.
export SPLIT_MARKER="$PWD/main.marker"
# A private, empty Lake cache, with artifact-cache reads off: an artifact restored from a cache would
# skip the private file's wait.
export LAKE_CACHE_DIR="$PWD/.lake-cache" LAKE_ARTIFACT_CACHE=false
# Local builds only: a build service would run the `#eval`s that write and wait for the marker in its
# input root, where `SPLIT_MARKER` does not exist. An empty value turns the mode off.
export LAKE_REMOTE_EXEC=

mkdir -p Gen
lake_out build Main Gen.Out
test_exp -f main.marker
./clean.sh

mkdir -p Gen
export GEN_PRIVATE_FAILS=1
if lake_out build Main Gen.Out; then
  echo "FAILURE: Lake unexpectedly succeeded"
  exit 1
fi
unset GEN_PRIVATE_FAILS
match_text "Gen/Out.private.lean" produced.out
match_text "Built Main (" produced.out
test_exp -f .lake/build/lib/lean/Main.olean

# Cleanup
./clean.sh
