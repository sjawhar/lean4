#!/usr/bin/env bash
source ../common.sh
# The usage cutoff's once-per-build memo (`BuildContext.usageMemo`): within one build, the checks take a closure
# module under the root package's directory as the build first bound it, as Lake takes every other file once per
# build; the next build reads it again. A hook outside Lake writes a real build of other sources over a closure
# module's outputs while a build is held, and the importer is decided after that write, in the same build. The
# binding the memo holds names the module's importer views by their digest (`.usekey` version 28), and the hook
# replaced them: the decision finds no view of the module and compiles the importer, with the result of a build from
# scratch of the hook's sources. The next build finds the module's outputs rewritten at rest and compiles the module
# from its own source, then the importer, as a build from scratch of the package's sources does. The control, a planted
# Lake that keeps the memo, and a copy of the module's records, across builds (`LAKE_USAGE_MEMO_PLANT`), keeps the
# importer in the held build and in the next one, and the check fails on it. With the rewritten module a `module` file,
# the held build reads its provided names from its files and compiles the importer.
./clean.sh
mkdir -p work && cd work
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_TRACE LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_USAGE_MEMO_PLANT
unset LAKE_USAGE_CUTOFF_MEMO
# the decision lines (`usage cutoff: decision M: ...`) and the memo's lines, in a verbose build
export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_TRACE=1

OUT=.lake/build/lib/lean/P
# The gate that releases a held build: the runtime holds the compile of `P.Slow` (`hold_eval`) until the test creates
# it, and the compile first writes `release.waiting`; both outside the compile, so that `P.Slow` keeps its key.
GATES=$(mktemp -d /tmp/lake-usageCutoffMemo-XXXXXX)
trap 'rm -rf "$GATES"' EXIT
export LAKE_TEST_HOLD_AFTER="lake-test-hold-memo=$GATES/release"

# mkpkg DIR [V] -- package `p` in DIR: `P.D` defines `sharedValue := V` (default 2); with MODSYS=1, `P.D` is a `module`
# file, whose artifact hashes the checks take (`modsysHash`). `P.Slow` imports `P.D` and holds its compile until the
# test creates the gate. `P.M` imports `P.D`, `P.E` and `P.Slow`, so that its check comes after that hold, and
# proves `sharedValue = 2`. `P.R` imports `P.M`.
mkpkg() {
  mkdir -p "$1/P"
  printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > "$1/lakefile.toml"
  if [ "$MODSYS" = 1 ]; then
    printf 'module\npublic def sharedValue : Nat := %s\n' "${2:-2}" > "$1/P/D.lean"
  else
    printf 'def sharedValue : Nat := %s\n' "${2:-2}" > "$1/P/D.lean"
  fi
  printf 'def e0 : Nat := 0\n' > "$1/P/E.lean"
  { printf 'import P.D\n'; hold_eval memo; printf 'def slow : Nat := 0\n'; } > "$1/P/Slow.lean"
  printf 'import P.D\nimport P.E\nimport P.Slow\ntheorem kept : sharedValue = 2 := rfl\n' > "$1/P/M.lean"
  printf 'import P.M\ndef r : Nat := 0\n' > "$1/P/R.lean"
}
# ede DIR N -- `P.E` gains a definition no module uses: `P.M` and `P.R` get new input hashes and go to their checks
ede() { printf 'def e%s : Nat := %s\n' "$2" "$2" >> "$1/P/E.lean"; }
# eslow DIR N -- `P.Slow` gains a definition: it compiles again, and holds the build
eslow() { printf 'def slow%s : Nat := %s\n' "$2" "$2" >> "$1/P/Slow.lean"; }
# hook DIR -- what a non-Lake writer does: writes `alt`'s outputs of `P.D` (`sharedValue := 3`, a real build) over
# DIR's: its `.olean` and the records beside it, not its trace
hook() {
  local f
  for f in alt/$OUT/D.*; do
    case "$f" in *.trace|*.hash) continue;; esac
    test_exp -f "$1/$OUT/$(basename "$f")"
    test_cmd cp "$f" "$1/$OUT/$(basename "$f")"
  done
  test_cmd cmp alt/$OUT/D.olean "$1/$OUT/D.olean"
}
# held_build DIR -- a build of `P.R` in DIR after edits to `P.E` and `P.Slow`. While `P.Slow` holds it, the hook writes
# `alt`'s `P.D` over DIR's; `P.M`'s check comes after. Its output is `held.out`.
held_build() {
  rm -f "$GATES/release" "$GATES/release.waiting"
  ede "$1" 1
  eslow "$1" 1
  "$LAKE" -d "$1" build -v P.R > held.out 2>&1 &
  local pid=$!
  for _ in $(seq 600); do
    test -f "$GATES/release.waiting" && break
    sleep 0.1
  done
  test_exp -f "$GATES/release.waiting"
  hook "$1"
  touch "$GATES/release"
  wait $pid && rc=0 || rc=$?
  cat held.out
}
# next_build_compiles DIR -- the next build, after an edit to `P.E` that sends `P.M` to its check, compiles `P.M`
# against the `P.D` on disk (`sharedValue := 3`): its proof fails, as it does from scratch, and `P.M` is not kept
next_build_compiles() {
  ede "$1" 2
  "$LAKE" -d "$1" build -v P.R > produced.out 2>&1 && rc=0 || rc=$?
  cat produced.out
  test_exp $rc = 1 && match_text "usage cutoff: decision P.M: compile" produced.out &&
    match_text "P/M.lean" produced.out && no_match_text "Replayed P.M" produced.out
}
# next_build_recovers DIR -- the next build, after an edit to `P.E`: `P.D`'s outputs are not the bytes its trace
# records (the hook wrote them at rest), so Lake removes them and compiles `P.D` from its source (`sharedValue := 2`;
# Verification v44's fourth import-state case: an output rewritten at rest is compiled, not replayed), and `P.M`
# compiles against it and its proof holds, as in the build of DIR from scratch at its start (after a held build that
# compiled `P.M`, it has no outputs to keep)
next_build_recovers() {
  ede "$1" 2
  "$LAKE" -d "$1" build -v P.R > produced.out 2>&1 && rc=0 || rc=$?
  cat produced.out
  test_exp $rc = 0 && match_text "does not hold the bytes its trace records" produced.out &&
    match_text "Built P.D" produced.out && match_text "Built P.M" produced.out
}

# scenario -- the case, its control and the memo-off check, in the current directory
scenario() {
  mkpkg alt 3
  test_run -d alt build P.D

  # The case with this Lake. The held build decides `P.M` after the hook (`P.M` imports `P.Slow`, which holds the
  # build until the hook is done). For an ordinary `P.D` the memo holds the key of the `P.D` it bound before the hook,
  # but `P.M`'s check reads `P.D`'s view from the views record that key names (`.usekey` version 28,
  # `doc/dev/usekey.md`), which the hook replaced: it finds no view of `P.D` and compiles `P.M`, whose proof fails
  # against the hook's `P.D`. For a `module` file the memo holds `P.D`'s artifact hashes, which `P.Slow`'s key takes
  # (Lean's part of it hashes no import's files, format 4), but `P.M`'s check reads the parts of `P.D` that its key pins
  # again, which the hook changed: the held build compiles `P.M` too. Either way the next build compiles `P.D` again
  # from its source, whose outputs the hook rewrote at rest, and `P.M` holds (`next_build_recovers`).
  mkpkg t
  touch "$GATES/release"
  test_run -d t build P.R
  held_build t
  if [ "$MODSYS" = 1 ]; then
    test_exp $rc = 1
    match_text "usage cutoff: memo arts P.D" held.out
    pinned="usage cutoff: decision P.M: compile: a part of a \`module\` file of its closure that its key pins changed"
    match_text "$pinned" held.out
    no_match_text "Replayed P.M" held.out
    test_cmd next_build_recovers t
  else
    test_exp $rc = 1
    match_text "usage cutoff: memo bind P.D" held.out
    match_text "usage cutoff: memo taken P.D" held.out
    match_pat 'usage cutoff: P\.D: no view: .*D\.usekeyviews: no views record with the digest its key names' held.out
    match_text "usage cutoff: decision P.M: compile" held.out
    no_match_text "Replayed P.M" held.out
    test_cmd next_build_recovers t
  fi
  # from scratch with the hook's `P.D` source: the held build's failure
  mkpkg fresh
  touch "$GATES/release"
  cp alt/P/D.lean fresh/P/D.lean
  test_status_out 1 "P/M.lean" -d fresh build P.R
  # the control and the memo-off check need the stale keep, which only an ordinary `P.D` makes, and only where the
  # memo's binding still reads the views it bound (the control's kept copy, `LAKE_USAGE_MEMO_PLANT`)
  if [ "$MODSYS" = 1 ]; then rm -f produced.out held.out; return; fi

  # The control: the same case with a Lake that keeps the memo across builds keeps `P.M` in the next build too, so
  # the check fails on it.
  mkpkg c
  touch "$GATES/release"
  test_run -d c build P.R
  export LAKE_USAGE_MEMO_PLANT="$PWD/plant"
  held_build c
  test_exp $rc = 0
  match_text "usage cutoff: decision P.M: upToDate" held.out
  test_exp -d plant/P.D
  test_cmd_fails next_build_compiles c
  match_text "Replayed P.M" produced.out
  unset LAKE_USAGE_MEMO_PLANT

  # With the memo off (`LAKE_USAGE_CUTOFF_MEMO=0`), each check reads `P.D` again: the held build compiles `P.M`
  # against the hook's `P.D`, and its proof fails. So the keep above came from the memo.
  mkpkg o
  touch "$GATES/release"
  test_run -d o build P.R
  export LAKE_USAGE_CUTOFF_MEMO=0
  held_build o
  unset LAKE_USAGE_CUTOFF_MEMO
  test_exp $rc = 1
  match_text "usage cutoff: decision P.M: compile" held.out
  match_text "P/M.lean" held.out
  no_match_text "Replayed P.M" held.out
  rm -f produced.out held.out
}

# `P.D` an ordinary module (its binding: `readImports`), then a `module` file (its artifact hashes: `modsysHash`)
for MODSYS in 0 1; do
  echo "=== MODSYS=$MODSYS"
  mkdir "m$MODSYS"
  (cd "m$MODSYS"; scenario)
done
