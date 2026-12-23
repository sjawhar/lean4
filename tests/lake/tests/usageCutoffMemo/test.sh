#!/usr/bin/env bash
source ../common.sh
# The usage cutoff's once-per-build memo (`BuildContext.usageMemo`): within one build, the checks take a closure
# module under the root package's directory as the build first bound it, as Lake takes every other file once per
# build; the next build reads it again. A hook outside Lake writes a real build of other sources over a closure
# module's outputs (`P.D`'s `.olean` and the records beside it, not its trace) while a build is held, and the importer
# `P.M` is decided after that write, in the same build. `P.Q`'s check, before the hook, binds `P.D` and reads its
# views, which the build keeps (`BuildContext.usageViews`). Rows:
#   case     an ordinary `P.D`: `P.M`'s check takes the binding and the views the build read first and keeps `P.M` (else
#            INVALID: with no earlier read of the views, `P.M`'s check reads the views record the hook replaced and
#            compiles `P.M`). An edit then makes `P.D`'s source the hook's (with its own source, the next build compiles
#            `P.D` from it, as it does an output rewritten at rest, and a keep of `P.M` is right) and sends `P.M` to its
#            check. The next build compiles `P.D` and then `P.M`, which fails with the errors of a build from scratch
#            of the hook's sources: NO GAP; GAP when it keeps `P.M`
#   control  the same with a planted Lake that keeps the memo, and a copy of the module's records, across builds
#            (`LAKE_USAGE_MEMO_PLANT`): the next build keeps `P.M` with a stale value, and the row must be GAP
# With the memo off (`LAKE_USAGE_CUTOFF_MEMO=0`) the held build compiles `P.M`: the keep came from the memo. With the
# rewritten module a `module` file, the held build reads the parts of `P.D` that `P.M`'s key pins and compiles `P.M`;
# the next build compiles `P.D` from its source, whose outputs the hook rewrote at rest. (usageCutoffMidBuildRewrite
# runs the case with a hook that also writes the trace, and with compile-time code as the hook.)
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
# file, whose artifact hashes the checks take (`modsysHash`). `P.Q` imports `P.D` and `P.E` and refers to
# `sharedValue`. `P.Slow` imports `P.Q` and holds its compile until the test creates the gate. `P.M` imports `P.D`,
# `P.E` and `P.Slow`, so that its check comes after that hold, and proves `sharedValue = 2`. `P.R` imports `P.M`.
mkpkg() {
  mkdir -p "$1/P"
  printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > "$1/lakefile.toml"
  if [ "$MODSYS" = 1 ]; then
    printf 'module\npublic def sharedValue : Nat := %s\n' "${2:-2}" > "$1/P/D.lean"
  else
    printf 'def sharedValue : Nat := %s\n' "${2:-2}" > "$1/P/D.lean"
  fi
  printf 'def e0 : Nat := 0\n' > "$1/P/E.lean"
  printf 'import P.D\nimport P.E\ndef q : Nat := sharedValue + 1\n' > "$1/P/Q.lean"
  { printf 'import P.Q\n'; hold_eval memo; printf 'def slow : Nat := 0\n'; } > "$1/P/Slow.lean"
  printf 'import P.D\nimport P.E\nimport P.Slow\ntheorem kept : sharedValue = 2 := rfl\n' > "$1/P/M.lean"
  printf 'import P.M\ndef r : Nat := 0\n' > "$1/P/R.lean"
}
# ede DIR N -- `P.E` gains a definition no module uses: `P.Q`, `P.M` and `P.R` get new input hashes and go to their
# checks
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
# `alt`'s `P.D` over DIR's, then touches `rewritten`; `P.M`'s check comes after. Its output is `held.out`.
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
  touch rewritten
  touch "$GATES/release"
  wait $pid && rc=0 || rc=$?
  cat held.out
}
# errors LOG -- the compile errors that LOG names, by file and position
errors() { grep -oE 'error: [^ ]*\.lean:[0-9]+:[0-9]+: .*' "$1" | sort -u || true; }
# memo_row NAME DIR -- the row of the held build just made in DIR (`held.out`, `rc`): INVALID unless it decided `P.M`
# after the hook and kept it. Then the edit, which makes `P.D`'s source alt's and adds a definition to `P.E`, and the
# next build (`produced.out`): NO GAP when it compiles `P.M` and fails with the errors of the build from scratch of
# alt's sources (`fresh.out`), GAP when it keeps `P.M`. Prints the row and sets `row` to its verdict.
memo_row() {
  local hd nd
  hd=$(grep -m1 'usage cutoff: decision P\.M:' held.out || true)
  if [ $rc != 0 ] || grep -q 'Built P\.M' held.out || [[ "$hd" != *": upToDate"* ]]; then
    row="INVALID (the held build did not keep P.M: exit $rc, decision '${hd:-none logged}')"
  elif ! grep -q 'usage cutoff: memo taken P\.D' held.out; then
    row="INVALID (the held build took no binding of P.D from the memo)"
  elif ! [ "$2/$OUT/M.trace" -nt rewritten ]; then
    row="INVALID (P.M was not decided after the hook: its trace is older than the rewrite)"
  else
    cp alt/P/D.lean "$2/P/D.lean"
    ede "$2" 2
    "$LAKE" -d "$2" build -v P.R > produced.out 2>&1 && rc=0 || rc=$?
    cat produced.out
    nd=$(grep -m1 'usage cutoff: decision P\.M:' produced.out || true)
    if [ -z "$nd" ]; then
      row="INVALID (the edit did not send P.M to its check)"
    elif grep -q 'Replayed P\.M' produced.out || [[ "$nd" == *": upToDate"* ]]; then
      row="GAP (the next build kept P.M with a stale value: exit $rc, '$nd')"
    elif [ $rc = 1 ] && [ -n "$(errors produced.out)" ] && [ "$(errors produced.out)" = "$(errors fresh.out)" ]; then
      row="NO GAP"
    else
      row="GAP (the next build's result is not the build from scratch's: exit $rc, '$nd')"
    fi
  fi
  echo "LAYER1-RESULT[$1]: $row"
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

# scenario -- the rows and the memo-off check, in the current directory
scenario() {
  mkpkg alt 3
  test_run -d alt build P.D
  # from scratch with the hook's `P.D` source: `P.M`'s proof fails
  mkpkg fresh
  touch "$GATES/release"
  cp alt/P/D.lean fresh/P/D.lean
  "$LAKE" -d fresh build P.R > fresh.out 2>&1 && rc=0 || rc=$?
  cat fresh.out
  test_exp $rc = 1
  errors fresh.out | grep -q 'P/M\.lean'

  # The case with this Lake. The held build decides `P.M` after the hook (`P.M` imports `P.Slow`, which holds the
  # build until the hook is done). For a `module` file the memo holds `P.D`'s artifact hashes, which `P.Slow`'s key
  # takes (Lean's part of it hashes no import's files, format 4), but `P.M`'s check reads the parts of `P.D` that its
  # key pins again, which the hook changed: the held build compiles `P.M`, whose proof fails against the hook's
  # `P.D`, and the next build compiles `P.D` again from its source, whose outputs the hook rewrote at rest, and `P.M`
  # holds (`next_build_recovers`).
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
    rm -f produced.out held.out
    return
  fi
  memo_row case t
  [ "$row" = "NO GAP" ]

  # The control: the same case with a Lake that keeps the memo across builds keeps `P.M` in the next build too, with a
  # stale value: the row is GAP.
  mkpkg c
  touch "$GATES/release"
  test_run -d c build P.R
  export LAKE_USAGE_MEMO_PLANT="$PWD/plant"
  held_build c
  test_exp -d plant/P.D
  memo_row control c
  unset LAKE_USAGE_MEMO_PLANT
  [[ "$row" == GAP* ]]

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
