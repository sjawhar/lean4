# Builds the split-module fixtures split, as they are, and unsplit, with each split module replaced by
# its twin (`twins/`), with the same toolchain, and compares what the split build's `leanir` wrote
# with what unsplit `lean` wrote, for every module whose code both builds generate (`compare.py`
# describes the normalisation):
# - the entries every `.ir` holds (IR, initializers, package), with the unsplit `.ir`;
# - the compiler data each kind of importer sees (`IrDump.lean`): one that `meta import`s the module
#   (the `.olean`, and the `.ir.sig` that `leanir` wrote), one that `import all`s it (the
#   `.olean.private` and the private-level data that `leanir` wrote into the `.ir`), and a plain
#   importer's `leanir`;
# - the C file;
# - the private kernel constants of the `.ir.sig`, each structurally equal to the unsplit `.olean`'s
#   exported constant (the `.ir.sig` may hold fewer);
# - exported public types and ordered universe parameter names, without universe renaming; only
#   unsafe-rec auxiliaries of recorded deferred owners are excluded, each printed with its reason;
# and checks, as an oracle independent of how `leanir` chooses the private declarations it writes into
# the `.ir.sig`, the exported LCNF code of every module with the compiler's LCNF checker and its type
# checking in the environment a plain importer's `leanir` imports (`IrDump.lean`, `oracle`), and by
# resolving there every constant that code names, past any checker failure: a check that fails, or a
# constant that does not resolve, in the split build but not in the unsplit build means the `.ir.sig`
# lacks a constant. An edit of a private declaration that no exported code reaches must leave the
# `.ir.sig` and every importer's code unchanged.
rm -rf work
mkdir work
here=$PWD
# Private, empty Lake caches, with artifact-cache reads off: a build must not take outputs of the other
export LAKE_ARTIFACT_CACHE=false
# Local builds only (see tests/lake/tests/splitChain)
export LAKE_REMOTE_EXEC=

# copy FIXTURE SOURCE VARIANT: the fixture's sources in work/VARIANT/FIXTURE, with its twins in place of its
# split modules for VARIANT `unsplit`
copy() {
  local dst="work/$3/$1"
  mkdir -p "work/$3"
  cp -r "$2" "$dst"
  chmod -R u+w "$dst"
  (cd "$dst" && rm -rf .lake lake-manifest.json produced.* work b.marker .lake-cache &&
    find . -name lean-toolchain -delete && find . -path '*/.lake' -prune -exec rm -rf {} +)
  if [ "$3" = unsplit ]; then
    (cd "twins/$1" && find . -name '*.lean') | while read -r f; do
      cp "twins/$1/$f" "$dst/$f"
      rm "$dst/${f%.lean}.private.lean"
    done
  fi
}

# build FIXTURE TARGET...: builds the fixture's targets in both variants
build() {
  local fixture=$1; shift
  for v in split unsplit; do
    (cd "work/$v/$fixture" && LAKE_CACHE_DIR="$PWD/.lake-cache" SPLIT_MARKER="$PWD/b.marker" \
      LEAN_ABORT_ON_PANIC=1 lake build "$@") || fail "building $fixture ($v) failed"
  done
}

splitMods=$(cd twins/split_module && find SplitMod -name '*.lean' | sed 's|/|.|g; s|\.lean$||' | sort)
copy split_module ../split_module split
copy split_module ../split_module unsplit
# with the importers of `SplitMod.AxChoice` that must report its axioms as unsplit does (`AxUseC`, a
# plain importer that does not load it, reports them as unknown in the split build only)
build split_module $splitMods SplitMod.AxUseAll SplitMod.AxUsePlain SplitMod.PrivUser partialClient
for v in split unsplit; do
  capture "./work/$v/split_module/.lake/build/bin/partialClient"
  printf '8\n' > "$CAPTURED.out.expected"
  check_out_file
done
echo "== native deferred partial importer: split and unsplit both print exactly 8"
copy split_module_pkgs ../split_module_pkgs split
copy split_module_pkgs ../split_module_pkgs unsplit
# the modules, not the executable: linking is `split_module_pkgs`'s own check, and a module whose
# code would not link still has outputs to compare
build split_module_pkgs Dep.Helper Client.Use Client.UseAll Client.Inl Client.InitOrder Client.Values Client.InitRec Main
copy splitChain ../../lake/tests/splitChain split
copy splitChain ../../lake/tests/splitChain unsplit
build splitChain Chain

# The modules whose C files the split build wrote, and the dumps to compare
mods=$(cd work/split && find . -path '*/.lake/build/ir/*.c' | sort)
# the data each kind of importer sees (`IrDump.lean`)
kinds="ir-file view-exported view-private view-leanir"
# the axiom entries (`exportedAxiomsExt`) of every `.olean` part
axiomKinds="axioms-exported axioms-server axioms-private"
: > work/jobs
for c in $mods; do
  [ -f "work/unsplit/$c" ] || fail "$c: the unsplit build has no such C file"
  # the build outputs of the module: .lake/build/ir/M.c -> .lake/build/lib/lean/M
  lib="${c%.c}"; lib="${lib/\/.lake\/build\/ir\//\/.lake\/build\/lib\/lean\/}"
  out="work/cmp/${c#./}"; out="${out%.c}"; mkdir -p "$(dirname "$out")"
  for k in $kinds; do
    echo "$k work/split/$lib $out.split.$k" >> work/jobs
    echo "$k work/unsplit/$lib $out.unsplit.$k" >> work/jobs
  done
  echo "oracle work/split/$lib $out.split.oracle" >> work/jobs
  echo "oracle work/unsplit/$lib $out.unsplit.oracle" >> work/jobs
  echo "upper-bound work/split/$lib work/unsplit/$lib $out.upper-bound" >> work/jobs
  echo "public-types work/split/$lib work/unsplit/$lib $out.public-types" >> work/jobs
  for k in $axiomKinds; do
    echo "$k work/split/$lib $out.split.$k" >> work/jobs
    echo "$k work/unsplit/$lib $out.unsplit.$k" >> work/jobs
  done
done
lean --run IrDump.lean work/jobs || fail "IrDump failed"

failed=0
compared=0
oracleChecked=0
oracleNamed=0
sigConsts=0
axiomsCompared=0
publicTypesCompared=0
for c in $mods; do
  compared=$((compared + 1))
  out="work/cmp/${c#./}"; out="${out%.c}"
  python3 compare.py c "work/split/$c" "work/unsplit/$c" > "$out.c.diff" ||
    { echo "== $c: C differs"; cat "$out.c.diff"; failed=1; }
  for k in $kinds; do
    python3 compare.py data "$out.split.$k" "$out.unsplit.$k" > "$out.$k.diff" ||
      { echo "== $c: $k differs"; cat "$out.$k.diff"; failed=1; }
  done
  # The oracle: a check that fails only in the split build (one that fails in both is a limit of the
  # checker, printed for the record)
  grep '^fail ' "$out.unsplit.oracle" | sed "s|^|== $c: oracle fails also unsplit: |" || true
  if comm -23 <(grep '^fail ' "$out.split.oracle" | sort) <(grep '^fail ' "$out.unsplit.oracle" | sort) |
      grep . > "$out.oracle.diff"; then
    echo "== $c: the oracle fails in the split build only"; cat "$out.oracle.diff"; failed=1
  fi
  oracleChecked=$((oracleChecked + $(sed -n 's/^checked //p' "$out.split.oracle")))
  # Completeness must hold in both views, even for declarations with shared checker failures.
  for v in split unsplit; do
    if grep '^unresolved ' "$out.$v.oracle" > "$out.$v.unresolved"; then
      echo "== $c: the $v view lacks constants that the exported code names"
      cat "$out.$v.unresolved"; failed=1
    fi
  done
  oracleNamed=$((oracleNamed + $(sed -n 's/^named //p' "$out.split.oracle")))
  # Upper bound: compare the whole ConstantInfo, not just its name, kind or type hash.
  if grep '^mismatch ' "$out.upper-bound" > "$out.sig-consts.diff"; then
    echo "== $c: the .ir.sig holds private constants that the unsplit .olean does not export so"
    cat "$out.sig-consts.diff"; failed=1
  fi
  sigConsts=$((sigConsts + $(sed -n 's/^checked //p' "$out.upper-bound")))
  if grep '^mismatch ' "$out.public-types" > "$out.public-types.diff"; then
    echo "== $c: public kernel signatures differ"
    cat "$out.public-types"; failed=1
  fi
  publicTypesCompared=$((publicTypesCompared + $(sed -n 's/^compared \([0-9]*\) public types$/\1/p' "$out.public-types")))
  grep '^excluded ' "$out.public-types" || true
  for k in $axiomKinds; do
    python3 compare.py subset "$out.split.$k" "$out.unsplit.$k" > "$out.$k.diff" ||
      { echo "== $c: $k differs"; cat "$out.$k.diff"; failed=1; }
    axiomsCompared=$((axiomsCompared + $(sed -n 's/^compared \([0-9]*\) axiom entries$/\1/p' "$out.$k.diff")))
  done
done
echo "compared $compared modules; the oracle checked $oracleChecked exported declarations and resolved \
$oracleNamed named constants; the .ir.sig files hold $sigConsts private constants"
[ "$oracleChecked" -gt 0 ] || fail "the oracle checked no declaration"
[ "$oracleNamed" -gt 0 ] || fail "the completeness check resolved no constant"
[ "$sigConsts" -gt 0 ] || fail "the upper-bound check saw no private constant of a .ir.sig"
echo "compared $axiomsCompared axiom entries"
[ "$axiomsCompared" -gt 0 ] || fail "the axiom entry check compared no entry"
echo "compared $publicTypesCompared public types, including ordered universe parameter names"
[ "$publicTypesCompared" -gt 0 ] || fail "the public kernel signature check compared no constant"
# Universe-order control: corrupt the real exported file, preserving its type but reversing the
# universe argument list of the deferred theorem.
universeLib=split_module/.lake/build/lib/lean/SplitMod/Universes
plantedUniverse=work/planted-universes/$universeLib
mkdir -p "$(dirname "$plantedUniverse")"
{
  echo "plant-level-order work/split/$universeLib SplitMod.Universes.pairHolds $plantedUniverse"
  echo "public-types $plantedUniverse work/unsplit/$universeLib work/universe-control"
} > work/universe-jobs
lean --run IrDump.lean work/universe-jobs || fail "IrDump failed on the universe-order control"
grep '^mismatch SplitMod.Universes.pairHolds levels: ' work/universe-control ||
  fail "control: reversing a public constant's universe argument order compares equal"
echo "== public-type control: reversed universe arguments are rejected"
# A non-deferred owner's auxiliary stays checked, even if another declaration in its module defers.
recLib=split_module_pkgs/.lake/build/lib/lean/Client/InitRec
plantedRec=work/planted-rec/$recLib
mkdir -p "$(dirname "$plantedRec")"
{
  echo "plant-aux-type work/split/$recLib recF._unsafe_rec $plantedRec"
  echo "public-types $plantedRec work/unsplit/$recLib work/aux-type-control"
} > work/aux-type-jobs
lean --run IrDump.lean work/aux-type-jobs || fail "IrDump failed on the auxiliary-scope control"
grep '^mismatch recF._unsafe_rec type$' work/aux-type-control ||
  fail "control: a non-deferred owner's unsafe-rec auxiliary was excluded"
echo "== public-type exclusion control: non-deferred unsafe-rec auxiliary remains checked"
# An excluded owner's auxiliary must be compared normally if it is present in the split file.
partialLib=split_module/.lake/build/lib/lean/SplitMod/Partial
plantedPresent=work/planted-present/$partialLib
mkdir -p "$(dirname "$plantedPresent")"
{
  echo "plant-present-aux work/split/$partialLib work/unsplit/$partialLib steps._unsafe_rec $plantedPresent"
  echo "public-types $plantedPresent work/unsplit/$partialLib work/present-aux-control"
} > work/present-aux-jobs
lean --run IrDump.lean work/present-aux-jobs || fail "IrDump failed on the present-auxiliary control"
grep '^mismatch steps._unsafe_rec type$' work/present-aux-control ||
  fail "control: a present unsafe-rec auxiliary with a wrong type was excluded"
echo "== public-type presence control: present deferred auxiliary with wrong type is rejected"
# Controls of the comparison itself, each of which must report a difference:
# - C: two functions that differ only in a string literal that reads like a local variable name
#   (the renumbering of locals must leave literals alone), and, as the control's own control, two that
#   differ only in the numbering of a local, which must compare equal
printf 'void f(void) {\nputs("v_x_1_");\n}\n' > work/c-str-a.c
printf 'void f(void) {\nputs("v_x_2_");\n}\n' > work/c-str-b.c
if python3 compare.py c work/c-str-a.c work/c-str-b.c > work/c-str.diff; then
  fail "control: C files that differ in a string literal compare equal"
fi
cat work/c-str.diff
printf 'void f(void) {\nlean_object* v_y_3_ = 0;\n}\n' > work/c-var-a.c
printf 'void f(void) {\nlean_object* v_y_7_ = 0;\n}\n' > work/c-var-b.c
python3 compare.py c work/c-var-a.c work/c-var-b.c > /dev/null ||
  fail "control: C files that differ only in the numbering of a local differ"
echo "== C comparison controls: rejected a changed string literal; accepted renumbered locals"
# - data: the same key with another value. `wrapI` of `Dep.Helper` is `@[inline]`; the dump renders
#   that value, and a dump that says `noinline` for it must differ from the unsplit build's
helperDump=work/cmp/split_module_pkgs/dep/.lake/build/ir/Dep/Helper
grep -qx '  wrapI ↦ inline' "$helperDump.split.view-exported" ||
  fail "control: the dump does not render wrapI's inline attribute"
sed 's/^  wrapI ↦ inline$/  wrapI ↦ noinline/' "$helperDump.split.view-exported" > work/value-control
if python3 compare.py data work/value-control "$helperDump.unsplit.view-exported" > work/value-control.diff; then
  fail "control: a dump with another value for the same key compares equal"
fi
cat work/value-control.diff
echo "== compiler-data control: rejected wrapI's changed inline attribute"
# - axioms: a stored entry naming the deferred theorem itself instead of its real axioms must differ.
axiomDump=work/cmp/split_module/.lake/build/ir/SplitMod/AxChoice
grep -q '^axChoice ↦ ' "$axiomDump.split.axioms-private" ||
  fail "control: no private-level axiom entry for axChoice"
sed 's/^axChoice ↦ .*$/axChoice ↦ #[axChoice]/' "$axiomDump.split.axioms-private" > work/axiom-control
if python3 compare.py subset work/axiom-control "$axiomDump.unsplit.axioms-private" > work/axiom-control.diff; then
  fail "control: an axiom entry naming the deferred theorem itself compares equal"
fi
echo "== axiom control: rejected a stored entry naming axChoice instead of its axioms"
cat work/axiom-control.diff
# - the oracle: a copy of `Dep.Helper`'s IR files whose `.ir.sig` lacks the private constructor `Two.a`,
#   which the exported code of `pickD` matches on, must fail the check of `pickD`, which the unplanted
#   files pass (above)
plantLib=work/planted/split_module_pkgs/dep/.lake/build/lib
mkdir -p "$plantLib"
cp -r work/split/split_module_pkgs/dep/.lake/build/lib/lean "$plantLib/lean"
echo "plant-drop work/split/split_module_pkgs/dep/.lake/build/lib/lean/Dep/Helper _private.Dep.Helper.0.Two.a $plantLib/lean/Dep/Helper" > work/plant-jobs
echo "oracle $plantLib/lean/Dep/Helper work/planted.oracle" >> work/plant-jobs
lean --run IrDump.lean work/plant-jobs || fail "IrDump failed on the planted control"
grep '^fail ' work/planted.oracle | sed 's|^|== planted control: |' || true
grep -q '^fail [a-z]* pickD: ' work/planted.oracle ||
  fail "control: the oracle passes a .ir.sig without the constructor that the exported code of pickD matches on"
helperOracle=work/cmp/split_module_pkgs/dep/.lake/build/ir/Dep/Helper.split.oracle
grep -q '^checked [1-9]' "$helperOracle" && ! grep -q '^fail [a-z]* pickD: ' "$helperOracle" ||
  fail "control: the oracle did not check Dep.Helper's unplanted exported code, or failed pickD there"
echo "== constructor control: unmodified pickD checks; missing Two.a is rejected"
# - completeness past the first checker failure: inject the same exported declaration into both
#   views. Its first let has a deliberate type error; only the later expression names OracleLateT.
#   Dropping that private constant must leave the first failure identical but fail completeness.
helperLib=work/split/split_module_pkgs/dep/.lake/build/lib/lean/Dep/Helper
lateLib=split_module_pkgs/dep/.lake/build/lib/lean
for v in split unsplit dropped; do
  mkdir -p "work/late/$v/$lateLib"
  cp -r "work/${v/dropped/split}/$lateLib/Dep" "work/late/$v/$lateLib/Dep"
done
{
  echo "plant-late $helperLib work/late/split/$lateLib/Dep/Helper"
  echo "plant-late work/unsplit/$lateLib/Dep/Helper work/late/unsplit/$lateLib/Dep/Helper"
  echo "plant-drop work/late/split/$lateLib/Dep/Helper _private.Dep.Helper.0.OracleLateT work/late/dropped/$lateLib/Dep/Helper"
  for v in split unsplit dropped; do
    echo "oracle work/late/$v/$lateLib/Dep/Helper work/late.$v.oracle"
  done
} > work/late-jobs
lean --run IrDump.lean work/late-jobs || fail "IrDump failed on the shared-failure control"
line=$(grep '^fail base oracleLateFailure: ' work/late.split.oracle)
[ -n "$line" ] && grep -qxF "$line" work/late.unsplit.oracle &&
  grep -qxF "$line" work/late.dropped.oracle ||
  fail "control: the shared first checker failure changed after dropping the later dependency"
! grep -q '^unresolved ' work/late.split.oracle && ! grep -q '^unresolved ' work/late.unsplit.oracle ||
  fail "control: an uncorrupted shared-failure view has an unresolved constant"
grep -qx 'unresolved base oracleLateFailure _private.Dep.Helper.0.OracleLateT' work/late.dropped.oracle ||
  fail "control: completeness missed the dependency after the shared first checker failure"
echo "== shared-failure control, unchanged first error: $line"
grep '^unresolved ' work/late.dropped.oracle | sed 's|^|== shared-failure control, rejected: |'
echo "== shared-failure control: both unmodified views resolve every dependency"
# The jump control removes Two from a separate copy.
plant2Lib=work/planted2/split_module_pkgs/dep/.lake/build/lib
mkdir -p "$plant2Lib"
cp -r work/split/split_module_pkgs/dep/.lake/build/lib/lean "$plant2Lib/lean"
{
  echo "plant-drop $helperLib _private.Dep.Helper.0.Two $plant2Lib/lean/Dep/Helper"
  echo "synth-jump $helperLib work/synth.split"
  echo "synth-jump $plant2Lib/lean/Dep/Helper work/synth.planted2"
} > work/plant2-jobs
lean --run IrDump.lean work/plant2-jobs || fail "IrDump failed on the jump control"
# - a jump's type argument: a synthetic declaration that names `Two` only there passes both checks in
#   the split view and fails both where `Two` is dropped
sed 's|^|== synthetic jump, split view: |' work/synth.split
sed 's|^|== synthetic jump, planted view: |' work/synth.planted2
grep -qx 'checker ok' work/synth.split && ! grep -q '^unresolved ' work/synth.split ||
  fail "control: the synthetic jump declaration fails in the split view"
grep -q '^checker fail: ' work/synth.planted2 && grep -qx 'unresolved _private.Dep.Helper.0.Two' work/synth.planted2 ||
  fail "control: the synthetic jump declaration passes a check where its jump's type argument is missing"
# Over-inclusion: editing a private declaration of `Dep.Helper` that no exported code reaches (the
# private theorem `helperFact`) must leave `Dep.Helper`'s `.ir.sig` and the code of every module that
# imports it unchanged; the edit itself must reach `Dep.Helper`'s private `.olean`
pk=work/split/split_module_pkgs
hashes() {
  sha256sum "$pk/dep/.lake/build/lib/lean/Dep/Helper.ir.sig"
  find "$pk/.lake/build/ir" -name '*.c' | sort | xargs sha256sum
}
hashes > work/edit-before
private0=$(sha256sum < "$pk/dep/.lake/build/lib/lean/Dep/Helper.olean.private")
sigTime0=$(stat -c %Y "$pk/dep/.lake/build/lib/lean/Dep/Helper.ir.sig")
sleep 1
sed -i 's/^private theorem helperFact : helperD 0 = 1 := rfl$/private theorem helperFact : helperD 1 = 4 := rfl/' \
  "$pk/dep/Dep/Helper.private.lean"
grep -q '^private theorem helperFact : helperD 1 = 4 := rfl$' "$pk/dep/Dep/Helper.private.lean" ||
  fail "control: the edit of helperFact did not apply"
(cd "$pk" && LAKE_CACHE_DIR="$PWD/.lake-cache" SPLIT_MARKER="$PWD/b.marker" LEAN_ABORT_ON_PANIC=1 \
  lake build Dep.Helper Client.Use Client.UseAll Client.Inl Client.InitOrder Client.Values Client.InitRec Main) ||
  fail "rebuilding after the edit of helperFact failed"
[ "$(sha256sum < "$pk/dep/.lake/build/lib/lean/Dep/Helper.olean.private")" != "$private0" ] ||
  fail "control: the edit of helperFact did not reach Dep.Helper's private .olean"
[ "$(stat -c %Y "$pk/dep/.lake/build/lib/lean/Dep/Helper.ir.sig")" != "$sigTime0" ] ||
  fail "control: leanir did not run again for Dep.Helper after the edit of helperFact"
hashes > work/edit-after
diff work/edit-before work/edit-after ||
  fail "editing a private declaration that no exported code reaches changed Dep.Helper's .ir.sig or an importer's code"
echo "== unused private edit: Dep.Helper's .ir.sig and $(($(wc -l < work/edit-after) - 1)) importer C files unchanged"
# An empty comparison is no pass: every twin's module must have been compared
for f in $(cd twins && find . -name '*.lean'); do
  m="${f#./}"; fx="${m%%/*}"; rest="${m#*/}"
  case $fx in split_module_pkgs) [ "${rest#dep/}" != "$rest" ] && rest="dep/.lake/build/ir/${rest#dep/}" || rest=".lake/build/ir/$rest";;
    *) rest=".lake/build/ir/$rest";; esac
  [ -f "work/cmp/$fx/${rest%.lean}.c.diff" ] || fail "$m was not compared"
done
[ "$failed" -eq 0 ] || fail "the split build's outputs differ from the unsplit build's"
rm -rf work
