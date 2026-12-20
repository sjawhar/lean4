# Work on a copy as the test edits its sources.
rm -rf produced.work .lake
mkdir produced.work
cp -r lakefile.toml lean-toolchain SplitMod Errors PostponeEval ReExp.lean PartialMain.lean produced.work/
chmod -R u+w produced.work
cd produced.work

LEAN_ABORT_ON_PANIC=1 lake build SplitMod.Use SplitMod.UseAll
# Axiom reporting: a plain importer holds no proof of a deferred declaration, an `import all` one does,
# and `Lean.collectAxioms` keeps naming what it cannot see.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.Axioms SplitMod.AxiomsAll SplitMod.AxiomsApi
# An axiom entry that a split module's public file cannot know is not stored: a plain importer that
# does not load the split module reports the axioms as unknown (`AxUseC`), and one that loads its
# proofs, by `import all` or as a non-module file, reports them in full (`AxUseAll`, `AxUsePlain`)
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.AxUseC SplitMod.AxUseAll SplitMod.AxUsePlain
# An absent private helper and a public theorem with an unloaded proof have unknown axioms, not
# an empty known set (`HiddenAx`).
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.HiddenAx
# An unsplit intermediary's private theorem has no entry when it depends on a deferred import.
# A reader must recognise its ordinary exported stand-in, not count it as a genuine axiom.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.PrivAxioms SplitMod.PrivAxiomsAll

# A private deferred declaration proved by `sorry` stays visible downstream: `PrivAudit` checks it
# with `collectAxioms` at the private level. The same build is the control for a scheduling fault: a
# non-module importer needs the export info with IR of a module whose complete import info nothing
# else awaits, which must not block inside a `sync` task (`LEAN_ABORT_ON_PANIC` makes that an abort).
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.PrivUse SplitMod.PrivAudit

# A plain import of a split module is widened when a `meta import` reaches it again, transitively
# (`MetaUser`) or directly (`MetaDirect`): the setups list its IR. `MetaUser2` reaches it only through
# the `meta import`.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.MetaUser SplitMod.MetaUser2 SplitMod.MetaDirect
jq -e '.importArts["SplitMod.Basic"] | tostring | test("\\.ir")' .lake/build/ir/SplitMod/MetaUser2.setup.json
jq -e '.importArts["SplitMod.Basic"] | tostring | test("\\.ir")' .lake/build/ir/SplitMod/MetaUser.setup.json
jq -e '.importArts["SplitMod.Basic"] | tostring | test("\\.ir")' .lake/build/ir/SplitMod/MetaDirect.setup.json

# A recursive `partial def` is added as an `opaque`, so it supplies a deferred `partial def`, whose
# placeholder records that kind. The private run installs its parts only if it wrote the same `.olean`
# as the public run.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.PartialUse SplitMod.PartialAll
LEAN_ABORT_ON_PANIC=1 lake build partialClient
capture ./.lake/build/bin/partialClient
printf '8\n' > "$CAPTURED.out.expected"
check_out_file
echo "== native deferred partial importer: exact output 8"
test -e .lake/build/lib/lean/SplitMod/Partial.olean
test -e .lake/build/lib/lean/SplitMod/Partial.olean.server
test -e .lake/build/lib/lean/SplitMod/Partial.olean.private

# `leanir` generates the code of a split module, which calls compiler-generated declarations of
# imports whose code was generated during elaboration (`SplitMod.Codegen`).
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.Codegen
test -s .lake/build/ir/SplitMod/Codegen.c
# A plain importer that calls the split module's functions, and its own importer, generate their
# code after the split module's.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.CodegenUse SplitMod.CodegenUse2
test -s .lake/build/ir/SplitMod/CodegenUse2.c
# A deferred theorem with a `let` in its statement
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.LetStmt
# A re-exporter that generates its code during elaboration (`ReExp`, `public import` and `import all`
# of a split module) passes the split module on to its plain importers, which must postpone their
# code generation.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.ReExpUse
test -s .lake/build/ir/SplitMod/ReExpUse.c
# An `import all` of a module loads its IR, but not that of the modules it imports: an `import all` of a
# plain importer of a split module must postpone its code generation as well.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.ImportAllUse
test -s .lake/build/ir/SplitMod/ImportAllUse.c
# A binders-only supply whose binder types postpone part of their elaboration (an untyped `fun`, a
# coercion)
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.BinderPostponed
# A typeless theorem that includes the second of two anonymous instance section variables
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.AnonInstVar
# Universe-sensitive theorem/Prop headers and non-Prop/partial-definition controls.
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.Universes
# A `noncomputable section` marks a definition that cannot be compiled noncomputable, as without the
# split, and `leanir` leaves it out; compiling it fails without a panic, split and unsplit
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.NoncompSection SplitMod.NoncompSectionPlain
test -s .lake/build/ir/SplitMod/NoncompSection.c
# A plain importer compiles and evaluates code that uses a definition of a split module's public file
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.EvalImporter
test -s .lake/build/ir/SplitMod/EvalImporter.c
# An `#eval` reports its messages in the same order in a split module with declarations left to
# `leanir`, in a module that postpones its code generation itself, and in one that does not
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.EvalOrder PostponeEval.EvalOrder SplitMod.EvalOrderPlain
# `leanir` compiles a declaration with the options at the declaration, which override the library's:
# `declOptG` has no extracted closed term
LEAN_ABORT_ON_PANIC=1 lake build PostponeEval.DeclOptions
test -s .lake/build/ir/PostponeEval/DeclOptions.c
if grep -q 'declOptG.*closed' .lake/build/ir/PostponeEval/DeclOptions.c; then
  fail "Expected no extracted closed term in declOptG"
fi
# Negative control: evaluating a deferred definition of a split module, whose code is generated after
# the private file, fails with an error naming the declaration and its module, not with broken code
capture_fail lake build Errors.EvalDeferred
check_out_contains "cannot generate code that uses \`revAll\`"
check_out_contains "split module \`SplitMod.Codegen\`"
if grep -Fq PANIC "$CAPTURED.out.produced"; then fail "Expected no PANIC"; fi
# A declaration compiled during elaboration keeps that code, as without the split: `leanir` must not
# compile it again after later attributes (`@[csimp]`, `implemented_by`) change what it would compile to.
# `import all` importers check the `.ir` (`LateIR`, `ForGoodIR`, `MetaLateCsimpAll`) and run its `meta`
# code (`MetaLateImplByAll`); plain importers run the `.olean`'s (`MetaLateImplByUse`, `MetaLateCsimpUse`).
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.LateIR SplitMod.ForGoodIR
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.MetaLateImplByUse SplitMod.MetaLateImplByAll
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.MetaLateCsimpUse SplitMod.MetaLateCsimpAll
# A `meta` importer of a split module sees its exported compiler data, as without the split, also
# where it loads the module's `.ir`: `SigB` calls `wrapA`, whose body `SigA` does not expose, and not
# its private helper, and a `meta` importer runs that code (`SigC`)
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.SigC
grep -q 'lp_split__module_wrapA(' .lake/build/ir/SplitMod/SigB.c
if grep -q helperA .lake/build/ir/SplitMod/SigB.c; then fail "SigB calls SigA's private helper"; fi
# A `meta` importer runs a split module's ordinary initializer by the interpreter, from the `.ir` that
# `leanir` wrote (`InitCellUse`)
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.InitCellUse
# An `import all` importer and the `meta` code of a `meta` importer call code that `leanir` generated
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.ReachAll SplitMod.ReachMeta

# The private file supplies a deferred declaration only with a safe `def` or `theorem` whose value does
# not reach the placeholder through the public file.
capture_fail lake build Errors.Cycle
check_out_contains "which depends on 'cycA' itself"
capture_fail lake build Errors.AxiomSupply
check_out_contains "'axThm' is declared in the public file but has no implementation"
capture_fail lake build Errors.UnsafeSupply
check_out_contains "implementation of 'unsafeD' must not be \`unsafe\`"
# A `private inductive` named like a deferred `def` reaches the supply check, which refuses its form.
# The end-of-file error below also appears when the supply check accepts the form: only a `def` or
# `theorem` marks a deferred declaration as supplied.
capture_fail lake build Errors.InductiveSupply
check_out_contains "'indT' is declared in the public file without a value, so the private file must implement it"
check_out_contains "not by this declaration"
check_out_contains "'indT' is declared in the public file but has no implementation"
# A `private structure` named like a deferred `def` does not reach the supply check: its constructor
# and fields are public declarations, which the private file refuses.
capture_fail lake build Errors.StructureSupply
check_out_contains "private files cannot declare public declarations"
check_out_contains "'strT' is declared in the public file but has no implementation"
# Both refused: the private run installs none of the module's parts beyond the public `.olean`.
for mod in InductiveSupply StructureSupply; do
  test -e ".lake/build/lib/lean/Errors/$mod.olean"
  test ! -e ".lake/build/lib/lean/Errors/$mod.olean.server"
  test ! -e ".lake/build/lib/lean/Errors/$mod.olean.private"
done
# The supply must have the declared kind: an `opaque` from a `partial def` does not supply a `def`,
# and a `def` does not supply a `partial def`.
capture_fail lake build Errors.PartialForDef
check_out_contains "implementation of 'pfd' does not match its declaration in the public file"
check_out_contains "expected Lean.ConstantKind.defn"
check_out_contains "but got Lean.ConstantKind.opaque"
capture_fail lake build Errors.DefForPartial
check_out_contains "implementation of 'dfp' does not match its declaration in the public file"
check_out_contains "expected Lean.ConstantKind.opaque"
check_out_contains "but got Lean.ConstantKind.defn"

# The private file is not a module of its own.
capture_fail lake build SplitMod.Basic.private

# Changing only the private file leaves plain importers up to date, but not `import all` ones.
perl -p -i -e 's/n \+ implOffset/implOffset + n/' SplitMod/Basic.private.lean
lake build SplitMod.Basic
lake build --no-build SplitMod.Use
capture_fail lake build --no-build SplitMod.UseAll
lake build SplitMod.UseAll

# Bodiless declarations need a private file.
capture_fail lake build Errors.NoPrivate
check_out_contains "may only be omitted if the module has a private file"

capture_fail lake build Errors.Missing
check_out_contains "'y₂' is declared in the public file but has no implementation"

capture_fail lake build Errors.Mismatch
check_out_contains "type mismatch"

capture_fail lake build Errors.PublicInPrivate
check_out_contains "private files cannot declare public declarations"

# The private file must not change how the public file elaborates.
capture_fail lake build Errors.Diverge
check_out_contains "elaborates differently"

# Plain importers only wait for the public file: they are elaborated even if the private file fails.
capture_fail lake build Errors.UsePrivateFails
check_out_contains "Built Errors.UsePrivateFails"
check_out_contains "Building Errors.PrivateFails"

capture_fail lake build Errors.BinderName
check_out_contains "binder \`m\` must be named \`n\` as in the public file"

# A private file may not change what importers see of a public declaration, which they read from the
# public file's `.olean` only: it may not add an attribute (global or scoped) to one.
for case in "AttrInline inline inlineMe" "AttrCsimp csimp slow_eq" "AttrImplBy implemented_by spec" \
    "AttrExtern extern logF" "AttrExport export exported" "AttrSimp simp pubThm" \
    "AttrScoped simp ScopedNs.scopedThm"; do
  set -- $case
  capture_fail lake build "Errors.$1"
  check_out_contains "attribute \`[$2]\` on the public declaration \`$3\`"
done
# It may add attributes to its own private declarations, and local attributes
LEAN_ABORT_ON_PANIC=1 lake build SplitMod.AttrPrivateOk
grep -q 'attr_private_ok_helper(' .lake/build/ir/SplitMod/AttrPrivateOk.c
grep -q 'lean_nat_log2(' .lake/build/ir/SplitMod/AttrPrivateOk.c
