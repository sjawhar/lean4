#!/usr/bin/env bash
# The usage cutoff keeps a module only for the local inputs it was compiled with (`ModulePreSetup.localTrace`, which the
# module's `.usekey` records as `local`), and only on a `.usekey` it can read whole (LINUX-2693 step 2). In each package
# `T.B` imports `T.A`, and a change that the cutoff must not look past makes `T.B` compile:
# 1. `tc`: the toolchain as Lake identifies it in traces (`getLeanTrace`: Lean's githash, which `LEAN_GITHASH`
#    overrides) changes, and nothing else does.
# 2. `xd`: the output of the library's `extraDepTargets` target changes. `T.B` reads that file with `include_str`, which
#    no import records, so a kept `T.B` would replay the old text. The library also declares the file in `needs` (an
#    `input_file`), so that `T.B`'s read of it is keyed (LINUX-2693: a read of an undeclared file gives no key).
# 3. `uk`: `T.B`'s `.usekey` (in its pack, if it has one) lacks one required field, each field in turn, and `T.A` gains
#    a declaration `T.B` does not read. The build warns that it cannot read the key, and `T.B` compiles as a module
#    with no key does. (`usageCutoffFacts/usekeyintern.lean` checks the decoders of the key's `importer` alone.)
# 4. `rk`: `T.A`'s key cannot be read and `T.B` compiles for an edit of its own: `T.B` gets no key, and the build logs
#    why (`usage cutoff: key T.B: none: …`); with `T.A`'s key intact, the same edit logs no such line.
# The controls, in each case's package: a build with nothing changed replays `T.B`, and a new declaration in `T.A`, which
# changes `T.B`'s trace but not its local inputs, keeps it (the cutoff's decision is `upToDate`). So the cutoff is on,
# and keeps `T.B` but for the change the case makes. Also, in `tc`, `LEAN_GITHASH` set to the githash Lake already uses
# replays `T.B`, and in `uk`, a `.usekey` rewritten with all its fields, by the tool that removes one, keeps it.
source ../common.sh

./clean.sh
mkdir -p work && cd work
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
export LAKE_USAGE_CUTOFF=1
# The cutoff's `usage cutoff: decision MOD: VERDICT` lines (with `-v`)
export LAKE_USAGE_CUTOFF_TRACE=1
# The toolchain's own githash, unless a case sets it
unset LEAN_GITHASH
DROP=$(cd .. && pwd)/dropfield.lean

# lbuild DIR LOG [VAR=VALUE...]: `lake build -v` of package DIR with the variables set, its output in LOG
lbuild() {
  local dir=$1 log=$2 rc
  shift 2
  echo "\$ ${*:+$* }lake -d $dir build -v > $log"
  if env "$@" "$LAKE" -d "$dir" build -v > "$log" 2>&1; then
    return 0
  else
    rc=$?
    cat "$log"
    echo "FAILURE: the build exited with code $rc"
    return 1
  fi
}
# took LOG MOD: each word with which LOG reports what the build did with module MOD
took() {
  { grep -oE "(Building|Built|Replayed|Reused|Restored|Unpacked|Checked) ${2//./\\.}( |$)" "$1" || true; } |
    cut -d' ' -f1 | LC_ALL=C sort -u | tr '\n' ' '
}
# compiled LOG MOD: LOG shows that MOD compiled, and that the build did not keep it in any way
compiled() {
  local m=${2//./\\.}
  echo "? $2 compiled in $1 (observed: $(took "$1" "$2"))"
  if grep -qE "Built $m( |$)" "$1" && ! grep -qE "(Replayed|Reused|Restored|Unpacked|Checked) $m( |$)" "$1"; then
    return 0
  fi
  echo "FAILURE: $2 did not compile"
  return 1
}
# replayed LOG MOD: LOG shows that the build replayed MOD and did not compile it
replayed() {
  local m=${2//./\\.}
  echo "? $2 replayed in $1 (observed: $(took "$1" "$2"))"
  if grep -qE "Replayed $m( |$)" "$1" && ! grep -qE "(Building|Built) $m( |$)" "$1"; then
    return 0
  fi
  echo "FAILURE: $2 was not replayed"
  return 1
}
# decided LOG MOD VERDICT: LOG has the cutoff's decision VERDICT for MOD
decided() { match_text "usage cutoff: decision $2: $3" "$1"; }
# undecided LOG MOD: LOG has no decision of the cutoff for MOD (its trace was current)
undecided() { no_match_text "usage cutoff: decision $2:" "$1"; }

# toml_pkg DIR: package `test` in DIR, whose library `T` has the root `T`, which imports `T.B`, which imports `T.A` and
# reads its `a`
toml_pkg() {
  mkdir -p "$1/T"
  printf 'name = "test"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  printf 'import T.B\n' > "$1/T.lean"
  printf 'def a : Nat := 1\n' > "$1/T/A.lean"
  printf 'import T.A\ntheorem b : a = 1 := rfl\n' > "$1/T/B.lean"
}
# add_a DIR N: `T.A` of package DIR gains `unrelatedN`, which `T.B` does not read
add_a() { printf 'def unrelated%s : Nat := 0\n' "$2" >> "$1/T/A.lean"; }

echo "# 1. The toolchain hash"
toml_pkg tc
lbuild tc tc.0.log
# control: nothing changed
lbuild tc tc.same.log
undecided tc.same.log T.B
replayed tc.same.log T.B
# control: `LEAN_GITHASH` set to the githash Lake uses, which `lake env` passes on
gh=$("$LAKE" -d tc env printenv LEAN_GITHASH)
echo "the githash Lake uses: '$gh'"
lbuild tc tc.githash.log LEAN_GITHASH="$gh"
undecided tc.githash.log T.B
replayed tc.githash.log T.B
# control: a declaration `T.B` does not read
add_a tc 1
lbuild tc tc.add.log
compiled tc.add.log T.A
decided tc.add.log T.B upToDate
replayed tc.add.log T.B
# the case: another githash, and no other change
other=0000000000000000000000000000000000000000
if [ "$gh" = "$other" ]; then other=1111111111111111111111111111111111111111; fi
lbuild tc tc.case.log LEAN_GITHASH=$other
decided tc.case.log T.B 'compile: its local inputs changed'
compiled tc.case.log T.B

echo "# 2. The library's extraDepTargets"
mkdir -p xd/T xd/data
cat > xd/lakefile.lean <<'EOF'
import Lake
open System Lake DSL

package test

target gen pkg : FilePath := do
  inputTextFile (pkg.dir / "data" / "foo.txt")

input_file foo where
  path := "data" / "foo.txt"
  text := true

@[default_target]
lean_lib T where
  extraDepTargets := #[`gen]
  needs := #[foo]
EOF
printf 'import T.B\n' > xd/T.lean
printf 'def a : Nat := 1\n' > xd/T/A.lean
printf 'import T.A\ndef s : String := include_str "../data/foo.txt"\n#eval s\ntheorem b : a = 1 := rfl\n' > xd/T/B.lean
printf 'first' > xd/data/foo.txt
lbuild xd xd.0.log
match_text 'T/B.lean:3:0: "first"' xd.0.log
# control: nothing changed
lbuild xd xd.same.log
undecided xd.same.log T.B
replayed xd.same.log T.B
# control: a declaration `T.B` does not read
add_a xd 1
lbuild xd xd.add.log
compiled xd.add.log T.A
decided xd.add.log T.B upToDate
replayed xd.add.log T.B
match_text 'T/B.lean:3:0: "first"' xd.add.log
# the case: the target's file has other text (a new file, as a checkout writes it), and nothing else changed
rm -f xd/data/foo.txt
printf 'second text' > xd/data/foo.txt
lbuild xd xd.case.log
decided xd.case.log T.B 'compile: its local inputs changed'
compiled xd.case.log T.B
match_text 'T/B.lean:3:0: "second text"' xd.case.log

echo "# 3. A .usekey without a required field"
toml_pkg uk
lbuild uk uk.0.log
lib=uk/.lake/build/lib/lean/T
# key_get FILE: `T.B`'s `.usekey`, from its pack or a file of its own, into FILE; fails if it has none
key_get() {
  if [ -f $lib/B.usepack ]; then usepack_part $lib/B.usepack k > "$1"; else cp $lib/B.usekey "$1"; fi
}
# key_set FILE: `T.B`'s `.usekey` replaced by the bytes of FILE, in its pack or as a file of its own
key_set() {
  if [ -f $lib/B.usepack ]; then usepack_set $lib/B.usepack k "$1"; else cp --remove-destination "$1" $lib/B.usekey; fi
}
# The required fields: all that `FromJson UsekeySidecar` and `FromJson UsageImport` read, and the format version.
# The optional ones are `kept` and `input`, and a `module` file's `importerE`, `server` and `private`.
# `importer.sealedReads` and `importer.sealedReadsComplete` are the readers past the seal that the importer's decision
# binds (`UsageImport`, LINUX-2693): a key without either is no key.
fields=$(echo version local usage olean modsys pins flat closure extra log importer \
  importer.closure importer.extDecls importer.extInsts importer.extMods importer.extScopes importer.headerDigest \
  importer.importedClosures importer.imports importer.indirect importer.moduleDigest importer.own \
  importer.ownTheorems importer.provides importer.providesDigest importer.sealedReads importer.sealedReadsComplete \
  importer.specKeys importer.table)
# Every field of the key Lake wrote is in the list, or optional
test_cmd key_get key.json
listed=$("$LAKE" env lean --run "$DROP" --list key.json)
echo "the fields of T.B's .usekey:" $listed
test_exp "$(echo $listed | wc -w)" -gt 0
for f in $listed; do
  case " $fields kept input importerE server private " in
    *" $f "*) ;;
    *) echo "FAILURE: T.B's .usekey has field $f, which the test does not know"; exit 1 ;;
  esac
done
# control: nothing changed
lbuild uk uk.same.log
undecided uk.same.log T.B
replayed uk.same.log T.B
# control: a declaration `T.B` does not read
n=1
add_a uk $n
lbuild uk uk.add.log
compiled uk.add.log T.A
decided uk.add.log T.B upToDate
replayed uk.add.log T.B
# control: the same, with the key rewritten whole
n=$((n + 1))
add_a uk $n
test_cmd key_get key.json
test_cmd "$LAKE" env lean --run "$DROP" key.json key.whole.json
if cmp -s key.json key.whole.json; then echo "(the rewritten key has the bytes Lake wrote)"; fi
test_cmd key_set key.whole.json
lbuild uk uk.whole.log
no_match_text "T/B.usekey" uk.whole.log
decided uk.whole.log T.B upToDate
replayed uk.whole.log T.B
# the case, for each required field: the build warns that it cannot read the key (the message is the decoder's, which
# for a field read with `getObjValAs?` names the type it expected, not the field)
for f in $fields; do
  echo "## without $f"
  n=$((n + 1))
  add_a uk $n
  test_cmd key_get key.json
  test_cmd "$LAKE" env lean --run "$DROP" key.json key.drop.json "$f"
  test_cmd key_set key.drop.json
  lbuild uk "uk.$f.log"
  match_pat '^warning: .*T/B\.usekey: ' "uk.$f.log"
  decided "uk.$f.log" T.B 'compile: it has no usage key'
  compiled "uk.$f.log" T.B
done
# control: after the last case, the same edit with the key intact keeps `T.B` again
n=$((n + 1))
add_a uk $n
lbuild uk uk.end.log
decided uk.end.log T.B upToDate
replayed uk.end.log T.B

echo "# 4. A module compiled while a module of its closure has no key gets none, and the build says why"
toml_pkg rk
lbuild rk rk.0.log
klib=rk/.lake/build/lib/lean/T
# control: `T.B` compiles for an edit of its own while `T.A` has its key, and gets a key
printf -- '-- edit 1\n' >> rk/T/B.lean
lbuild rk rk.ctl.log
compiled rk.ctl.log T.B
no_match_text "usage cutoff: key T.B: none" rk.ctl.log
# the case: `T.A`'s key cannot be read, and `T.B` compiles for an edit of its own
printf '' > empty.key
if [ -f $klib/A.usepack ]; then usepack_set $klib/A.usepack k empty.key; else cp --remove-destination empty.key $klib/A.usekey; fi
printf -- '-- edit 2\n' >> rk/T/B.lean
lbuild rk rk.case.log
compiled rk.case.log T.B
match_text "usage cutoff: key T.B: none: T.A, of its closure, had no usage key when it started to compile" rk.case.log
