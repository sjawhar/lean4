#!/usr/bin/env bash
# The mid-build-rewrite case (LINUX-2693, Verification v47's c-seal). Within one build, the usage cutoff takes a
# closure module under the root package's directory as the build first bound it (`BuildContext.usageMemo`, and the
# parse of its views, `BuildContext.usageViews`), as Lake takes every other file once per build; the next build must
# read it again. Package `p`: `P.D` defines `sharedValue := 2`; `P.Q` imports `P.D` and `P.E` and refers to
# `sharedValue`; `P.Slow` imports `P.Q`; `P.M` imports `P.D`, `P.E` and `P.Slow` and proves `sharedValue = 2` by `rfl`.
# Tree `alt` is the same package with `sharedValue := 3`, the other sources, with `P.D` built. After a build of the tree
# from scratch, the build with the rewrite: `P.E` gains a declaration no module uses, so that `P.Q` and `P.M` go to
# their checks, and `P.Slow` compiles again. `P.Q`'s check, before the rewrite, binds `P.D` and reads its views; while
# `P.Slow` compiles, a hook writes alt's outputs of `P.D` (every file of `P.D` under alt's `.lake/build`, its trace
# included, each by a rename, as a build publishes it) over the tree's; `P.M`, which imports `P.Slow`, is decided after
# that, and is kept against the `P.D` the build bound first. (With no check that read `P.D`'s views before the rewrite,
# `P.M`'s check reads `P.D`'s views record, which the hook replaced, and compiles `P.M` in that build: usageCutoffMemo.)
# Then an edit: `P.D`'s source becomes the other sources' (the source of the outputs the hook wrote; with the tree's
# source, the next build would compile `P.D` from it, as it does an output rewritten at rest) and `P.E` gains another
# declaration, which sends `P.M` to its check. The next build must compile `P.M`, with a result equal to a build from
# scratch of the other sources: it fails at `P/M.lean` with the same errors, and leaves the same `.olean` files with the
# same bytes. Rows, by the hook:
#   outside      the test's shell, while the runtime holds `P.Slow`'s compile (`hold_eval`, outside the compile, so
#                that `P.Slow` keeps its key)
#   compiletime  compile-time code of the build's own compile of `P.Slow` (an `#eval` that copies the files; reading
#                files outside the tree, `P.Slow` gets no key); the edit before the next build also takes the hook out
#                of `P.Slow`
# Each row is NO GAP when the next build compiles `P.M` with that result; GAP when it keeps `P.M` (a stale value: the
# build from scratch fails at `P/M.lean`) or its result differs; INVALID when the rewrite did not land in the middle
# of the build (no hold, or `P.D`'s outputs are not alt's after the build), `P.M` was not kept in that build or not
# decided after the rewrite (its trace is not newer than the rewrite), the edit did not send `P.M` to its check (no
# decision), or the build from scratch of the other sources does not fail at `P/M.lean`. The control, a Lake that
# keeps its once-per-build check of a closure module across builds, keeps `P.M` in the next build too: GAP.
source ../common.sh
./clean.sh
mkdir work
cd work
unset LAKE_USAGE_MEMO_PLANT LAKE_USAGE_CUTOFF_MEMO LAKE_RESTORE_ARTIFACTS
# the Lake cache in the test directory, never the system cache
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
# the decision lines (`usage cutoff: decision M: ...`) and the memo's lines, in a verbose build
export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_TRACE=1

# The gate that releases a held build: the runtime holds the compile of `P.Slow` until the test creates it, and the
# compile first writes `release.waiting`.
GATES=$(mktemp -d /tmp/lake-usageCutoffMidBuildRewrite-XXXXXX)
trap 'rm -rf "$GATES"' EXIT
export LAKE_TEST_HOLD_AFTER="lake-test-hold-rewrite=$GATES/release"
LIB=.lake/build/lib/lean/P

mkpkg() {  # mkpkg DIR V: package `p` in DIR, with `sharedValue := V`
  mkdir -p "$1/P"
  printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > "$1/lakefile.toml"
  printf 'def sharedValue : Nat := %s\n' "$2" > "$1/P/D.lean"
  printf 'def e0 : Nat := 0\n' > "$1/P/E.lean"
  printf 'import P.D\nimport P.E\ndef q : Nat := sharedValue + 1\n' > "$1/P/Q.lean"
  write_slow "$1"
  printf 'import P.D\nimport P.E\nimport P.Slow\ntheorem kept : sharedValue = 2 := rfl\n' > "$1/P/M.lean"
}
write_slow() {  # write_slow DIR [LINES]: `P.Slow`, holding its compile at the gate, with LINES at its end
  { printf 'import P.Q\n'; hold_eval rewrite; printf 'def slow : Nat := 0\n%b' "${2:-}"; } > "$1/P/Slow.lean"
}
ede() { printf 'def e%s : Nat := %s\n' "$2" "$2" >> "$1/P/E.lean"; }

d_outputs() {  # d_outputs DIR: the files of `P.D`'s outputs under DIR/.lake/build, relative to it
  (cd "$1/.lake/build" && find . -type f -path '*/P/D.*' | sort)
}
same_d() {  # same_d ALT T: whether T's outputs of `P.D` are ALT's, file for file
  local f
  [ "$(d_outputs "$1")" = "$(d_outputs "$2")" ] || return 1
  for f in $(d_outputs "$1"); do cmp -s "$1/.lake/build/$f" "$2/.lake/build/$f" || return 1; done
}
hook() {  # hook ALT T: the outside writer: ALT's outputs of `P.D` over T's, each by a rename
  local f
  for f in $(d_outputs "$1"); do
    [ -f "$2/.lake/build/$f" ] || return 1
    cp "$1/.lake/build/$f" "$2/.lake/build/$f.hook" && mv -f "$2/.lake/build/$f.hook" "$2/.lake/build/$f" || return 1
  done
}
hook_eval() {  # hook_eval ALT T: Lean whose compile-time code writes ALT's outputs of `P.D` over T's, each by a rename
  local f pairs=
  for f in $(d_outputs "$1"); do pairs+="(\"$1/.lake/build/${f#./}\", \"$2/.lake/build/${f#./}\"), "; done
  printf '#eval show IO Unit from do\n  for (src, dst) in [%s] do\n' "${pairs%, }"
  printf '    IO.FS.writeBinFile ⟨dst ++ ".hook"⟩ (← IO.FS.readBinFile ⟨src⟩)\n'
  printf '    IO.FS.rename ⟨dst ++ ".hook"⟩ ⟨dst⟩\n'
}
build_in() {  # build_in DIR LOG ARGS...: a build in DIR, its output in LOG; sets `rc`
  local d=$1 log=$2
  shift 2
  (cd "$d" && "$LAKE" build "$@") > "$log" 2>&1 && rc=0 || rc=$?
  cat "$log"
}
errors() {  # errors LOG: the compile errors that LOG names, by file and position
  grep -oE 'error: [^ ]*\.lean:[0-9]+:[0-9]+: .*' "$1" | sort -u || true
}
oleans() {  # oleans DIR: the `.olean` files of DIR's build
  (cd "$1/.lake/build/lib/lean" && find . -name '*.olean' | sort)
}
same_oleans() {  # same_oleans A B: whether A's build and B's hold the same `.olean` files with the same bytes
  local f
  [ "$(oleans "$1")" = "$(oleans "$2")" ] || return 1
  for f in $(oleans "$1"); do cmp -s "$1/.lake/build/lib/lean/$f" "$2/.lake/build/lib/lean/$f" || return 1; done
}

results=()
result() { echo "LAYER1-RESULT[$1]: $2: $3"; results+=("[\"$1\", \"$2\"]"); }

row() {  # row outside|compiletime
  local name=$1 L=$PWD/$1 st= mark held next fresh
  local alt=$L/alt t=$L/t f=$L/fresh hrc nrc frc landed=no decided=no
  mkdir -p "$L"
  touch "$GATES/release"
  mkpkg "$alt" 3
  build_in "$alt" "$L/alt.out" P.D
  [ $rc = 0 ] || { result $name "ERROR (the build of the other sources failed)" ""; return; }
  mkpkg "$t" 2
  build_in "$t" "$L/first.out" P.M
  [ $rc = 0 ] || { result $name "ERROR (the first build failed)" ""; return; }
  if same_d "$alt" "$t"; then result $name "INVALID (the other sources' P.D has the tree's outputs)" ""; return; fi

  # the build with the rewrite
  ede "$t" 1
  held=$L/held.out
  if [ $name = outside ]; then
    write_slow "$t" 'def slow1 : Nat := 1\n'
    rm -f "$GATES/release" "$GATES/release.waiting"
    (cd "$t" && "$LAKE" build -v P.M) > "$held" 2>&1 &
    local pid=$!
    for _ in $(seq 600); do
      test -f "$GATES/release.waiting" && break
      sleep 0.1
    done
    if [ -f "$GATES/release.waiting" ] && kill -0 $pid 2>/dev/null && hook "$alt" "$t" && kill -0 $pid 2>/dev/null; then
      landed=yes
    fi
    mark=$L/rewritten
    touch "$mark"
    touch "$GATES/release"
    wait $pid && hrc=0 || hrc=$?
    cat "$held"
  else
    write_slow "$t" "def slow1 : Nat := 1\n$(hook_eval "$alt" "$t")\n"
    build_in "$t" "$held" -v P.M
    hrc=$rc
    grep -q 'Built P\.Slow' "$held" && landed=yes
    mark=$t/$LIB/D.olean
  fi
  local hd
  hd=$(grep -m1 'usage cutoff: decision P\.M:' "$held" || true)
  [ -n "$hd" ] && [ "$t/$LIB/M.trace" -nt "$mark" ] && decided=yes
  if [ $landed = no ]; then
    st="INVALID (the rewrite did not land in the middle of the build: P.Slow's compile did not hold or the hook failed)"
  elif ! same_d "$alt" "$t"; then
    st="INVALID (P.D's outputs after the build with the rewrite are not the other sources')"
  elif [ $hrc != 0 ] || grep -q 'Built P\.M' "$held" || [[ "$hd" != *": upToDate"* ]]; then
    st="INVALID (P.M was not kept in the build with the rewrite: exit $hrc, decision '${hd:-none logged}')"
  elif [ $decided = no ]; then
    st="INVALID (P.M was not decided after the rewrite: its trace is older than the rewrite)"
  fi
  if [ -n "$st" ]; then result $name "$st" "held build decision '${hd:-none}'"; return; fi

  # the edit, and the next build
  printf 'def sharedValue : Nat := 3\n' > "$t/P/D.lean"
  ede "$t" 2
  [ $name = compiletime ] && write_slow "$t" 'def slow1 : Nat := 1\n'
  touch "$GATES/release"
  next=$L/next.out
  build_in "$t" "$next" -v P.M
  nrc=$rc
  # a build from scratch of the other sources: the tree's sources now
  mkdir -p "$f"
  cp "$t/lakefile.toml" "$f/"
  cp -r "$t/P" "$f/"
  fresh=$L/fresh.out
  build_in "$f" "$fresh" P.M
  frc=$rc
  local nd dn
  nd=$(grep -m1 'usage cutoff: decision P\.M:' "$next" || true)
  dn=$(grep -m1 -oE '(Replayed|Built) P\.D\b' "$next" || true)
  local detail="held build: '$hd', P.D's outputs the other sources'; next build: ${dn:-P.D neither replayed nor built},"
  detail+=" exit $nrc, '${nd:-no decision}', errors [$(errors "$next" | tr '\n' ' ')]; from scratch: exit $frc,"
  detail+=" errors [$(errors "$fresh" | tr '\n' ' ')]"
  if [ -z "$nd" ]; then
    st="INVALID (the edit did not send P.M to its check)"
  elif [ $frc = 0 ] || ! errors "$fresh" | grep -q 'P/M\.lean'; then
    st="INVALID (the build from scratch of the other sources did not fail at P/M.lean)"
  elif grep -q 'Replayed P\.M' "$next" || [[ "$nd" == *": upToDate"* ]]; then
    st="GAP (the next build kept P.M with a stale value)"
  elif [ $nrc != $frc ] || [ "$(errors "$next")" != "$(errors "$fresh")" ]; then
    st="GAP (the next build's result is not a build from scratch's of the other sources)"
  elif ! same_oleans "$f" "$t"; then
    st="GAP (the next build left other .olean files or bytes than a build from scratch of the other sources)"
  else
    st="NO GAP"
  fi
  result $name "$st" "$detail"
}

for c in ${CASES:-outside compiletime}; do
  echo "=== $c"
  row $c
done

echo "LAYER1-SUMMARY: [$(IFS=,; echo "${results[*]}" | sed 's/\]\[/], [/g')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in *'"NO GAP"]') ;; *) ok=0 ;; esac
done
[ "$ok" = 1 ]
