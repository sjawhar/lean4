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
# - the private kernel constants of the `.ir.sig`, each of which the unsplit `.olean` must export with the
#   same kind and type (the `.ir.sig` may hold fewer);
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
build split_module $splitMods SplitMod.AxUseAll SplitMod.AxUsePlain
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
  echo "sig-consts work/split/$lib $out.split.sig-consts" >> work/jobs
  echo "olean-consts work/unsplit/$lib $out.unsplit.olean-consts" >> work/jobs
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
  # Completeness, past a declaration's first checker failure: a constant that the exported code names
  # and the split view does not know, where the unsplit view knows it
  if comm -23 <(grep '^unresolved ' "$out.split.oracle" | sort) <(grep '^unresolved ' "$out.unsplit.oracle" | sort) |
      grep . > "$out.unresolved.diff"; then
    echo "== $c: the split view lacks constants that the exported code names"; cat "$out.unresolved.diff"; failed=1
  fi
  oracleNamed=$((oracleNamed + $(sed -n 's/^named //p' "$out.split.oracle")))
  # Upper bound: every private constant of the `.ir.sig` is one that the unsplit `.olean` exports, of the
  # same kind and type (the `.ir.sig` may hold fewer)
  if comm -23 <(sort "$out.split.sig-consts") <(sort "$out.unsplit.olean-consts") | grep . > "$out.sig-consts.diff"; then
    echo "== $c: the .ir.sig holds private constants that the unsplit .olean does not export so"
    cat "$out.sig-consts.diff"; failed=1
  fi
  sigConsts=$((sigConsts + $(grep -c . "$out.split.sig-consts" || true)))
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
# Controls of the comparison itself, each of which must report a difference:
# - C: two functions that differ only in a string literal that reads like a local variable name
#   (the renumbering of locals must leave literals alone), and, as the control's own control, two that
#   differ only in the numbering of a local, which must compare equal
printf 'void f(void) {\nputs("v_x_1_");\n}\n' > work/c-str-a.c
printf 'void f(void) {\nputs("v_x_2_");\n}\n' > work/c-str-b.c
if python3 compare.py c work/c-str-a.c work/c-str-b.c > /dev/null; then
  fail "control: C files that differ in a string literal compare equal"
fi
printf 'void f(void) {\nlean_object* v_y_3_ = 0;\n}\n' > work/c-var-a.c
printf 'void f(void) {\nlean_object* v_y_7_ = 0;\n}\n' > work/c-var-b.c
python3 compare.py c work/c-var-a.c work/c-var-b.c > /dev/null ||
  fail "control: C files that differ only in the numbering of a local differ"
# - data: the same key with another value. `wrapI` of `Dep.Helper` is `@[inline]`; the dump renders
#   that value, and a dump that says `noinline` for it must differ from the unsplit build's
helperDump=work/cmp/split_module_pkgs/dep/.lake/build/ir/Dep/Helper
grep -qx '  wrapI ↦ inline' "$helperDump.split.view-exported" ||
  fail "control: the dump does not render wrapI's inline attribute"
sed 's/^  wrapI ↦ inline$/  wrapI ↦ noinline/' "$helperDump.split.view-exported" > work/value-control
if python3 compare.py data work/value-control "$helperDump.unsplit.view-exported" > /dev/null; then
  fail "control: a dump with another value for the same key compares equal"
fi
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
# - completeness past the first checker failure: a copy whose `.ir.sig` lacks the private inductive
#   type `Two`, which exported code names in types only, among them those of a declaration whose check
#   fails the same way in both builds before any use of it, must leave the constant unresolved
plant2Lib=work/planted2/split_module_pkgs/dep/.lake/build/lib
mkdir -p "$plant2Lib"
cp -r work/split/split_module_pkgs/dep/.lake/build/lib/lean "$plant2Lib/lean"
helperLib=work/split/split_module_pkgs/dep/.lake/build/lib/lean/Dep/Helper
{
  echo "plant-drop $helperLib _private.Dep.Helper.0.Two $plant2Lib/lean/Dep/Helper"
  echo "oracle $plant2Lib/lean/Dep/Helper work/planted2.oracle"
  echo "synth-jump $helperLib work/synth.split"
  echo "synth-jump $plant2Lib/lean/Dep/Helper work/synth.planted2"
} > work/plant2-jobs
lean --run IrDump.lean work/plant2-jobs || fail "IrDump failed on the planted completeness controls"
grep -E '^unresolved [a-z]+ [^ ]+ _private\.Dep\.Helper\.0\.Two$' work/planted2.oracle |
  sed 's|^|== planted completeness control: |' || true
helperUnsplitOracle=work/cmp/split_module_pkgs/dep/.lake/build/ir/Dep/Helper.unsplit.oracle
hidden=0
while read -r _ phase decl _; do
  # the checker failure of this declaration, the same in the planted copy and the unsplit build
  line=$(grep -F -- "fail $phase $decl: " work/planted2.oracle || true)
  if [ -n "$line" ] && grep -qxF "$line" "$helperUnsplitOracle"; then
    echo "== planted completeness control: $decl fails the checker the same way in both builds: $line"
    hidden=1
  fi
done < <(grep -E '^unresolved [a-z]+ [^ ]+ _private\.Dep\.Helper\.0\.Two$' work/planted2.oracle)
[ "$hidden" -eq 1 ] ||
  fail "control: no declaration that fails the checker the same way in both builds leaves Two unresolved in the planted copy"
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
