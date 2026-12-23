#!/usr/bin/env bash
# The usage cutoff's facts: closure records shared between checks, the readers of its files, and the walks over
# toolchain modules. `sN/test.sh` runs slice N of 8. Slice 1 runs every check. Each slice builds workspace `c`
# again and runs the layout reader's check, which takes most of the time, on its share of `c`'s `.usage` records
# (every `SLICES`-th by name from the Nth) and of the generated texts (`usagelayout.lean`), so ctest runs the
# shares at once.
facts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$facts_dir/../common.sh"

rm -rf work
mkdir work
cd work
# The files that release held builds (`waiter` and the like) and the `.waiting` files that held compiles write: outside
# the compiles, which the runtime holds (`hold_eval`), so that the modules that wait keep their keys. A module that only
# signals that it compiles holds at a gate that is always open (`j-go`, `t12-j-go`): its `.waiting` is the signal.
GATES=$(mktemp -d /tmp/lake-usageCutoffFacts-XXXXXX)
trap 'rm -rf "$GATES"' EXIT
touch "$GATES/j-go" "$GATES/t12-j-go"
export LAKE_TEST_HOLD_AFTER="lake-test-hold-release=$GATES/release;lake-test-hold-facts-j=$GATES/j-go;\
lake-test-hold-facts-late=$GATES/j-go.waiting;lake-test-hold-t12-j=$GATES/t12-j-go;\
lake-test-hold-t12-gate=$GATES/t12-release;lake-test-hold-pm=$GATES/pm-release"

if [ "$SLICE" = 1 ]; then
# The record of an importee's read is pure, so this direct check isolates it from later closure checks.
test_out "ok" env lean "$facts_dir/project.lean"
# The reader of `.resolved` sidecars agrees with the reference reader on tables, truncations, changed and appended bytes.
test_out "ok" env lean "$facts_dir/resolved.lean"
fi

# Store the Lake cache in the test directory, never the system cache
export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
# The checks' `usage cutoff: decision ...` and `fact ... taken` lines that the test matches (with `-v`)
export LAKE_USAGE_CUTOFF_TRACE=1

# Workspaces `a`, `b` and `dep`: slice 1 alone
if [ "$SLICE" = 1 ]; then
# A check takes a closure module's records from an earlier read of the same build (`Lake.readImports`) only if each file
# they were read from has the recorded stamp after the check started. Workspaces `a` and `b` require the same path
# dependency `dep`; each build holds only its own workspace's lock, so `b` can rewrite `dep` during a build of `a`.
mkdir -p dep a/T b
printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n' > dep/lakefile.toml
printf 'def sharedValue : Nat := 1\n' > dep/D.lean
for ws in a b; do
  printf 'name = "%s"\n[[require]]\nname = "shared"\npath = "../dep"\n' $ws > $ws/lakefile.toml
done
printf '[[lean_lib]]\nname = "T"\n' >> a/lakefile.toml

# A line that holds the compile of the module it is in until the test creates `release` (it writes `release.waiting`).
waiter() { hold_eval release; }

# `T.E` and `T.X` read `D` early in a build of `a`, and publish its records. `T.Slow` holds the build and does not import
# `D`, so that no read of `D` comes between a rewrite of `D` during the hold and the check of `T.M`, which waits for
# `T.Slow` and uses `sharedValue`. The edits of a round change only values, so `T.M`'s closure stays and it is checked.
write_a() {
  printf 'import D\ndef early : Nat := sharedValue + %s\n' $1 > a/T/E.lean
  printf 'import T.E\nimport D\ndef xs : Nat := %s\n' $1 > a/T/X.lean
  { waiter; printf 'def slow : Nat := %s\n' $1; } > a/T/Slow.lean
}
printf 'import T.Slow\nimport T.X\nimport D\ntheorem kept : sharedValue = 1 := rfl\n' > a/T/M.lean
write_a 0
touch "$GATES/release"
(cd a && test_run build T.M)
(cd b && test_run build D)

# Builds `T.M` in `a` after an edit of `T.E`, `T.X` and `T.Slow`. Once `T.Slow` holds and `T.X` is done (its trace is
# written; every read of `D` before the hold is then over), runs `$1` and releases the build. Sets `rc` to its status;
# its output is `race.log`.
round=0
race() {
  rm -f "$GATES/release.waiting" "$GATES/release"
  round=$((round + 1))
  write_a $round
  # stamps older than two seconds stand for their bytes on every file system, so `D`'s reads give records
  sleep 3
  touch started
  (cd a && "$LAKE" build -v T.M) > race.log 2>&1 &
  pid=$!
  for _ in $(seq 600); do
    test -f "$GATES/release.waiting" && test a/.lake/build/lib/lean/T/X.trace -nt started && break
    sleep 0.1
  done
  test_exp -f "$GATES/release.waiting"
  test_exp a/.lake/build/lib/lean/T/X.trace -nt started
  eval "$1"
  touch "$GATES/release"
  wait $pid && rc=0 || rc=$?
  cat race.log
}

# Rebuilds `dep` from its source in `b`, after a test left other `.olean` bytes or no outputs.
reset_d() {
  printf 'def sharedValue : Nat := 1\n' > dep/D.lean
  rm -f dep/.lake/build/lib/lean/D.*
  (cd b && test_run build D)
}

# A control: `D` is rewritten with the same `sharedValue`, and `T.M` is replayed.
race 'printf "def sharedValue : Nat := 1\ndef other : Nat := 0\n" > dep/D.lean; (cd b && test_run build D)'
test_exp $rc = 0
match_text "Replayed T.M" race.log
match_pat 'closure records taken from earlier reads [1-9]' race.log
reset_d

# `D` is rewritten in another workspace after this build read it, and before `T.M` is checked: the records of `D` read
# before the rewrite are not taken, so `T.M` is compiled against the new `D` and its proof fails, as from scratch.
race 'printf "def sharedValue : Nat := 2\n" > dep/D.lean; (cd b && test_run build D)'
no_match_pat 'usage cutoff: decision T\.M fact imports .*D' race.log
test_exp $rc != 0
no_match_text "Replayed T.M" race.log
match_text "T/M.lean" race.log
reset_d

# The same with only `D.olean` rewritten behind Lake's back (`lean -o`), its `.usekey` unchanged: a record of `D` binds its
# `.olean`'s stamp too, so `T.M` does not take it; `D`'s key does not describe the new `.olean`, so `T.M` compiles.
race 'printf "def sharedValue : Nat := 2\n" > dep/D.lean
  (cd dep && "$LAKE" env lean D.lean -o .lake/build/lib/lean/D.olean)
  printf "def sharedValue : Nat := 1\n" > dep/D.lean'
test_exp $rc != 0
no_match_text "Replayed T.M" race.log
match_text "T/M.lean" race.log
reset_d

# A module that fails: `b`'s rebuild of `D` fails during the hold, and removes `D`'s outputs first. `T.M` does not take the
# records of `D` read before, so it is not replayed over a `D` that no longer has outputs; its compile fails, as today.
race 'printf "def sharedValue : Nat := true\n" > dep/D.lean; (cd b && "$LAKE" build D || true)'
test_exp $rc != 0
no_match_text "Replayed T.M" race.log
reset_d

# A record that one check published reaches a later check. `T.Late` waits until `T.J` compiles, which is after
# `T.J`'s check published `D`'s record, so `T.K`'s check takes that record (its decision line names `D`), and `T.K`,
# which uses nothing that changed, is replayed; `project.lean` checks the binding the record holds.
# `T.J` writes `facts_ready` as it compiles (`hold_eval facts-j`, at an open gate), and `T.Late` waits for it
facts_ready="$GATES/j-go.waiting"
wait_for_facts() { hold_eval facts-late; }
write_j() {
  { printf 'import D\n'; hold_eval facts-j; printf 'def j : Nat := sharedValue + %s\n' "$1"; } > a/T/J.lean
}
write_late() {
  { wait_for_facts; printf 'def late : Nat := %s\n' "$1"; } > a/T/Late.lean
}
write_j 0
write_late 0
printf 'import T.Late\nimport D\ntheorem k : sharedValue = 1 := rfl\n' > a/T/K.lean
touch "$facts_ready"
(cd a && test_run build T.J T.K)
rm -f "$facts_ready"
write_j 1
write_late 1
sleep 3
(cd a && "$LAKE" build -v T.J T.K) > shared.log 2>&1 && rc=0 || rc=$?
cat shared.log
test_exp $rc = 0
match_text "usage cutoff: decision T.K fact imports D" shared.log
match_text "Replayed T.K" shared.log
no_match_text "Built T.K" shared.log
reset_d

# Many importers of one module checked at once take its records concurrently: every run gives every importer the same
# verdict, replayed after an edit they do not use, compiled (and failing) after one they do.
mkdir -p a/F
printf '[[lean_lib]]\nname = "F"\n' >> a/lakefile.toml
printf 'def fv : Nat := 1\n' > a/F/Base.lean
for i in $(seq 48); do
  printf 'import F.Base\nimport D\ntheorem f%s : fv + sharedValue = 2 := rfl\n' $i > a/F/I$i.lean
done
printf 'import F.Base\n' > a/F.lean
for i in $(seq 48); do printf 'import F.I%s\n' $i >> a/F.lean; done
(cd a && test_run build -v F)
for r in $(seq 5); do
  printf 'def fv : Nat := 1\ndef unused%s : Nat := 0\n' $r > a/F/Base.lean
  sleep 3
  (cd a && "$LAKE" build -v F) > fan.log 2>&1 || { cat fan.log; test_exp false; }
  [ "$(grep -c 'Replayed F.I' fan.log)" = 48 ] || cat fan.log
  test_exp "$(grep -c 'Replayed F.I' fan.log)" = 48
  printf 'def fv : Nat := 2\n' > a/F/Base.lean
  (cd a && "$LAKE" build -v F) > fan.log 2>&1 && rc=0 || rc=$?
  test_exp $rc != 0
  no_match_text "Replayed F.I" fan.log
  test_exp "$(grep -o 'error: \./F/I[0-9]*.lean' fan.log | sort -u | wc -l)" = 48
  printf 'def fv : Nat := 1\n' > a/F/Base.lean
  (cd a && test_run build F)
done

# A module that fails in this build: its importers are not checked (they fail as its dependents, as today), and a module
# that does not import it is still replayed. Once it is fixed, its importer is checked against its new outputs.
mkdir -p a/G
printf '[[lean_lib]]\nname = "G"\n' >> a/lakefile.toml
printf 'def ga : Nat := 1\n' > a/G/A.lean
printf 'import G.A\ndef gf : Nat := ga\n' > a/G/F.lean
printf 'import G.F\ntheorem gg : gf = 1 := rfl\n' > a/G/G.lean
printf 'import G.A\ntheorem gh : ga = 1 := rfl\n' > a/G/H.lean
printf 'import G.G\nimport G.H\n' > a/G.lean
(cd a && test_run build G)
printf 'def ga : Nat := 1\ndef gb : Nat := 0\n' > a/G/A.lean
printf 'import G.A\ndef gf : Nat := true\n' > a/G/F.lean
sleep 3
(cd a && "$LAKE" build -v G) > fail.log 2>&1 && rc=0 || rc=$?
cat fail.log
test_exp $rc != 0
match_text "G/F.lean" fail.log
no_match_text "Replayed G.G" fail.log
no_match_text "Built G.G" fail.log
match_text "Replayed G.H" fail.log
printf 'import G.A\ndef gf : Nat := ga\n' > a/G/F.lean
(cd a && "$LAKE" build -v G) > fixed.log 2>&1 || { cat fixed.log; test_exp false; }
cat fixed.log
match_text "Built G.F" fixed.log
match_text "Replayed G.G" fixed.log
printf 'import G.A\ndef gf : Nat := ga + 1\n' > a/G/F.lean
(cd a && "$LAKE" build -v G) > fixed.log 2>&1 && rc=0 || rc=$?
cat fixed.log
test_exp $rc != 0
no_match_text "Replayed G.G" fixed.log
match_text "G/G.lean" fixed.log
fi

# One package, `c`, for the cases below.
mkdir -p c/C
printf 'name = "c"\n[[lean_lib]]\nname = "C"\n' > c/lakefile.toml

# The setup of a non-`module` importer comes from the slot walk over the build's cells of its closure
# (`fetchCellImportArts`, `UsagePlan.walkSlots`): each module at the private level, also those a `module` file imports
# privately or with `meta`, and those only one of two imports reaches.
printf 'module\npublic def qv : Nat := 1\n' > c/C/Q.lean
printf 'module\npublic def rv : Nat := 1\n' > c/C/R.lean
printf 'module\npublic def sv : Nat := 1\n' > c/C/S.lean
printf 'module\npublic import C.Q\nimport C.R\nmeta import C.S\npublic def pv : Nat := qv\n' > c/C/P.lean
printf 'def ov : Nat := 1\n' > c/C/O.lean
printf 'import C.P\nimport C.O\ndef nv : Nat := qv + ov\n' > c/C/N.lean
printf 'import C.P\nimport C.N\ndef mv : Nat := pv + nv\n' > c/C/M.lean
(cd c && test_run build C.M)
python3 - c/.lake/build/ir/C/M.setup.json > setup.out <<'EOF'
import json, sys
arts = json.load(open(sys.argv[1]))["importArts"]
for m in sorted(arts):
    print(m, sum(len(part) for part in arts[m]))
EOF
cat setup.out
test_cmd_eq "C.N 1
C.O 1
C.P 5
C.Q 5
C.R 5
C.S 5" cat setup.out

# A non-`module` importer of `module` files: `C.T9` loads every `module` file of its closure with its private part and
# its IR, so each is read through its private view (bound to all three parts) and pinned for its IR alone. So an edit to
# `C.R9` that `C.T9` does not read and that leaves its IR as it was (a theorem) keeps it, and an edit to `C.Q9` that adds
# a definition changes `C.Q9`'s IR and compiles it.
printf 'module\npublic def p9 : Nat := 1\n' > c/C/P9.lean
printf 'module\npublic import C.P9\npublic def q9 : Nat := p9\n' > c/C/Q9.lean
printf 'module\nimport C.Q9\nimport all C.P9\npublic def n9 : Nat := p9\n' > c/C/N9.lean
printf 'module\npublic import C.P9\nimport C.N9\npublic def r9 : Nat := p9\n' > c/C/R9.lean
printf 'import C.R9\ntheorem t9 : p9 = 1 := rfl\n' > c/C/T9.lean
(cd c && test_run build C.T9)
test_cmd_out '[["C","P9"],false]' usepack_part c/.lake/build/lib/lean/C/T9.usepack k
test_cmd_out '[["C","R9"],false]' usepack_part c/.lake/build/lib/lean/C/T9.usepack k
printf 'module\npublic import C.P9\nimport C.N9\npublic def r9 : Nat := p9\npublic theorem r9t : 1 = 1 := rfl\n' > c/C/R9.lean
sleep 3
(cd c && "$LAKE" build -v C.T9) > t9.log 2>&1 || { cat t9.log; test_exp false; }
cat t9.log
match_text "usage cutoff: decision C.T9: upToDate" t9.log
printf 'module\npublic import C.P9\npublic def q9 : Nat := p9\npublic def q9unused : Nat := 0\n' > c/C/Q9.lean
sleep 3
(cd c && "$LAKE" build -v C.T9) > t9.log 2>&1 || { cat t9.log; test_exp false; }
match_text "usage cutoff: decision C.T9: compile: a part of a \`module\` file of its closure that its key pins changed" t9.log

# A view is frozen at the first binding of the importee in the build, and a later usage-index pre-filter reads it.
# J's check binds A (its own `.usage` no longer matches its key, so the check stops after the closure) and publishes
# A's record; J's closure read before its compile then takes that record (a fast binding). Once J's job is done, the
# test rewrites A's `.olean`, gives A's views record (`doc/dev/usekey.md`) another digest of `a`, and makes A's key name
# that record by its digest. N's cached candidate passes the pre-filter only on the frozen view, so it reaches the full
# check, which rejects the rewritten A. A is in a path dependency outside the root (`t12-dep`), whose records each check
# reads again: the build's memo holds only modules under the root, which a check takes as the build first bound them
# (`usageCutoffMemo` checks that the next build sees such a rewrite).
t12_ready="$GATES/t12-j-go.waiting"
t12_release="$GATES/t12-release"
mkdir -p t12-dep/CA
printf 'name = "t12dep"\n[[lean_lib]]\nname = "CA"\n' > t12-dep/lakefile.toml
printf 'def a : Nat := 1\n' > t12-dep/CA/A.lean
make_t12() {
  mkdir -p "$1/C"
  printf 'name = "t12"\n[[require]]\nname = "t12dep"\npath = "../t12-dep"\n[[lean_lib]]\nname = "C"\n' \
    > "$1/lakefile.toml"
  printf 'def tick : Nat := 0\n' > "$1/C/Tick.lean"
  printf 'def gate : Nat := 0\n' > "$1/C/Gate.lean"
  if [ "$2" = marker ]; then
    { printf 'import CA.A\nimport C.Tick\n'; hold_eval t12-j; printf 'def j : Nat := tick\n'; } > "$1/C/J.lean"
  else
    printf 'import CA.A\nimport C.Tick\ndef j : Nat := tick\n' > "$1/C/J.lean"
  fi
  printf 'import CA.A\nimport C.J\nimport C.Gate\ntheorem n : a = 1 := rfl\n' > "$1/C/N.lean"
}
# the log of MOD's job in FILE: its caption line and what follows, up to the next job's caption
joblog() {
  awk -v m=" $1" '/^[^ ]+ \[[0-9]+\/[0-9]+\]/ {
    s = $0; sub(/ \([0-9.]+m?s\)$/, "", s); show = substr(s, length(s) - length(m) + 1) == m }
    show' "$2"
}
make_t12 t12-fill plain
make_t12 t12-view marker
(
  export LAKE_CACHE_DIR="$PWD/t12-cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  (cd t12-fill && test_run build C.N)
  (cd t12-view && LAKE_ARTIFACT_CACHE=false test_run build C.J)
  rm -f "$t12_ready" "$t12_release"
  printf 'def tick : Nat := 0\ndef unused : Nat := 0\n' > t12-view/C/Tick.lean
  { hold_eval t12-gate; printf 'def gate : Nat := 0\n'; } > t12-view/C/Gate.lean
  { usepack_part t12-view/.lake/build/lib/lean/C/J.usepack u; printf ' '; } > t12-view/J.usage.tmp
  test_cmd usepack_set t12-view/.lake/build/lib/lean/C/J.usepack u t12-view/J.usage.tmp
  sleep 3
  touch t12-started
  (cd t12-view && "$LAKE" build -v C.J C.N) > t12.log 2>&1 &
  t12_pid=$!
  for _ in $(seq 600); do
    test -f "$t12_ready" && test t12-view/.lake/build/lib/lean/C/J.trace -nt t12-started && break
    sleep 0.1
  done
  test_exp -f "$t12_ready"
  test_exp t12-view/.lake/build/lib/lean/C/J.trace -nt t12-started
  printf 'def a : Nat := 2\n' > t12-dep/CA/A.lean
  (cd t12-dep && "$LAKE" env lean CA/A.lean -o ../A.rewrite.olean)
  mv -f A.rewrite.olean t12-dep/.lake/build/lib/lean/CA/A.olean
  # the forged digest has as many hex digits as the one it replaces, so the views keep their sizes
  usepack_part t12-dep/.lake/build/lib/lean/CA/A.usepack w > A.views.tmp
  test_cmd_eq "1" python3 - A.views.tmp <<'PY'
import re, sys
p = sys.argv[1]
s, n = re.subn(r'("own":\[\[\["a"\],")([0-9a-f]+)', lambda m: m.group(1) + ('deadbeef' * 8)[:len(m.group(2))],
               open(p).read())
open(p, 'w').write(s)
print(n)
PY
  test_cmd usepack_set t12-dep/.lake/build/lib/lean/CA/A.usepack w A.views.tmp
  views=$(sha256sum A.views.tmp | cut -c1-32)
  usepack_part t12-dep/.lake/build/lib/lean/CA/A.usepack k | \
    sed -E "s/(\"views\":\{\"digest\":\")[0-9a-f]{32}/\1$views/" > A.usekey.tmp
  test_cmd usepack_set t12-dep/.lake/build/lib/lean/CA/A.usepack k A.usekey.tmp
  usepack_part t12-dep/.lake/build/lib/lean/CA/A.usepack k > A.usekey.tmp
  test_cmd grep -qF "\"views\":{\"digest\":\"$views\"" A.usekey.tmp
  usepack_part t12-dep/.lake/build/lib/lean/CA/A.usepack w > A.views.tmp
  test_cmd grep -q deadbeef A.views.tmp
  printf 'def a : Nat := 1\n' > t12-dep/CA/A.lean
  touch "$t12_release"
  wait $t12_pid && rc=0 || rc=$?
  cat t12.log
  test_exp $rc != 0
  joblog C.J t12.log > t12-j.log
  match_text "usage cutoff: decision C.J" t12-j.log
  no_match_pat 'usage cutoff: decision C\.J fact imports' t12-j.log
  match_text "usage cutoff: fact import taken CA.A" t12-j.log
  match_text "Built C.J" t12-j.log
  joblog C.N t12.log > t12-n.log
  match_text 'usage index: no match (1 candidates, 1 parsed, 1 fully checked' t12-n.log
)

# Toolchain modules whose `.olean` cannot be read fail the duplicate-constant check at the first one, with one warning,
# as before the checks shared closure records: `C.TCEarly`'s check walks the toolchain modules `Tool` and `Tool2` that
# `C.TCA` imports, warns about the first it reads, stops, and compiles `C.TCEarly`, whose import of them then fails;
# `C.TCB` is not built. A walk that went on past the first unreadable module would warn twice.
# From here on workspace `c` requires the package `toolchain`, whose library directory Lake adds to `LEAN_PATH`; a later
# block that rewrites `c/lakefile.toml` must keep the `[[require]]`, or run `lake update` again, since the manifest
# lists the package. The package stands for the toolchain, so it is one: a directory of links to the files of the
# toolchain the test runs, in the test's own directory, with the package's files beside them, which the builds of this
# block run as their toolchain (`LAKE_OVERRIDE_LEAN`, `LEAN_SYSROOT`). The key holds the toolchain by its identity, so
# `C.TCA`'s key does not cover the package's `.olean` files, as it does not cover the toolchain's, and `C.TCA` stays up
# to date when they become unreadable.
TC="$(mktemp -d "$PWD/tc-XXXXXX")"
# The package's own files are not links: a toolchain's build directory has a `lakefile.toml` of its own (the stdlib's,
# src/CMakeLists.txt), and a link to it would have every slice of this test, which ctest runs at once, write that one
# file through the link, and a slice's `lake update` read it while another slice's write had emptied it.
for f in "$(lean --print-prefix)"/*; do
  case "${f##*/}" in lakefile.toml|lakefile.lean|lake-manifest.json|Tool.lean|Tool2.lean) continue ;; esac
  ln -s "$f" "$TC/"
done
mkdir -p "$TC/.lake/build/lib/lean"
printf 'name = "toolchain"\n' > "$TC/lakefile.toml"
printf '\n[[require]]\nname = "toolchain"\npath = "%s"\n' "$TC" >> c/lakefile.toml
printf 'def toolValue : Nat := 1\n' > "$TC/Tool.lean"
printf 'def toolValue2 : Nat := 2\n' > "$TC/Tool2.lean"
(cd c && test_run update)
for t in Tool Tool2; do
  (cd "$TC" && "$LAKE" env lean $t.lean -o .lake/build/lib/lean/$t.olean)
  test_cmd cp "$TC/.lake/build/lib/lean/$t.olean" "$TC/$t.good"
done
printf 'import Tool\nimport Tool2\ndef tca : Nat := toolValue + toolValue2\n' > c/C/TCA.lean
printf 'def tick : Nat := 0\n' > c/C/TCTrigger.lean
printf 'import C.TCA\nimport C.TCTrigger\ndef early : Nat := tca + tick\n' > c/C/TCEarly.lean
printf 'import C.TCEarly\nimport C.TCTrigger\ndef target : Nat := early + tick\n' > c/C/TCB.lean
(cd c && LAKE_OVERRIDE_LEAN=true LEAN_SYSROOT="$TC" test_run build C.TCB)
printf 'def tick : Nat := 0\ndef unused : Nat := 0\n' > c/C/TCTrigger.lean
sleep 3
: > "$TC/.lake/build/lib/lean/Tool.olean"
: > "$TC/.lake/build/lib/lean/Tool2.olean"
(cd c && LAKE_OVERRIDE_LEAN=true LEAN_SYSROOT="$TC" "$LAKE" build -v C.TCB) > t10.log 2>&1 && rc=0 || rc=$?
for t in Tool Tool2; do test_cmd cp "$TC/$t.good" "$TC/.lake/build/lib/lean/$t.olean"; done
cat t10.log
test_exp $rc != 0
test_exp "$(grep -c '^warning: usage cutoff: .*Tool2\?\.olean' t10.log)" = 1
match_text "usage cutoff: decision C.TCEarly" t10.log
match_text "Building C.TCEarly" t10.log
no_match_text "Built C.TCB" t10.log
no_match_text "Replayed C.TCEarly" t10.log
no_match_text "Replayed C.TCB" t10.log

# A walk over toolchain modules that an earlier check of the build read reads them from the build's cache
# (`KernelProviders.toolchain`, `Lake.toolchainKernel`): `C.DP`
# gains a constant that `Std.Data.HashMap` declares too. `C.DN` reaches `Std.Data.HashMap` through `C.DA` and fails at
# the import, as from scratch; `C.DO` does not reach it, is checked after `C.DA` and `C.DN` walked the toolchain (it
# waits for `C.Late`, which sleeps) and is replayed.
printf 'def dq : Nat := 0\n' > c/C/DQ.lean
printf 'def dp : Nat := 0\n' > c/C/DP.lean
printf 'def late : Nat := 0\n' > c/C/Late.lean
printf 'import C.DQ\nimport Std.Data.HashMap\ndef da := dq\n' > c/C/DA.lean
printf 'import C.DA\nimport C.DP\ndef dn := dp + da\n' > c/C/DN.lean
printf 'import C.DP\nimport C.Late\ndef dz := dp\n' > c/C/DO.lean
(cd c && test_run build C.DN C.DO)
printf 'def dq : Nat := 0\ndef u0 := 1\n' > c/C/DQ.lean
printf 'def dp : Nat := 0\ndef Std.HashMap.insertMany : Nat := 0\n' > c/C/DP.lean
printf '#eval IO.sleep 3000\ndef late : Nat := 1\n' > c/C/Late.lean
(cd c && "$LAKE" build -v C.DN C.DO) > tc.log 2>&1 && rc=0 || rc=$?
cat tc.log
test_exp $rc != 0
match_text "environment already contains 'Std.HashMap.insertMany'" tc.log
no_match_text "Replayed C.DN" tc.log
match_text "Replayed C.DO" tc.log

# A module-system module whose machinery a module used (an `extra` module of its `.usage`) has its `.olean` hash taken
# by `modsysHash`. X1 reads PM first. X2 waits until X1 completed, then the test rewrites PM.olean with `lean -o`;
# X2 must see the changed artifact and compile against its macro, which makes its theorem fail. PM is in a path
# dependency outside the root (`pm-dep`), whose artifact hashes each check takes again: the build's memo holds only
# modules under the root (`usageCutoffMemo`).
pm_release="$GATES/pm-release"
pm_ready="$pm_release.waiting"
pm_waiter() { hold_eval pm; }
mkdir -p pm-dep/CP pmw/C
printf 'name = "pmdep"\n[[lean_lib]]\nname = "CP"\n' > pm-dep/lakefile.toml
printf 'name = "pmw"\n[[require]]\nname = "pmdep"\npath = "../pm-dep"\n[[lean_lib]]\nname = "C"\n' > pmw/lakefile.toml
printf 'module\npublic section\nsyntax "mkv" : term\nmacro_rules | `(mkv) => `(1)\nend\n' > pm-dep/CP/PM.lean
printf 'def ou : Nat := 0\n' > pmw/C/OU.lean
printf 'def slow2 : Nat := 0\n' > pmw/C/Slow2.lean
printf 'import CP.PM\nimport C.OU\ntheorem t : (mkv : Nat) = 1 := rfl\n' > pmw/C/X1.lean
printf 'import CP.PM\nimport C.OU\nimport C.Slow2\ntheorem t : (mkv : Nat) = 1 := rfl\n' > pmw/C/X2.lean
(cd pmw && test_run build C.X1 C.X2)
# each module keeps its usage-cutoff records in one file, its pack, with no `.hash` file
usepack_alone pmw/.lake/build/lib/lean/C/X1 pmw/.lake/build/lib/lean/C/X2 pmw/.lake/build/lib/lean/C/OU
usepack_part pmw/.lake/build/lib/lean/C/X1.usepack u > X1.usage.tmp
test_cmd grep -q '"extra":\[\[\["CP","PM"\]' X1.usage.tmp
# `CP.PM`'s IR as X1's key pins it (X1, a non-module file, loads every part of `CP.PM`)
cp pm-dep/.lake/build/lib/lean/CP/PM.ir pm.ir.0
printf 'def ou : Nat := 0\ndef ou2 : Nat := 0\n' > pmw/C/OU.lean
{ pm_waiter; printf 'def slow2 : Nat := 1\n'; } > pmw/C/Slow2.lean
rm -f "$pm_ready" "$pm_release"
sleep 3
touch pm-started
(cd pmw && "$LAKE" build -v C.X1 C.X2) > extra.log 2>&1 &
pm_pid=$!
for _ in $(seq 600); do
  test -f "$pm_ready" && test pmw/.lake/build/lib/lean/C/X1.trace -nt pm-started && break
  sleep 0.1
done
test_exp -f "$pm_ready"
test_exp pmw/.lake/build/lib/lean/C/X1.trace -nt pm-started
printf 'module\npublic section\nsyntax "mkv" : term\nmacro_rules | `(mkv) => `(2)\nend\n' > pm-dep/CP/PM.lean
(cd pm-dep && "$LAKE" env lean CP/PM.lean -o .lake/build/lib/lean/CP/PM.olean)
touch "$pm_release"
wait $pm_pid && rc=0 || rc=$?
cat extra.log
test_exp $rc != 0
match_text "Replayed C.X1" extra.log
no_match_text "Replayed C.X2" extra.log
match_text "C/X2.lean" extra.log
# The text goes back to `(1)`, and `CP.PM`'s input trace matches again, but its outputs are the ones `lean -o` wrote
# from the `(2)` text: Lake reads them, finds other bytes than its trace's, and compiles `CP.PM` again (Verification
# v44's fourth import-state case: an output rewritten at rest is compiled, not replayed), so the IR is again the one
# X1's key pins.
printf 'module\npublic section\nsyntax "mkv" : term\nmacro_rules | `(mkv) => `(1)\nend\n' > pm-dep/CP/PM.lean
test_out "does not hold the bytes its trace records" -d pmw build -v CP.PM
match_text "Built CP.PM" produced.out
test_cmd cmp pm.ir.0 pm-dep/.lake/build/lib/lean/CP/PM.ir

# The walk is skipped only when every toolchain module it starts from was walked in full, also those that closure
# modules import: `C.Z`'s check walks only `Init` (its closure gains a constant); `C.DN2`, checked after it (it waits
# for `C.Slow3`), reaches `Std.Data.HashMap` only through `C.DA2`, which is not checked, and `C.DP2` gains a constant
# `Std.Data.HashMap` declares too: `C.DN2` fails at the import, as from scratch.
printf 'def zq : Nat := 0\n' > c/C/ZQ.lean
printf 'import C.ZQ\ndef z : Nat := zq\n' > c/C/Z.lean
printf 'import Std.Data.HashMap\ndef da2 : Nat := 0\n' > c/C/DA2.lean
printf 'def dp2 : Nat := 0\n' > c/C/DP2.lean
printf 'def slow3 : Nat := 0\n' > c/C/Slow3.lean
printf 'import C.DA2\nimport C.DP2\nimport C.Slow3\ndef dn2 : Nat := dp2 + da2\n' > c/C/DN2.lean
(cd c && test_run build C.Z C.DN2)
printf 'def zq : Nat := 0\ndef zu : Nat := 1\n' > c/C/ZQ.lean
printf 'def dp2 : Nat := 0\ndef Std.HashMap.insertMany : Nat := 0\n' > c/C/DP2.lean
printf '#eval IO.sleep 3000\ndef slow3 : Nat := 1\n' > c/C/Slow3.lean
(cd c && "$LAKE" build -v C.Z C.DN2) > seeds.log 2>&1 && rc=0 || rc=$?
cat seeds.log
test_exp $rc != 0
match_text "Replayed C.Z" seeds.log
match_text "environment already contains 'Std.HashMap.insertMany'" seeds.log
no_match_text "Replayed C.DN2" seeds.log

# A closure module's `.usekey` that exists but cannot be read (here its pack has no read permission) fails the check
# that binds it, with the read's error, which names the `.usekey`, once, as before the checks shared closure records: no
# record of it is made or taken. The importer is `C.XU`, which imports `C.OU` alone, so that no other import's check
# runs before it reads `C.OU`'s key.
if [ "$(id -u)" != 0 ]; then
  printf 'import C.OU\ndef xu : Nat := ou\n' > pmw/C/XU.lean
  (cd pmw && test_run build C.XU)
  printf 'def ou : Nat := 0\ndef ou3 : Nat := 0\n' > pmw/C/OU.lean
  (cd pmw && test_run build C.OU)
  chmod 000 pmw/.lake/build/lib/lean/C/OU.usepack
  (cd pmw && "$LAKE" build -v C.XU) > unread.log 2>&1 && rc=0 || rc=$?
  chmod 644 pmw/.lake/build/lib/lean/C/OU.usepack
  cat unread.log
  test_exp $rc != 0
  test_exp "$(grep -c 'OU.usekey: read failed' unread.log)" = 1
  no_match_text "Replayed C.XU" unread.log
fi

# A decision's checks take each closure module's own binding from the decision's view of its closure (`ClosureView`,
# `boundKeyed`). `C.VM` imports `C.VB`, `C.VC` and `C.VK`, which import `C.VA`, and uses no constant of `C.VK`. After
# an unused edit of `C.VA`, `C.VM` finds one closure module whose provides changed, checks it against its `.resolved`
# and the closure's kernel constants, and is replayed.
printf 'def va1 : Nat := 1\ndef va2 : Nat := 2\n' > c/C/VA.lean
printf 'import C.VA\ndef vb : Nat := va1\n' > c/C/VB.lean
printf 'import C.VA\ndef vc : Nat := va2 + 1\n' > c/C/VC.lean
printf 'import C.VA\ndef vk : Nat := va1 + 2\n' > c/C/VK.lean
printf 'import C.VB\nimport C.VC\nimport C.VK\ntheorem vm : vb + vc = 4 := rfl\n' > c/C/VM.lean
(cd c && test_run build C.VM)
printf 'def va1 : Nat := 1\ndef va2 : Nat := 2\ndef vaUnused : Nat := 0\n' > c/C/VA.lean
sleep 3
(cd c && "$LAKE" build -v C.VM) > view.log 2>&1 \
  || { cat view.log; test_exp false; }
cat view.log
match_text "Built C.VA" view.log
match_text "Replayed C.VM" view.log

# The reader of a `.usage` in the layout Lean writes agrees with `Json.parse` on every `.usage` this test's builds
# wrote (each taken out of its module's pack), on generated texts in that layout, and on each of those changed.
mkdir -p records
for p in c/.lake/build/lib/lean/C/*.usepack; do
  if usepack_has "$p" u; then usepack_part "$p" u > "records/$(basename "$p" .usepack).usage"; fi
done
# this slice's share: every `SLICES`-th record by name from the `SLICE`-th
share=() i=0
for r in records/*.usage; do
  if [ $((i % SLICES)) = $((SLICE - 1)) ]; then share+=("$r"); fi
  i=$((i + 1))
done
echo "layout records, slice $SLICE of $SLICES: ${share[*]#records/}"
export LAYOUT_SLICE=$SLICE LAYOUT_SLICES=$SLICES
test_out "ok" env lean --run "$facts_dir/usagelayout.lean" "${share[@]}"

# The importers of every `.usepack` of the test: slice 1 alone, which builds them all
if [ "$SLICE" = 1 ]; then
# An importer read with its names shared (`Lake.intern`) is what a decoder that does not share names reads, on the
# private importer view of every `.usekey` this test's builds wrote (each key and its views record taken out of its
# module's pack), on generated importers, and on each of those without one or two of its fields.
mkdir -p keys
i=0
for p in $(find . -name '*.usepack' -not -path './keys/*' | sort); do
  i=$((i + 1))
  if usepack_has "$p" k && usepack_has "$p" w; then
    usepack_part "$p" k > "keys/$i.usekey"
    usepack_part "$p" w > "keys/$i.usekeyviews"
  fi
done
test_out "ok" env lean --run "$facts_dir/usekeyintern.lean" $(find keys -name '*.usekey' | sort)
fi
