#!/usr/bin/env bash
source ../common.sh
# A build that misses the artifact cache by input hash looks up the cache's earlier compiles of the same module
# with the same local inputs (source, options, toolchain, ...: the usage index), checks each with the usage
# cutoff's check against the current imports, and on a pass restores its outputs instead of compiling.
#
# Each case runs in its own directory under `work/`, with a Lake cache of its own that one or more fresh package
# directories share. Restored and cached outputs are read-only hard links into the cache, so a case edits one by
# replacing it, never by writing through it. `./test.sh CASE...` runs only the cases listed (e.g. `./test.sh 4 6a`).
./clean.sh
LAKEFILE="$PWD/lakefile.toml"
STUB="$PWD/stub.sh"
mkdir -p work && cd work
# The files that hold and release builds (case 6a's `waiter`): under /tmp, which no compile's read record holds, so that
# they are not inputs of the modules that wait on them
GATES=$(mktemp -d /tmp/lake-usageCutoffCrossTree-XXXXXX)
trap 'rm -rf "$GATES"' EXIT
unset LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE LAKE_USAGE_CUTOFF
# The cutoff is off by default; every case except the explicit cutoff-off control runs it on.
export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true

OUT=.lake/build/lib/lean/Test
ALL="Test.B Test.C Test.D Test.E Test.G"

# mkpkg DIR [A] -- the filling sources in package dir DIR, with `def a := A` (default 1): `A` defines `a`, `ta`
# and `a3`; `B`, `C` and `D` import `A` and `X` and use `a`, `a3`, and `ta` (and `a`); `E` imports `B`; `MS` is
# a module-system file whose macro `mkms` `G` (importing `MS` and `X`) uses, so `MS` is one of `G`'s `extra` modules
mkpkg() {
  mkdir -p "$1/Test"
  # writable, since cases append to it: `cp` keeps the mode of the checked-in file, which CI makes read-only
  cp "$LAKEFILE" "$1/lakefile.toml"
  chmod u+w "$1/lakefile.toml"
  seta "$1" "${2:-1}"
  printf 'def x := 0\n' > "$1/Test/X.lean"
  printf 'import Test.A\nimport Test.X\ndef b := a + 1\n' > "$1/Test/B.lean"
  printf 'import Test.A\nimport Test.X\ndef c := a3\n' > "$1/Test/C.lean"
  printf 'import Test.A\nimport Test.X\ntheorem td : a = 1 := ta\n' > "$1/Test/D.lean"
  printf 'import Test.B\ndef e := b + 1\n' > "$1/Test/E.lean"
  printf 'module\npublic section\nmacro "mkms" : term => `(1)\n' > "$1/Test/MS.lean"
  printf 'import Test.MS\nimport Test.X\ndef g : Nat := mkms\n' > "$1/Test/G.lean"
}
# seta DIR V [PROOF] -- `A` with `def a := V`, and `ta` proved by PROOF (default `sorry`)
seta() { printf 'def a := %s\ntheorem ta : a = 1 := %s\ndef a3 := 7\n' "$2" "${3:-sorry}" > "$1/Test/A.lean"; }
# edx DIR [V] -- "the unused edit": `X` gains `def x2 := V` (default 1), which no module uses, and which gives every
# module above `X` a new input hash
edx() { printf 'def x := 0\ndef x2 := %s\n' "${2:-1}" > "$1/Test/X.lean"; }
# setnum DIR -- `A` also defines a private constant and a macro whose expansion names a hygienic one, and `B` uses
# both, so `B`'s `.usage` records names with numeric components (`_private.….0.Secret`, `…._hygCtx._hyg.3`)
setnum() {
  cat >> "$1/Test/A.lean" <<'EOS'
private def Secret : Type := Nat
def pubv : Secret := (5 : Nat)
macro "mkt" n:ident : command => `(structure Hid where v : Nat
  def $n : Hid := ⟨3⟩)
mkt hv
EOS
  printf 'import Test.A\nimport Test.X\ndef bv := pubv\ndef bh := hv\ndef b := a + 1\n' > "$1/Test/B.lean"
}

# (sed, not jq: entries and traces are pretty-printed, one key per line)
depHash() { sed -n 's/.*"depHash": *"\([0-9a-f]*\)".*/\1/p' "$1"; }
entryArt() { sed -n "s/.*\"$2\": *\"\\([^\"]*\\)\".*/\\1/p" "$1"; }
# entry DIR MOD [OUTDIR] -- the cache's outputs entry for MOD's current input hash in package dir DIR
entry() { echo "$LAKE_CACHE_DIR/outputs/${PKG:-test}/$(depHash "$1/${3:-$OUT}/$2.trace").json"; }
# idxdir DIR MOD -- MOD's usage-index directory: its package's, under the local hash its `.usekey` in DIR records (in
# its pack)
idxdir() {
  echo "$LAKE_CACHE_DIR/usage-index/${PKG:-test}/$(usepack_part "$1/${3:-$OUT}/$2.usepack" k | sed -n 's/.*"local":"\([0-9a-f]*\)".*/\1/p')"
}
# idxname DIR MOD [OUTDIR] -- the name of the usage-index file of the compile whose outputs DIR's entry for MOD names:
# the file of its directory that names the same pack (a file is named by the dependency state its key records)
idxname() {
  local p f
  p=$(entryArt "$(entry "$1" "$2" "${3:-}")" p)
  for f in "$(idxdir "$1" "$2" "${3:-}")"/*.json; do
    if grep -qF "\"$p\"" "$f"; then basename "$f"; return; fi
  done
  return 1
}
# idxfiles -- every file under the cache's usage index, one per line
idxfiles() { if [ -d "$LAKE_CACHE_DIR/usage-index" ]; then (cd "$LAKE_CACHE_DIR" && find usage-index -type f | sort); fi; }
# idxcount DIR MOD -- how many compiles MOD's usage-index directory records
idxcount() { find "$(idxdir "$1" "$2")" -maxdepth 1 -name '*.json' | wc -l; }
# joblog MOD [FILE] -- what a build's output (FILE, default `produced.out`) prints for MOD's job: its caption line
# and the log after it, up to the next job's caption
joblog() {
  awk -v m=" $1" '/^[^ ]+ \[[0-9]+\/[0-9]+\]/ {
    s = $0; sub(/ \([0-9.]+m?s\)$/, "", s); show = substr(s, length(s) - length(m) + 1) == m }
    show' "${2:-produced.out}"
}
# jobhas MOD TEXT [FILE] / jobnot MOD TEXT [FILE] -- MOD's job prints TEXT / does not
jobhas() { joblog "$1" "${3:-produced.out}" > job.out; match_text "$2" job.out; }
jobnot() { joblog "$1" "${3:-produced.out}" > job.out; no_match_text "$2" job.out; }

# 1. A hit when only an unused import changed: no tree built B and G against the edited `X`, and the cache's
# compiles of them pass the cutoff's check. G's `extra` module `MS` is a module-system file, whose `.usekey` the
# check does not read.
case1() {
  mkpkg f
  test_run -d f build $ALL
  # (premise) the macro's module reaches G's `extra`, as `usageCutoff` shows for a non-module file
  test_cmd_out '"extra":[[["Test","MS"],"' usepack_part f/$OUT/G.usepack k
  # each module keeps its usage-cutoff records in one file, its pack, with no `.hash` file
  usepack_alone f/$OUT/B f/$OUT/G
  mkpkg t
  edx t
  lake_out -d t build -v Test.B Test.G
  no_match_text "Built Test.B" produced.out
  jobhas Test.B "Reused Test.B"
  jobhas Test.B "usage index: restored"
  jobhas Test.B "1 candidates, 1 parsed, 1 fully checked"
  test_cmd cmp f/$OUT/B.olean t/$OUT/B.olean
  jobhas Test.G "usage index: restored"
  no_match_text "Built Test.G" produced.out
}

# 2. A miss when a used constant changed meaning, found by the pre-filter: a theorem's proof (part of its
# meaning), then a definition's value. C, which uses neither, hits in the same build.
case2() {
  mkpkg f
  test_run -d f build $ALL
  mkpkg t
  edx t
  seta t 1 rfl
  lake_out -d t build -v Test.C Test.D
  jobhas Test.C "usage index: restored"
  jobhas Test.D "usage index: no match (1 candidates, 1 parsed, 0 fully checked"
  jobhas Test.D "0 importees bound"
  jobhas Test.D "Built Test.D"
  mkpkg t2 2
  edx t2
  lake_out -d t2 build -v Test.B Test.C
  jobhas Test.C "usage index: restored"
  jobhas Test.B "usage index: no match ("
  jobhas Test.B "0 fully checked"
  jobhas Test.B "Built Test.B"
}

# 3. Other local inputs give another index directory: another source of B (C hits in the same build), other
# options, and the cutoff off, which also writes nothing to the index
case3() {
  mkpkg f
  test_run -d f build $ALL
  mkpkg t
  edx t
  printf 'import Test.A\nimport Test.X\ndef b := a + 2\n' > t/Test/B.lean
  lake_out -d t build -v Test.B Test.C
  jobhas Test.C "usage index: restored"
  jobhas Test.B "Built Test.B"
  jobnot Test.B "usage index"
  mkpkg t2
  edx t2
  printf '[leanOptions]\nmaxRecDepth = 1000\n' >> t2/lakefile.toml
  lake_out -d t2 build -v Test.B
  match_text "Built Test.B" produced.out
  no_match_text "usage index" produced.out
  idxfiles > idx-before.txt
  mkpkg t3
  edx t3
  LAKE_USAGE_CUTOFF=0 lake_out -d t3 build -v Test.B
  match_text "Built Test.B" produced.out
  no_match_text "usage index" produced.out
  idxfiles > idx-after.txt
  test_cmd cmp idx-before.txt idx-after.txt
}

# 4. A damaged candidate: its `.c` (checked after the restore), then, with a cache of its own, its `.olean` (bound
# by the check), each replaced in the cache by other bytes. The entry is quarantined, and B builds; C, which does not
# import B, hits in the same build.
case4() {
  local round file art
  for round in c olean; do
    export LAKE_CACHE_DIR="$PWD/cache-$round"
    mkpkg f-$round
    test_run -d f-$round build $ALL
    if [ $round = c ]; then file=f-$round/.lake/build/ir/Test/B.c; else file=f-$round/$OUT/B.olean; fi
    art="$(cat "$file.hash").$round"
    # `cat`, not `cp`: the output is a read-only link into the cache, whose mode `cp` would copy
    cat "$LAKE_CACHE_DIR/artifacts/$art" > good.tmp
    { cat good.tmp; printf '\n/* replaced */\n'; } > bad.tmp
    mv -f bad.tmp "$LAKE_CACHE_DIR/artifacts/$art"
    mkpkg t-$round
    edx t-$round
    lake_out -d t-$round build -v Test.B Test.C
    jobhas Test.C "usage index: restored"
    jobhas Test.B "warning: usage index: $LAKE_CACHE_DIR/artifacts/$art"
    test_exp -f "$LAKE_CACHE_DIR/quarantine/$art.0"
    jobhas Test.B "usage index: no match (1 candidates, 1 parsed, 1 fully checked"
    jobhas Test.B "Built Test.B"
    if [ $round = olean ]; then
      # the compile's `.olean` takes the quarantined entry's place, with the bytes it had
      test_cmd cmp "$file" "$LAKE_CACHE_DIR/artifacts/$art"
    fi
  done
}

# 5. A hit records the restored outputs under the module's input hash (an alias), which the next lookup by input
# hash finds, in the same tree and in a fresh one
case5() {
  mkpkg f
  test_run -d f build $ALL
  mkpkg t
  edx t
  lake_out -d t build -v Test.B
  no_match_text "Built Test.B" produced.out
  jobhas Test.B "usage index: restored"
  test_exp -f "$(entry t B)"
  test_exp "$(entryArt "$(entry t B)" p)" = "$(entryArt "$(entry f B)" p)"
  lake_out -d t build -v Test.B
  no_match_text "Built" produced.out
  no_match_text "usage index" produced.out
  mkpkg t2
  edx t2
  lake_out -d t2 build -v Test.B
  jobhas Test.B "Reused Test.B"
  no_match_text "usage index" produced.out
}

# 6a. Another workspace rewrites a dependency the build has read: workspaces `a` and `b` require the same path
# dependency `D`, and each build holds only its own workspace's lock, so `b` rebuilds `D` while a build of `a` holds.
# `M0`'s lookup reads `D`'s records before the rewrite; then `D`'s `shared_eq` gets another proof (which leaves its
# closure as it was). `M`, which uses `shared_eq`, passes the pre-filter against what this build first read of `D`,
# and its full check, which reads `D` again, rejects it. `M2`, which uses only `otherValue`, is restored against the
# rewritten `D`. (Theorems keep `D` out of a module's `extra` modules.)
case6a() {
  waiter() {
    printf '%s\n' '#eval do' \
      "  IO.FS.writeFile \"$GATES/ready\" \"\"" \
      '  for _ in [:600] do' \
      "    if ← System.FilePath.pathExists \"$GATES/release\" then return" \
      '    IO.sleep 100' \
      '  throw <| IO.userError "the test did not release the build"'
  }
  mka() {
    mkdir -p "$1/T"
    printf 'name = "a"\n[[require]]\nname = "shared"\npath = "../dep"\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
    printf 'def u := 0\n' > "$1/T/U.lean"
    printf 'import D\nimport T.U\ntheorem m0t : otherValue = 3 := rfl\n' > "$1/T/M0.lean"
    { printf 'import T.M0\nimport T.U\n'; waiter; } > "$1/T/Slow.lean"
    printf 'import T.Slow\nimport D\ntheorem kept : sharedValue = 1 := shared_eq\n' > "$1/T/M.lean"
    printf 'import T.Slow\nimport D\ntheorem m2t : otherValue = 3 := rfl\n' > "$1/T/M2.lean"
  }
  local d_src='def sharedValue : Nat := 1\ntheorem shared_eq : sharedValue = 1 := %s\ndef otherValue : Nat := 3\n'
  mkdir -p dep b
  printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n' > dep/lakefile.toml
  printf "$d_src" sorry > dep/D.lean
  printf 'name = "b"\n[[require]]\nname = "shared"\npath = "../dep"\n' > b/lakefile.toml
  # a copy of `a` fills the cache
  mka fill
  touch "$GATES/release"
  test_run -d fill build T.M T.M2
  test_run -d b build D
  # the tree under test: `U` and `Slow` gain a definition
  mka a
  printf 'def u2 := 0\n' >> a/T/U.lean
  printf 'def slow2 := 0\n' >> a/T/Slow.lean
  rm -f "$GATES/ready" "$GATES/release"
  "$LAKE" -d a build -v T.M T.M2 > race.log 2>&1 &
  local pid=$!
  for _ in $(seq 600); do
    test -f "$GATES/ready" && break
    sleep 0.1
  done
  test_exp -f "$GATES/ready"
  printf "$d_src" rfl > dep/D.lean
  test_run -d b build D
  touch "$GATES/release"
  local rc=0
  wait $pid || rc=$?
  cat race.log
  test_exp $rc = 0
  jobhas T.M0 "usage index: restored" race.log
  jobhas T.M "usage index: no match (1 candidates, 1 parsed, 1 fully checked" race.log
  jobhas T.M "Built T.M" race.log
  jobhas T.M2 "usage index: restored" race.log
  no_match_text "Built T.M2" race.log
}

# 6b. Concurrent writers of one module's index: 20 trees, two of them with the same sources, build B at once. The
# 19 states leave more than the files of 2 compiles and at most `usageIndexSize` (two writers that trim at once can
# remove more than needed), each complete.
case6b() {
  local i n f k v=
  for i in $(seq 20); do
    mkpkg t$i $((i < 20 ? i : 1))
    test_run -d t$i build Test.A Test.X
  done
  local pids=() rc=0
  for i in $(seq 20); do
    "$LAKE" -d t$i build Test.B > t$i.log 2>&1 &
    pids+=($!)
  done
  for i in $(seq 20); do
    wait ${pids[$((i - 1))]} || { rc=$?; cat t$i.log; }
  done
  test_exp $rc = 0
  local d
  d=$(idxdir t1 B)
  test_exp -d "$d"
  n=$(find "$d" -maxdepth 1 -name '*.json' | wc -l)
  # a trim removes only files with 16 newer ones in its listing, so most of the 16 newest stay
  test_exp "$n" -ge 3
  test_exp "$n" -le 16
  test_exp -z "$(find "$d" -name '*.tmp-*')"
  # every file is complete (when python3 can parse it) and names only artifacts in the cache
  for f in "$d"/*.json; do
    if command -v python3 > /dev/null; then
      test_cmd python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$f"
    fi
    test_cmd grep -qE '"p": *"[0-9a-f]{16}\.usepack"' "$f"
    for k in $(grep -oE '"[0-9a-f]{16}\.[a-z.]+"' "$f" | tr -d '"'); do
      test_exp -f "$LAKE_CACHE_DIR/artifacts/$k"
    done
  done
  # a fresh tree with the sources of a surviving file's compile, and the unused edit, which no tree built
  f=$(basename "$(ls -t "$d"/*.json | tail -n 1)")
  for i in $(seq 20); do
    if [ "$(idxname t$i B)" = "$f" ]; then v=$((i < 20 ? i : 1)); fi
  done
  test_exp -n "$v"
  mkpkg tf $v
  edx tf
  lake_out -d tf build -v Test.B
  jobhas Test.B "usage index: restored"
  no_match_text "Built Test.B" produced.out
}

# 7. A tree with a stale previous build of its own: T builds the filling sources with `a := 1`, then another tree
# builds them with `a := 2`. In T, the lookup runs after the cutoff's same-tree check fails: on `a` (7a), on outputs
# that are not what the trace describes (7b), and without outputs (7c). The lookup binds only the importees the
# same-tree check did not: it stops at `A`'s `a`, before it binds `X`. 7d: B's own outputs pass the same-tree check.
case7() {
  mkpkg T
  test_run -d T build Test.B
  mkpkg f 2
  test_run -d f build Test.B
  # 7a
  seta T 2
  edx T 1
  lake_out -d T build -v Test.B
  jobhas Test.B "usage index: restored"
  jobhas Test.B "1 importees bound"
  no_match_text "Built Test.B" produced.out
  # 7b
  edx T 2
  cat T/$OUT/B.ilean > good.tmp
  { cat good.tmp; printf '\n/* replaced */\n'; } > bad.tmp
  mv -f bad.tmp T/$OUT/B.ilean
  lake_out -d T build -v Test.B
  jobhas Test.B "usage index: restored"
  no_match_text "Built Test.B" produced.out
  test_cmd cmp good.tmp T/$OUT/B.ilean
  # 7c
  edx T 3
  rm -f T/$OUT/B.olean
  lake_out -d T build -v Test.B
  jobhas Test.B "usage index: restored"
  no_match_text "Built Test.B" produced.out
  # 7d
  edx T 4
  lake_out -d T build -v Test.B
  jobhas Test.B "Replayed Test.B"
  jobnot Test.B "usage index"
}

# 8. A chain of hits: E's check reads the `.usage` and `.usekey` (in the pack) that B's hit restored
case8() {
  mkpkg f
  test_run -d f build $ALL
  mkpkg t
  edx t
  lake_out -d t build -v Test.E
  jobhas Test.B "usage index: restored"
  jobhas Test.E "usage index: restored"
  jobhas Test.E "1 parsed, 1 fully checked"
  no_match_text "Built Test.E" produced.out
}

# 9. A module's index keeps the 16 most recently written compiles (`usageIndexSize`), and a hit rewrites the file of
# the compile it restores, which makes it recent again. t's compiles of `a := 1` to `17` are 17 states of B: the
# first one's file and record go. The `a := 2` compile is then the oldest of the 16, so t2's hit restores the last
# candidate the lookup tries, and makes it the newest: t3's compile of `a := 18` then removes `a := 3`'s file.
case9() {
  local v names=()
  mkpkg t
  for v in $(seq 17); do
    seta t $v
    test_run -d t build Test.B
    names[$v]=$(idxname t B)
  done
  local d
  d=$(idxdir t B)
  test_exp -d "$d"
  test_exp "$(idxcount t B)" = 16
  test_exp ! -e "$d/${names[1]}"
  test_exp ! -e "$d/${names[1]%.json}.pre"
  test_exp -f "$d/${names[2]}"
  test_exp -f "$d/${names[17]%.json}.pre"
  test_exp -f "$d/${names[17]}"
  mkpkg t2 2
  edx t2
  lake_out -d t2 build -v Test.B
  jobhas Test.B "usage index: restored"
  jobhas Test.B "(16 candidates,"
  jobhas Test.B "at rank 16"
  mkpkg t3 18
  edx t3
  lake_out -d t3 build -v Test.B
  jobhas Test.B "usage index: no match (16 candidates"
  jobhas Test.B "Built Test.B"
  test_exp -f "$d/${names[2]}"
  test_exp ! -e "$d/${names[3]}"
  test_exp -f "$d/$(idxname t3 B)"
  test_exp "$(idxcount t B)" = 16
}

# 10. No lookup and no index write without a writable cache and restored artifacts (each tree has its own value of
# the unused edit, so each misses by input hash)
case10() {
  mkpkg f
  test_run -d f build $ALL
  idxfiles > idx-fill.txt
  mkpkg ta
  edx ta 1
  LAKE_RESTORE_ARTIFACTS=false lake_out -d ta build -v Test.B
  match_text "Built Test.B" produced.out
  no_match_text "usage index" produced.out
  idxfiles > idx.txt
  test_cmd cmp idx-fill.txt idx.txt
  mkpkg tb
  edx tb 2
  # without `LAKE_ARTIFACT_CACHE`, the cache is read but not written
  (unset LAKE_ARTIFACT_CACHE; lake_out -d tb build -v Test.B)
  match_text "Built Test.B" produced.out
  no_match_text "usage index" produced.out
  idxfiles > idx.txt
  test_cmd cmp idx-fill.txt idx.txt
  mkpkg tc
  edx tc 3
  lake_out -d tc build -v Test.B
  jobhas Test.B "usage index: restored"
}

# 11. Outputs a kept-module check accepted. `P.B` uses `A.w`: compiled while `A.w := 1 - 1`, then kept while
# `A.w := 2 - 2`, which indexes the same `.olean` again, with a kept key and lineage (`kf`). Once `A.w` is `1 - 1`
# again, both pass the check: the compile is restored, not the kept outputs, whose key makes importers distrust the
# module's `.usage`, and so is it for a module `LAKE_KEPT_EXCLUDE` lists. With the compile's index file gone (as a
# trim removes it), only the kept outputs pass: they are restored and keep their lineage, in the trace, the alias and
# `-o`.
case11() {
  mkp() {
    mkdir -p "$1/P"
    printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > "$1/lakefile.toml"
    printf 'import P.A\ntheorem B.ok : A.w = 0 := rfl\ndef B.u : Nat := A.w\n' > "$1/P/B.lean"
    setw "$1" "$2" "$3"
  }
  setw() { rm -f "$1/P/A.lean"; printf 'def A.v : Nat := %s\ndef A.w : Nat := %s - %s\n' "$2" "$3" "$3" > "$1/P/A.lean"; }
  local POUT=.lake/build/lib/lean/P c0
  PKG=p
  mkp k 1 1
  test_run -d k build P.B
  c0=$(idxname k B $POUT)
  test_exp -f "$(idxdir k B $POUT)/$c0"
  setw k 2 2
  LAKE_KEPT_CHECKER="$STUB" test_out "Checked P.B" -d k build P.B
  test_cmd grep -q '"kf"' k/$POUT/B.trace
  test_exp "$(find "$(idxdir k B $POUT)" -name '*.json' | wc -l)" = 2
  mkp t 3 1
  lake_out -d t build -v P.B
  jobhas P.B "usage index: restored ${c0%.json} ("
  test_cmd_fails grep -q '"kf"' t/$POUT/B.trace
  printf 'P.B\n' > exclude
  mkp t2 4 1
  LAKE_KEPT_EXCLUDE="$PWD/exclude" lake_out -d t2 build -v P.B
  jobhas P.B "usage index: restored ${c0%.json} ("
  test_cmd_fails grep -q '"kf"' t2/$POUT/B.trace
  test_cmd rm "$(idxdir k B $POUT)/$c0"
  mkp t3 5 1
  lake_out -d t3 build -v P.B
  jobhas P.B "usage index: restored"
  test_cmd grep -q '"kf"' t3/$POUT/B.trace
  test_cmd grep -q '"kf"' "$(entry t3 B $POUT)"
  test_run -d t3 build P.B -o "$PWD/o.jsonl"
  test_cmd_out '"kf"' grep -F "\"$(depHash t3/$POUT/B.trace)\"" o.jsonl
  # an excluded module takes no kept outputs: with only those indexed, it is compiled
  mkp t4 6 1
  LAKE_KEPT_EXCLUDE="$PWD/exclude" lake_out -d t4 build -v P.B
  jobhas P.B "Built P.B"
  jobnot P.B "usage index: restored"
}

# 12. A candidate whose cached `.olean` cannot be read when the check hashes it (here it has no read permission: the
# file is there for the resolve, but its open fails, as it does for an entry another process deletes in between) is
# a miss: B is compiled, and the build succeeds. C, in the same build, is restored.
case12() {
  local art
  mkpkg f
  test_run -d f build $ALL
  art="$LAKE_CACHE_DIR/artifacts/$(cat f/$OUT/B.olean.hash).olean"
  test_cmd chmod 000 "$art"
  if cat "$art" > /dev/null 2>&1; then
    echo "SKIPPED: the entry is still readable (running as root?)"
  else
    mkpkg t
    edx t
    lake_out -d t build -v Test.B Test.C
    jobhas Test.C "usage index: restored"
    jobhas Test.B "usage index: no match (1 candidates, 1 parsed, 1 fully checked"
    jobhas Test.B "Built Test.B"
  fi
  test_cmd chmod 444 "$art"
}

# 13. The pre-filter reads a candidate's compact usage record (`<name>.pre`, which the index writes beside the
# compile's file), not its `.usage`: with the cached `.usage` (in the cached pack) replaced by bytes that do not parse,
# the candidate still passes the pre-filter, and the check, which reads the `.usage` by the digest the key records,
# rejects it, so B builds. (Reading the `.usage`, the pre-filter rejects it unchecked: `0 fully checked`.) C is
# restored.
case13() {
  local art
  mkpkg f
  test_run -d f build $ALL
  test_exp -f "$(idxdir f B)/$(idxname f B | sed 's/\.json$/.pre/')"
  art="$LAKE_CACHE_DIR/artifacts/$(entryArt "$(entry f B)" p)"
  test_exp -f "$art"
  printf 'not a usage record\n' > bad.tmp
  test_cmd usepack_set "$art" u bad.tmp
  mkpkg t
  edx t
  lake_out -d t build -v Test.B Test.C
  jobhas Test.C "usage index: restored"
  jobhas Test.B "usage index: no match (1 candidates, 1 parsed, 1 fully checked"
  jobhas Test.B "Built Test.B"
}

# 14. The same, for a candidate whose used constants carry names with numeric components: a private name
# (`_private.<module>.0.Secret`) and a macro's hygienic one (`Hid._@.Test.A.<n>._hygCtx._hyg.3`), which the record
# encodes through the name table's number branch. With the cached `.usage` (in the cached pack) replaced, only the
# record can carry them, so the pre-filter passes the candidate to the check (which rejects it on the `.usage`)
# exactly when they round-trip.
case14() {
  local art
  mkpkg f
  setnum f
  test_run -d f build Test.B Test.C
  # (premise) B's `.usage` names a private and a hygienic constant of A, both with a numeric component
  test_cmd_out '"_private","Test","A",0,"Secret"' usepack_part f/$OUT/B.usepack u
  test_cmd_out '"_hygCtx","_hyg",3' usepack_part f/$OUT/B.usepack u
  test_exp -f "$(idxdir f B)/$(idxname f B | sed 's/\.json$/.pre/')"
  art="$LAKE_CACHE_DIR/artifacts/$(entryArt "$(entry f B)" p)"
  printf 'not a usage record\n' > bad.tmp
  test_cmd usepack_set "$art" u bad.tmp
  mkpkg t
  setnum t
  edx t
  lake_out -d t build -v Test.B Test.C
  jobhas Test.C "usage index: restored"
  jobhas Test.B "usage index: no match (1 candidates, 1 parsed, 1 fully checked"
  jobhas Test.B "Built Test.B"
}

# 15. A compact record that no reader takes is written again. Emptied (what a crash can leave after the rename),
# B's record is not read, so the lookup of the unused edit parses its `.usage` instead; the hit records that compile
# again, under the `.usekey` it already has, and, finding no usable record, writes one: the record of the first
# compile, byte for byte.
case15() {
  local pre
  mkpkg f
  test_run -d f build Test.B
  pre="$(idxdir f B)/$(idxname f B | sed 's/\.json$/.pre/')"
  test_exp -s "$pre"
  test_cmd cp "$pre" pre-first
  : > "$pre"
  test_exp ! -s "$pre"
  mkpkg t
  edx t
  lake_out -d t build -v Test.B
  jobhas Test.B "usage index: restored"
  test_exp -s "$pre"
  test_cmd cmp pre-first "$pre"
}

# 20. One file per dependency state, and only for the module's own local inputs. Two compiles of B that differ only
# in their input hash (the unused edit of X, which B's usage does not record), so only in their key's `input`, record
# one file, named by the hash of their `.usekey` without its `input`. A compile with other local inputs never takes
# that file: the directory is per local-input hash (`Cache.usageIndexDir`), and both the pre-filter (`usagePrefilter`)
# and the check (`Module.usageVerdict`) compare the key's `local`. B with another source (a comment) and B with other
# options get other directories, and with the first file in such a B's directory, the pre-filter rejects it on its
# key.
case20() {
  local d f d3
  mkpkg t1
  edx t1 1
  test_run -d t1 build Test.B
  d=$(idxdir t1 B)
  f=$(idxname t1 B)
  # t2 compiles B again (t1's file is held aside, so no lookup finds it), at the same state, for another input hash
  test_cmd mv "$d/$f" held.json
  test_cmd mv "$d/${f%.json}.pre" held.pre
  mkpkg t2
  edx t2 2
  lake_out -d t2 build -v Test.B
  jobhas Test.B "Built Test.B"
  usepack_part "t1/$OUT/B.usepack" k > key1.tmp
  usepack_part "t2/$OUT/B.usepack" k > key2.tmp
  test_cmd_fails cmp -s key1.tmp key2.tmp
  test_exp "$(idxname t2 B)" = "$f"
  test_cmd mv held.json "$d/$f"
  test_cmd mv held.pre "$d/${f%.json}.pre"
  test_exp "$(find "$d" -maxdepth 1 -name '*.json' | wc -l)" = 1
  # another source of B: another directory, no candidate
  mkpkg t3
  printf -- '-- another source\n' >> t3/Test/B.lean
  edx t3 3
  lake_out -d t3 build -v Test.B
  jobhas Test.B "Built Test.B"
  jobnot Test.B "usage index:"
  d3=$(idxdir t3 B)
  test_exp "$d3" != "$d"
  # other options of B's library: another directory too
  mkpkg t5
  printf 'leanOptions = { maxRecDepth = 600 }\n' >> t5/lakefile.toml
  edx t5 5
  lake_out -d t5 build -v Test.B
  jobhas Test.B "Built Test.B"
  jobnot Test.B "usage index:"
  test_exp "$(idxdir t5 B)" != "$d"
  # t1's file in the directory of B's other source, alone: rejected on its key, unparsed and unchecked
  test_cmd rm -f "$d3"/*
  test_cmd cp "$d/$f" "$d/${f%.json}.pre" "$d3/"
  mkpkg t4
  printf -- '-- another source\n' >> t4/Test/B.lean
  edx t4 4
  lake_out -d t4 build -v Test.B
  jobhas Test.B "usage index: no match (1 candidates, 0 parsed, 0 fully checked"
  jobhas Test.B "Built Test.B"
}

# 16. A restored pack must have the bytes its entry records, as each other restored file must (with the usage-cutoff
# records it counts as an output, `Module.outputMismatches`): one whose `.resolved` is replaced in the cache by other
# bytes (under a header that records them, so the pack reads as a pack) is quarantined, and B builds. The edit changes
# the value of `x`, not what `X` provides, so B's check does not read the `.resolved`.
case16() {
  local art
  mkpkg f
  test_run -d f build Test.B
  art=$(entryArt "$(entry f B)" p)
  usepack_part "$LAKE_CACHE_DIR/artifacts/$art" v > good.tmp
  { cat good.tmp; printf 'replaced'; } > bad.tmp
  test_cmd usepack_set "$LAKE_CACHE_DIR/artifacts/$art" v bad.tmp
  mkpkg t
  printf 'def x := 5\n' > t/Test/X.lean
  lake_out -d t build -v Test.B
  jobhas Test.B "warning: usage index: $LAKE_CACHE_DIR/artifacts/$art"
  test_exp -f "$LAKE_CACHE_DIR/quarantine/$art.0"
  jobhas Test.B "usage index: no match (1 candidates, 1 parsed, 1 fully checked"
  jobhas Test.B "Built Test.B"
}

# 17. A state that comes back after other trees wrote, as when many trees share one cache: T compiles B at `a := 1`,
# then at `a := 2`, and ten other trees compile B at `a := 3` to `12`. Back at `a := 1`, with the unused edit (so
# that B misses the cache by input hash), T's own check fails (its outputs are of `a := 2`), and the lookup still
# finds the compile of `a := 1`, the oldest of the 12 files B's directory keeps: B is restored, not compiled.
case17() {
  local v
  mkpkg T
  test_run -d T build Test.B
  seta T 2
  test_run -d T build Test.B
  for v in $(seq 3 12); do
    mkpkg o$v $v
    test_run -d o$v build Test.B
  done
  test_exp "$(idxcount T B)" = 12
  seta T 1
  edx T
  lake_out -d T build -v Test.B
  jobhas Test.B "usage index: restored"
  jobhas Test.B "(12 candidates,"
  jobhas Test.B "at rank 12"
  no_match_text "Built Test.B" produced.out
}

# 18. A candidate is rejected from its record's header when the header shows other digests than the ones the lookup
# already found current: the first candidate goes through the whole pre-filter, which notes the current digests of
# each module it compares, and each later one is rejected before its entry, key or record body is read. T, whose
# outputs are of `a := 1`, comes to `a := 9`, which no tree compiled, while B's directory holds the compiles of
# `a := 1` to `8`: 8 candidates, the first parsed in full, 7 rejected by their header.
case18() {
  local v
  mkpkg T
  test_run -d T build Test.B
  for v in $(seq 2 8); do
    mkpkg o$v $v
    test_run -d o$v build Test.B
  done
  seta T 9
  lake_out -d T build -v Test.B
  jobhas Test.B "usage index: no match (8 candidates, 8 parsed, 0 fully checked"
  jobhas Test.B "; 7 rejected by their record's header"
  jobhas Test.B "Built Test.B"
}

# 19. Records the header cannot serve, read as the second candidate, after the first one's pre-filter filled the memo:
# one of format 1 (no header, as Lake wrote them before format 2) and one cut short inside its header. The lookup
# takes each through the whole pre-filter and restores B; the hit writes the format 1 record again in format 2. A
# format 1 record still decodes: with the cached `.usage` (in the cached pack) replaced by bytes that do not parse, it
# alone passes the candidate to the check (`1 fully checked`, as in case 13). An index file cut short is skipped.
case19() {
  local d p1u p1 p3 g
  mkpkg f
  test_run -d f build Test.B
  d=$(idxdir f B)
  p1="$d/$(idxname f B | sed 's/\.json$/.pre/')"
  p1u=$(entryArt "$(entry f B)" p)
  seta f 2
  test_run -d f build Test.B
  if command -v python3 > /dev/null; then
    # format 1: the `a := 1` record without its header, its magic's version byte 1
    test_cmd python3 - "$p1" << 'EOF'
import struct, sys
b = open(sys.argv[1], 'rb').read()
assert b[:5] == b'LKUP\x02', b[:5]
n = struct.unpack_from('<Q', b, 30)[0]
open(sys.argv[1], 'wb').write(b'LKUP\x01' + b[5:22] + b[38 + 24 * n:])
EOF
    test_cmd cp "$p1" v1.pre
    mkpkg t1
    edx t1 1
    lake_out -d t1 build -v Test.B
    jobhas Test.B "usage index: restored"
    jobhas Test.B "; 0 rejected by their record's header) at rank 2"
    test_cmd python3 -c 'import sys; assert open(sys.argv[1], "rb").read(5) == b"LKUP\x02"' "$p1"
    # the format 1 record decodes: the `.usage` it was made from no longer parses
    test_cmd cp v1.pre "$p1"
    printf 'not a usage record\n' > bad.tmp
    test_cmd usepack_set "$LAKE_CACHE_DIR/artifacts/$p1u" u bad.tmp
    mkpkg t2
    edx t2 2
    lake_out -d t2 build -v Test.B
    jobhas Test.B "usage index: no match (2 candidates, 2 parsed, 1 fully checked"
    jobhas Test.B "Built Test.B"
  fi
  # cut short inside its header, which counts more used modules than the file holds
  seta f 3
  test_run -d f build Test.B
  p3="$d/$(idxname f B | sed 's/\.json$/.pre/')"
  seta f 4
  test_run -d f build Test.B
  head -c 40 "$p3" > cut.tmp
  test_cmd mv cut.tmp "$p3"
  mkpkg t3 3
  edx t3 3
  lake_out -d t3 build -v Test.B
  jobhas Test.B "usage index: restored"
  jobhas Test.B "; 0 rejected by their record's header) at rank 2"
  no_match_text "Built Test.B" produced.out
  # an index file cut short, the newest: skipped, and an older one restored
  seta f 5
  test_run -d f build Test.B
  g=$(idxname f B)
  head -c 20 "$d/$g" > cut.tmp
  test_cmd mv cut.tmp "$d/$g"
  mkpkg t4 4
  edx t4 4
  lake_out -d t4 build -v Test.B
  jobhas Test.B "usage index: restored"
  no_match_text "Built Test.B" produced.out
}

runcase() {
  echo "=== case $1"
  mkdir -p "c$1"
  (
    cd "c$1"
    export LAKE_CACHE_DIR="$PWD/cache"
    "case$1"
  )
}

if [ $# = 0 ]; then set -- 1 2 3 4 5 6a 6b 7 8 9 10 11 12 13 14 15 16 17 18 19 20; fi
for c in "$@"; do runcase "$c"; done

rm -f produced.out
