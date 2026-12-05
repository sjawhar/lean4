import Lean
import Lake
/-!
Coverage net for Lake's "usage cutoff": Lake skips recompiling a module `M` when every imported
name `M` used has an unchanged digest, keeping `M`'s old compiled code. For that to be sound, every
piece of imported state the compiler reads while (re)compiling `M` must be covered by some digest.

This test enumerates every registered persistent environment extension, computes which of them are
reachable from the compiler's code-generation entry points (BFS over
`ConstantInfo.getUsedConstantsAsSet`, `@[implemented_by]` targets, `_unsafe_rec` definitions and
extern-to-export edges: a reached constant with `@[extern "sym"]` data reaches the declaration
marked `@[export sym]`, which is how `Meta.whnf`, `inferType` and the like are forward-declared,
started from `Lean.compileDecls` (which calls the compiler through `compileDeclsRef`),
`Lean.Compiler.LCNF.main`, `Lean.IR.compile`, `Lean.Compiler.LCNF.emitC`,
`Lean.Compiler.LCNF.builtinPassManager`, `Lean.Compiler.LCNF.Simp.ConstantFold.builtinFolders`, plus
the Lean functions the C++ IR interpreter (`src/library/ir_interpreter.cpp`) calls by
`extern "C" lean_*` export name), and fails
unless every reachable extension is classified into one of the coverage classes the usage-cutoff
machinery relies on: `R1` (own-declaration entries, covered by the declaration's own digest), `R5`
(entries one module writes about another's declarations, covered by the writer's closure digest),
`specCache` (a cache keyed by expression, checked per key by the keys the module looked up),
`viaOwnEntries` (read only while compiling the declaration it belongs to, so its effect shows in that
declaration's own digested entries), `moduleLocal` (never exported to `.olean` in a way another
module's compile can observe), or `recording` (written by usage/extra-module-use bookkeeping, never
read to generate code). An extension absent from the
table defaults to `notRead` ("unreachable from the compiler entry points"), correct only when the
BFS does not find it reachable; a reachable extension defaulting to (or explicitly classified)
`notRead`, or explicitly marked `uncovered` (fits no class), fails the test. The table may not name
an extension that is not registered. Each registered extension's name, after the `aliases` table
(names that are not the constant holding the extension), must be a constant of the environment,
otherwise the BFS could never reach it and it would silently default to `notRead`.

Every reachable table classified `R1`, `R1R5`, `R5`, `specCache` or `viaOwnEntries` needs rows in `writers`: each
function in `src/` that writes it (and its public wrappers), with the `Mechanism` that covers a write from outside
the declaring module or outside the compiler, and the evidence. Each writer must be a constant of the environment,
an `R5` or `R1R5` table needs a `tableDigest` writer, a `specCache` table's writers must be `specKeys`, and an
`uncovered` writer fails the test. Every table the compiler reads for an imported name is either encoded in the
declaring module's digests or listed under another class. Compiled
entries (IR, LCNF base and mono code, impure signatures, spec info, dead-branch summaries and the
representation caches: trivial-structure info, impure type, mono type, constructor layout) are `R1`: their
entries for the module's own names are read by `ModuleUsage.entriesEnc`, so any writer, inside or outside the
compiler, is covered by the declaration's digest (`ownDeclDigest`); importers resolve a name's compiled entries
through its defining module (`getModuleIdxFor?`), which records every name it is asked about (`noteResolved`), and
Lake rebuilds a module when a closure module changes what such a name resolves to. The specialization cache (`specCache`) is covered per key: the module
records the keys it looked up and exports the keys it created, and Lake rebuilds it when the providers of a
looked-up key in its closure change; only keys and specialization names are compared. In the pass manager and
folder tables (`R5`), entries are in `tableDigest` with the installer's or folder's digest, state written
without an entry is not exported, so it changes only the writing module's own compile, and a compile with any
pass or folder beyond the built-in ones makes every digested import an extra use (`recordCompilerCode`).

The classification is compared with two hand-written lists, not with what the digest code reads: every table
classified `R1` or `R1R5` must be listed in `ModuleUsage.digestedOwnTables` (src/Lean/Util/ModuleUsage/Compiled.lean),
every `R5` or `R1R5` table in `ModuleUsage.digestedCrossTables` (src/Lean/Util/ModuleUsage.lean), and both lists
may name only registered extensions. This test does not check that `attrsEnc`, `entriesEnc`,
`isDeclMeta` or `tableDigest` read a listed table; only the harness's end-to-end cases can catch a read
dropped from them. `viaOwnEntries` is the one class for a table the digest code does not read itself: its
effect reaches importers only through the declaration's own digested entries.

The same BFS also finds every other process-global value a compile reads: each reached constant with an
initializer (`initialize`, `builtin_initialize`) that is not a registered persistent extension. Option
declarations and internal exception ids are covered by their type: an option's value comes from the module's
options, which are in its trace, or from code that sets options around a compile, which is a hook; an exception
id only names an exception. Every other one needs a row in `globals` (`GlobalClass`); a reached global without a
row fails the test. The hooks are the values that hold code the compile calls (`hook`): each is either compared
with its built-in value at every compile or private, so that a module that installs other code there gets every
digested import as an extra use (`recordCompilerCode`).
-/
open Lean

/-- Coverage class a registered persistent environment extension is assigned, per the classes the
Lake usage-cutoff digest machinery relies on. -/
inductive UsageClass where
  | R1 | R5 | R1R5 | specCache | viaOwnEntries | moduleLocal | recording
  | notRead | uncovered
deriving BEq

def UsageClass.asString : UsageClass → String
  | .R1 => "R1" | .R5 => "R5" | .R1R5 => "R1+R5" | .specCache => "specCache"
  | .viaOwnEntries => "viaOwnEntries"
  | .moduleLocal => "moduleLocal" | .recording => "recording"
  | .notRead => "notRead" | .uncovered => "uncovered"
instance : ToString UsageClass := ⟨UsageClass.asString⟩

/-- Some registered extensions use a `name` that is not the full name of the constant that holds
them (a short label, or a field of a structure-valued `builtin_initialize`); this maps such names to
the constant the reachability BFS can actually find. -/
def aliases : List (Name × Name) := [
  (`reducibilityCore, `Lean.reducibilityCoreExt), (`reducibilityExtra, `Lean.reducibilityExtraExt),
  (`recExt, `Lean.Meta.recExt), (`symSimpVariantExtension, `Lean.Meta.Sym.Simp.symSimpVariantExtension),
  (`symDSimpVariantExtension, `Lean.Meta.Sym.DSimp.symDSimpVariantExtension),
  (`cbvOpaqueExt, `Lean.Meta.Tactic.Cbv.cbvOpaqueExt), (`cbvEvalExt, `Lean.Meta.Tactic.Cbv.cbvEvalExt),
  (`envLinterSnapshotExt, `Lean.Linter.envLinterSnapshotExt),
  (`Lean.PrettyPrinter.mkCombinatorFormatterAttribute, `Lean.PrettyPrinter.combinatorFormatterAttribute),
  (`Lean.PrettyPrinter.mkCombinatorParenthesizerAttribute, `Lean.PrettyPrinter.combinatorParenthesizerAttribute),
  (`Lean.identifierSuggestForAttr.existingToIncorrect,
    Lean.mkPrivateNameCore `Lean.IdentifierSuggestion `Lean.identifierSuggestionsImpl),
  (`Lean.identifierSuggestForAttr.incorrectToExisting,
    Lean.mkPrivateNameCore `Lean.IdentifierSuggestion `Lean.identifierSuggestionsImpl),
  (`cbvSimprocExt, `Lean.Meta.Tactic.Cbv.cbvSimprocExtension),
  (`Lean.Meta.NormCast.normCastExt.up, `Lean.Meta.NormCast.normCastExt),
  (`Lean.Meta.NormCast.normCastExt.down, `Lean.Meta.NormCast.normCastExt),
  (`Lean.Meta.NormCast.normCastExt.squash, `Lean.Meta.NormCast.normCastExt),
  (`specMap, `Lean.Elab.Tactic.Do.SpecAttr.specAttr),
  (`internalSpecMap, `Lean.Elab.Tactic.VCGen.SpecAttr.specAttr)]

/-- `extension name → (class, reason)`. Only extensions the BFS below finds reachable need to be
present and non-`notRead`/`uncovered`; everything else defaults to `notRead`. -/
def classification : List (Name × UsageClass × String) := [
  (`Lean.Compiler.LCNF.monoTypeExt, .R1,
    "Mono-phase type of a declaration, written for inductives and constructors by `compileInductives` \
    (`setOtherDeclMonoType`, src/Lean/Compiler/LCNF/MonoTypes.lean) and, for other names, on a cache \
    miss in the mono phase (`getOtherDeclMonoType`). Not a function of the kernel data alone: `toMonoType` \
    converts the base type (`toLCNFType`: `whnfD`, `whnf` at `.all` transparency, the exposure \
    scope, src/Lean/Compiler/LCNF/Types.lean:130-168) and reads the trivial-structure caches. Encoded \
    per own name by `entriesEnc` (`monoTypeExt.find?`)."),
  (`Lean.Meta.instanceExtension, .R1R5,
    "Entries record a decl as a class instance; `attrsEnc` covers those for the module's own declarations and \
    `tableDigest` those another module adds for an imported decl."),
  (`Lean.Meta.matcherLikeExt, .R1,
    "`markMatcherLike` (src/Lean/Meta/Match/MatcherInfo.lean:192-193) is public; the elaborator calls it \
    in src/Lean/Meta/Constructions/CasesOnSameCtor.lean:105 for the `.het` auxiliary it just built. \
    `attrsEnc` encodes the tag of each own declaration (`Meta.isMatcherLikeCore`)."),
  (`Lean.noncomputableExt, .R1, "Own-declaration marker, in `attrsEnc`. The only writer is `TagDeclarationExtension.tag`, directly or through `addNoncomputable` (src/Lean/Compiler/NoncomputableAttr.lean:19-20); it asserts the declaration is not imported (src/Lean/EnvExtension.lean:120) and a failed assertion returns the unchanged environment. `isTagged` of an imported name reads only its own module's entries."),
  (`reducibilityExtra, .R5, "Entries another module may add for an imported decl's reducibility; `tableDigest` reads the module's exported entries."),
  (`Lean.Compiler.LCNF.baseExt, .R1, "Own-declaration LCNF base-phase code, read by `entriesEnc` whoever wrote it. An entry written for another module's name is not read: importers resolve a name's code through its defining module."),
  (`Lean.builtinInitAttr, .R1, "Own-declaration marker, in `attrsEnc`. The `builtin_init` handler rejects imported declarations (src/Lean/Attributes.lean:295-296), as does `ParametricAttribute.setParam` (:329-330), which `setBuiltinInitAttr` (src/Lean/Compiler/InitAttr.lean:146-147) and `declareBuiltin` (:149-157, a fresh name) call. `getParam?` of an imported name reads only its own module's entries (src/Lean/Attributes.lean:313-318)."),
  (`Lean.Compiler.LCNF.specExtension, .R1, "Own-declaration spec entries, read by `entriesEnc` whoever wrote them. An entry written for another module's name is not read: importers resolve a name's entries through its defining module."),
  (`Lean.Compiler.inlineAttrs, .R1, "Own-declaration marker, in `attrsEnc`. The five inline attributes' handler rejects imported declarations (src/Lean/Attributes.lean:381-382), as does `EnumAttributes.setValue` (:403-404), which `Compiler.setInlineAttribute` (src/Lean/Compiler/InlineAttrs.lean:80-81) calls. `getValue` of an imported name reads only its own module's entries (src/Lean/Attributes.lean:394-398)."),
  (`Lean.neverExtractAttr, .R1, "Own-declaration marker, in `attrsEnc`. The attribute handler rejects imported declarations (src/Lean/Attributes.lean:210-211), as does `TagAttribute.setTag` (:225-226). `hasTag` of an imported name reads only its own module's entries (:232-233)."),
  (`Lean.auxRecExt, .R1,
    "`markAuxRecursor` (src/Lean/AuxRecursor.lean:29-30) is public; the elaborator calls it right after \
    the `addDecl`/`addAndCompile` of the aux recursor each generator builds (e.g. \
    src/Lean/Meta/Constructions/CasesOn.lean:78,80; BRecOn.lean:110,285; RecOn.lean:57; \
    CtorElim.lean:157,205; CasesOnSameCtor.lean:106). `attrsEnc` encodes the tag of each own declaration \
    (`auxRecExt.isTagged`)."),
  (`Lean.projectionFnInfoExt, .R1,
    "`addProjectionFnInfo` (src/Lean/ProjFns.lean:33-34) is public; the elaborator calls it in \
    `mkProjections` (src/Lean/Meta/Structure.lean:117) for the projection it is synthesizing. `attrsEnc` \
    encodes the entry of each own declaration (`getProjectionFnInfo?`)."),
  (`Lean.Compiler.specializeAttr, .R1, "Own-declaration marker, in `attrsEnc`. The `specialize` handler rejects imported declarations (src/Lean/Attributes.lean:295-296), as does `ParametricAttribute.setParam` (:329-330); it has no other writer. `getParam?` of an imported name reads only its own module's entries (:313-318)."),
  (Lean.mkPrivateNameCore `Lean.Compiler.ModPkgExt `Lean.modPkgExt, .R1,
    "The module's package, included in every node digest of the module (`ModuleUsage.ownNodes`)."),
  (Lean.mkPrivateNameCore `Lean.Compiler.LCNF.ToImpureType `Lean.Compiler.LCNF.impureTrivialStructureInfoExt, .R1,
    "Whether an inductive's impure representation is a trivial structure, written by `compileInductives` \
    (`setHasTrivialImpureStructure?`, src/Lean/Compiler/LCNF/ToImpureType.lean). Not a function of \
    the kernel data alone: the predicate `impureIrrelevantType` runs `whnfD`, `isProp` and \
    `isTypeFormerType`, and the constructor fields are read at default transparency \
    (src/Lean/Compiler/LCNF/Irrelevant.lean:21-72). Encoded per own inductive by `entriesEnc` \
    (`findTrivialImpureStructureInfo?`)."),
  (`Lean.Compiler.weakSpecializeAttr, .R1, "Own-declaration marker, in `attrsEnc`. The attribute handler rejects imported declarations (src/Lean/Attributes.lean:210-211), as does `TagAttribute.setTag` (:225-226). `hasTag` of an imported name reads only its own module's entries (:232-233)."),
  (`Lean.Compiler.LCNF.UnreachableBranches.functionSummariesExt, .R1, "Own-declaration summaries, read by `entriesEnc` whoever wrote them. An entry written for another module's name is not read: importers resolve a name's summary through its defining module."),
  (`Lean.exportAttr, .R1, "Own-declaration marker, in `attrsEnc`. The `export` handler rejects imported declarations (src/Lean/Attributes.lean:295-296), as does `ParametricAttribute.setParam` (:329-330); it has no other writer. `getParam?` of an imported name reads only its own module's entries (:313-318)."),
  (`Lean.IR.declMapExt, .R1,
    "Own-declaration IR code, read by `entriesEnc` for each own name, whoever wrote it. Importers resolve a \
    name's IR through the module `getModuleIdxFor?` picks among the modules that list it (`findExtEntry?`), which \
    records each name it is asked about (`noteResolved`); the usage data lists each with the module and kinds it \
    resolved to (`resolvedGroups`), and Lake rebuilds them when a closure module whose provides changed gains, \
    loses or changes such a name."),
  (Lean.mkPrivateNameCore `Lean.Compiler.LCNF.ToImpureType `Lean.Compiler.LCNF.impureTypeExt, .R1,
    "IR type of an inductive, written by `setImpureType` from `compileInductives` \
    (src/Lean/Compiler/LCNF/ToImpureType.lean). Not a function of the kernel data alone: \
    `computeImpureType` walks the constructor field types with `forallTelescope` and converts \
    them through `toLCNFType`/`toMonoType`, which use `whnfD`, `whnf` at `.all` transparency and the \
    exposure scope (src/Lean/Compiler/LCNF/Types.lean:130-168). Encoded per own inductive by `entriesEnc` \
    (`findImpureType?`)."),
  (`Lean.indirectModUseExt, .recording,
    "Infrastructure for `shake`'s extra-import-dependency recording (module docstring of src/Lean/ExtraModUses.lean); \
    only consulted by `recordExtraModUseFromDecl` (src/Lean/ExtraModUses.lean) to propagate a \
    further bookkeeping entry, never to decide what code is generated. That entry is `.olean` data: each module's \
    entries are in its provides digest (`ModuleUsage.ownIndirect`), which Lake checks against `resolved`."),
  (Lean.mkPrivateNameCore `Lean.Structure `Lean.structureExt, .R1,
    "`registerStructure` (src/Lean/Structure.lean:111-122) and `setStructureParents` (:128-131) are called \
    only by the `structure` elaborator for the structure it declares (src/Lean/Elab/Structure.lean:1303,1558). \
    The entry is not a function of the kernel data alone: whether a parent is a subobject or a copied \
    parent, and the parent projections, come from elaborating the `extends` clause \
    (src/Lean/Elab/Structure.lean:1292-1302,1555-1558). The whole `StructureInfo` of each own \
    structure is in `attrsEnc`."),
  (`Lean.classExtension, .R1R5,
    "Entries record a decl as a class; `attrsEnc` covers those for the module's own declarations \
    (`getOutParamPositions?`) and `tableDigest` those another module marks for an imported decl."),
  (`Lean.Compiler.LCNF.passManagerExt, .R5,
    "`@[cpass]` installers another module may add (src/Lean/Compiler/LCNF/Passes.lean:169-199); each exported \
    entry is in the module's cross-module table digest with the installer's digest, and installers apply in \
    import order (closure digests hash the closure in import order). State written without an entry is not \
    exported, so it changes only the writing module's own compile, whose results are in its compiled entries \
    and, for specializations, in the providers importers check. An installed pass runs inside the compiler and \
    can read any environment state, so a module compiled with any pass beyond the built-in ones has every \
    imported module with digests as an extra use (`recordCompilerCode`)."),
  (Lean.mkPrivateNameCore `Lean.ExtraModUses `Lean.extraModUses, .recording,
    "Infrastructure for `shake`'s extra-import-dependency recording (module docstring of src/Lean/ExtraModUses.lean); \
    written/read by `recordExtraModUseCore`/`recordExtraModUseFromDecl` (src/Lean/ExtraModUses.lean) \
    purely to track additional imports `shake` should require, never to decide generated code."),
  (`Lean.Compiler.LCNF.postponedCompileDeclsExt, .moduleLocal,
    "`addImportedFn := fun _ => {}` (in the extension's registration, src/Lean/Compiler/LCNF/Main.lean) discards any imported \
    `.olean` entries outright, and the only non-empty export channel is `private` \
    (its `exportEntriesFnEx?` in the same registration, \"`leanir` imports the target module privately\"); \
    the sole reader of that private channel is `leanir`'s own driver re-opening the *same* target \
    module in a separate process (src/LeanIR.lean:151), never a downstream module's ordinary \
    compile. The entries never cross the ordinary import graph the usage-cutoff machinery covers."),
  (Lean.mkPrivateNameCore `Lean.Compiler.LCNF.ToImpureType `Lean.Compiler.LCNF.ctorLayoutExt, .R1,
    "Runtime layout of a constructor, written by `compileInductives` \
    (`setCtorLayout`, src/Lean/Compiler/LCNF/ToImpureType.lean). Not a function of the kernel data alone: \
    `fillCache` runs `forallTelescopeReducing` on the constructor type and converts each field \
    type through the base, mono and impure type caches, at default transparency. Encoded per own \
    constructor by `entriesEnc` (`findCtorLayout?`)."),
  (Lean.mkPrivateNameCore `Lean.Compiler.MetaAttr `Lean.metaExt, .R1, "Own-declaration `meta` mark, in `attrsEnc`. The only writer is `markMeta` (src/Lean/Compiler/MetaAttr.lean; callers: `addAndCompile` in src/Lean/AddDecl.lean and src/Lean/Elab/MutualDef.lean:1080,1215), which goes through `TagDeclarationExtension.tag`; it asserts the declaration is not imported (src/Lean/EnvExtension.lean:120) and a failed assertion returns the unchanged environment."),
  (`Lean.regularInitAttr, .R1, "Own-declaration marker, in `attrsEnc`. The `init` handler rejects imported declarations (src/Lean/Attributes.lean:295-296), as does `ParametricAttribute.setParam` (:329-330); it has no other writer. `getParam?` of an imported name reads only its own module's entries (:313-318)."),
  (Lean.mkPrivateNameCore `Lean.Compiler.LCNF.MonoTypes `Lean.Compiler.LCNF.trivialStructureInfoExt, .R1,
    "Trivial-structure info of an inductive, written by `compileInductives` \
    (`setHasTrivialStructure?`, src/Lean/Compiler/LCNF/MonoTypes.lean). Not a function of the kernel \
    data alone: the computation reads the constructor fields at default transparency \
    (`Meta.forallTelescopeReducing`, `isProp`, `isTypeFormerType`: src/Lean/Compiler/LCNF/Irrelevant.lean:21-72), \
    so it depends on the module's local reducibility. Encoded per own inductive by `entriesEnc` \
    (`findTrivialStructureInfo?`), so a change shows in the inductive's digest."),
  (`Lean.Compiler.LCNF.Simp.ConstantFold.folderExt, .R5,
    "Constant-folder entries another module may add (src/Lean/Compiler/LCNF/Simp/ConstantFold.lean:818-839); \
    each exported entry is in the module's cross-module table digest with the folder's digest, and \
    applied in import order (closure digests hash the closure in import order). State written without an \
    entry is not exported, so it changes only the writing module's own compile, whose results are in its \
    compiled entries and, for specializations, in the providers importers check. A folder runs inside the \
    compiler and can read any environment state, so a module compiled with any folder beyond the built-in ones \
    has every imported module with digests as an extra use (`recordCompilerCode`)."),
  (`Lean.Compiler.LCNF.monoExt, .R1, "Own-declaration LCNF mono-phase code, read by `entriesEnc` whoever wrote it. An entry written for another module's name is not read: importers resolve a name's code through its defining module."),
  (Lean.mkPrivateNameCore `Lean.AuxRecursor `Lean.sparseCasesOnExt, .R1,
    "`markSparseCasesOn` (src/Lean/AuxRecursor.lean:57-58) is public; the elaborator calls it in \
    src/Lean/Meta/Constructions/CtorElim.lean:206 and src/Lean/Meta/Constructions/SparseCasesOn.lean:149 \
    for the auxiliary it just generated. `attrsEnc` encodes the tag of each own declaration \
    (`isSparseCasesOn`)."),
  (Lean.mkPrivateNameCore `Lean.Compiler.MetaAttr `Lean.declMetaExt, .R1R5,
    "`setDeclMeta` (src/Lean/Compiler/MetaAttr.lean) is public with no ownership check, and \
    `IR.inferMeta` also marks the `meta` closure of an own declaration (src/Lean/Compiler/IR/Meta.lean:32-49); \
    `isDeclMeta` (same file) decides which IR bodies a module exports for interpretation \
    (src/Lean/Compiler/IR/CompilerM.lean:94-108,233). `isDeclMeta` of an own declaration is in \
    `attrsEnc` (R1), an entry for another module's declaration is in the cross-module table digest (R5)."),
  (Lean.mkPrivateNameCore `Lean.Compiler.LCNF.Specialize `Lean.Compiler.LCNF.Specialize.specCacheExt, .specCache,
    "Expression-keyed specialization cache (`specCacheExt`, `cacheSpec` and `findSpecCache?` in src/Lean/Compiler/LCNF/Specialize.lean), resolving a key to \
    its last provider in import order. The compile records every key it looks up (`findSpecCache?`, \
    `recordSpecLookup`) and the module exports the keys it created with each specialization's name \
    (`ModuleUsage.ownSpecKeys`, `lookedUpSpecKeys`); Lake rebuilds a module when the providers of a looked-up key in \
    its closure change (`UsageSidecar.specProvidersUnchanged`). Only keys and specialization names are \
    compared, not the specialization's code, which is in its own module's compiled entries."),
  (`Lean.noConfusionExt, .R1,
    "`markNoConfusion` (src/Lean/AuxRecursor.lean:87-88) is called only right after each \
    `noConfusion`-generator's own `addDecl` of the declaration it is building \
    (src/Lean/Meta/Constructions/NoConfusion.lean:258,353,429), so only the defining module writes it \
    (`MapDeclarationExtension.insert` drops a write for an imported name, src/Lean/EnvExtension.lean:178-179). \
    Both `.regular` and `.perCtor` entries of an own declaration are in `attrsEnc`."),
  (Lean.mkPrivateNameCore `Lean.OriginalConstKind `Lean.privateConstKindsExt, .R1,
    "`recordOriginalConstKind` (src/Lean/AddDecl.lean) is public and `addDeclCore` (same file) \
    writes the kind of the declaration it adds when the exported constant differs. `attrsEnc` encodes \
    the kind of each own declaration (`getOriginalConstKind?`)."),
  (`Lean.Compiler.implementedByAttr, .R1, "Own-declaration marker, in `attrsEnc`. The `implemented_by` handler rejects imported declarations (src/Lean/Attributes.lean:295-296), as does `ParametricAttribute.setParam` (:329-330), which `Compiler.setImplementedBy` (src/Lean/Compiler/ImplementedByAttr.lean:70-71) and its monadic wrapper (:75-79) call. `getParam?` of an imported name reads only its own module's entries (src/Lean/Attributes.lean:313-318)."),
  (`Lean.externAttr, .R1, "Own-declaration marker, in `attrsEnc`. The `extern` handler rejects imported declarations (src/Lean/Attributes.lean:295-296), as does `ParametricAttribute.setParam` (:329-330); it has no other writer. `getParam?` of an imported name reads only its own module's entries (:313-318)."),
  (`reducibilityCore, .R1, "Own-declaration reducibility, in `attrsEnc`. The only writer, `setReducibilityStatusCore` (src/Lean/ReducibilityAttrs.lean:93-104), sends a global status for an imported name to `reducibilityExtra` (:95-98); `setReducibilityStatus` (:266-267) and the attribute handler (:190) go through it. `getReducibilityStatusCore` reads only the imported name's own module entries from this table (:86-90)."),
  (`Lean.Compiler.CSimp.ext, .R5, "`@[csimp]` entries another module may add for an imported decl; every exported entry is in `tableDigest`."),
  (`Lean.Compiler.nospecializeAttr, .R1, "Own-declaration marker, in `attrsEnc`. The attribute handler rejects imported declarations (src/Lean/Attributes.lean:210-211), as does `TagAttribute.setTag` (:225-226). `hasTag` of an imported name reads only its own module's entries (:232-233)."),
  (`Lean.Compiler.LCNF.impureSigExt, .R1, "Own-declaration impure signature, read by `entriesEnc` whoever wrote it. An entry written for another module's name is not read: importers resolve a name's signature through its defining module."),
  (Lean.mkPrivateNameCore `Lean.Compiler.LCNF.ToImpure `Lean.Compiler.LCNF.taggedReturnAttr, .viaOwnEntries,
    "Module-private, read only at src/Lean/Compiler/LCNF/ToImpure.lean:347 for the declaration \
    being lowered (written at src/Lean/Compiler/LCNF/ToImpure.lean:23); its effect reaches \
    importers only through that declaration's own impure signature and IR, which `entriesEnc` \
    encodes. The digest code does not read the attribute itself, so it is not in \
    `ModuleUsage.digestedOwnTables`."),
  (`Lean.Meta.Match.Extension.extension, .R1R5,
    "`MatcherInfo` of the matcher it describes, written by `Match.addMatcherInfo` \
    (src/Lean/Meta/Match/MatcherInfo.lean:150-151) right after the `addDecl` of that matcher \
    (src/Lean/Meta/Match/Match.lean:1117,1126; src/Lean/Meta/Constructions/CasesOnSameCtor.lean:225); \
    all fields of an own matcher's entry are in `attrsEnc` (R1). `Extension.addMatcherInfo` (:138-140) has \
    no own-module check, and `SMap.find?` prefers local writes (src/Lean/Data/SMap.lean:60-62), so an \
    entry a module writes for another module's matcher is in the cross-module table digest (R5). The \
    compiler reads `MatcherInfo.arity` and the alternatives' parameter counts \
    (src/Lean/Compiler/LCNF/ToLCNF.lean:541-545)."),
  (`Lean.matchPatternAttr, .R1,
    "`TagAttribute` on the tagged declaration itself (src/Lean/Meta/Match/MatchPatternAttr.lean:34-36); \
    read by `canUnfoldAtMatcher` (src/Lean/Meta/GetUnfoldableConst.lean:42) inside `whnfMatcher`, so \
    it changes what `whnf` unfolds, and the digest of the tagged declaration covers the tag \
    through its attributes encoding (src/Lean/Util/ModuleUsage/Compiled.lean)."),
  (`Lean.Meta.unificationHintExtension, .R5,
    "Any module may add a hint for declarations it did not define \
    (`addUnificationHint`, src/Lean/Meta/UnificationHint.lean); the writer's exported entries \
    are part of the cross-module table digest, each with its discrimination-tree keys, which the writer \
    computes in its own environment and `tryUnificationHints` matches on when it reads the whole table, so \
    the table digest stays exact against the matcher. The hints that match inside a compile are recorded \
    (`recordHintsIfCompiling` in `tryUnificationHints`): if one comes from an imported module with digests, \
    every digested import is an extra use of the module (`ModuleUsage.writeUsage`; a toolchain hint is pinned \
    by the Lean githash). An instance a hint resolves records compiler code (`recordIfCompiling` in \
    `synthInstanceCore?`, src/Lean/Meta/SynthInstance.lean) (case `tc_hint`)."),
  (`Lean.auxParentProjInfoExt, .R1,
    "`addAuxParentProjectionInfo` (src/Lean/ProjFns.lean:77-78) is public; the elaborator calls it in \
    `mkCoercionToCopiedParent` (src/Lean/Elab/Structure.lean:1440) for the parent projection of the \
    structure being declared. The only reader, `getStuckMVar?` (src/Lean/Meta/WHNF.lean:368-373), looks \
    up the head projection and reports a stuck metavariable. `attrsEnc` encodes the entry of each own \
    declaration (`getAuxParentProjectionInfo?`)."),
  (`Lean.Elab.Structural.eqnInfoExt, .R1,
    "`registerEqnsInfo` (src/Lean/Elab/PreDefinition/Structural/Eqns.lean) is public and inserts \
    the `EqnInfo` of a declaration; the elaborator calls it in `structuralRecursion` for the declaration \
    it defines. The only read on the compiler's path is `recArgPos`, through the \
    `@[export lean_get_structural_rec_arg_pos]` implementation of `Meta.getStructuralRecArgPos?` \
    (`getStructuralRecArgPosImp?`), by smart unfolding in `whnf` (src/Lean/Meta/WHNF.lean:899). `attrsEnc` encodes the \
    `recArgPos` of each own declaration (`getStructuralRecArgPosOfEnv?`).")
]

/-- How a write to a table is handled when it happens outside the compiler or outside the declaring module.
`ownDeclDigest`: the table's entry for the module's own declaration is read by `attrsEnc` or `entriesEnc` and so
is in that declaration's digest, whoever wrote it (an attribute only
read while lowering the declaration itself reaches importers through the digested entries that lowering
produces); importers resolve the entries of an imported name through its defining module, so an entry written
for another module's name is dropped by the writer or never read. `moduleDigest`: a value of the module itself,
in every digest of the module. `tableDigest`: a cross-module table whose exported entries are in the module's
cross-module table digest. `specKeys`: the specialization cache; the module records the keys it looked up and
exports the keys it created, and Lake compares the providers of every looked-up key in the closure.
`uncovered`: none of these. -/
inductive Mechanism where
  | ownDeclDigest | moduleDigest | tableDigest | specKeys
  | uncovered
deriving BEq

/-- Reasons shared by the writers that go through one library function. -/
def tagAttrReason : String :=
  "`registerTagAttribute`'s handler rejects declarations of imported modules (src/Lean/Attributes.lean:210-211), \
  as does `setTag` (:225-226); the tag is in `attrsEnc` (src/Lean/Util/ModuleUsage/Compiled.lean)."
def parametricAttrReason : String :=
  "`registerParametricAttribute`'s handler rejects declarations of imported modules (src/Lean/Attributes.lean:295-296), \
  as does `setParam` (:329-330); the value is in `attrsEnc` (src/Lean/Util/ModuleUsage/Compiled.lean)."
def tagDeclReason : String :=
  "`TagDeclarationExtension.tag` asserts the declaration is not imported (src/Lean/EnvExtension.lean:120); a failed \
  assertion panics and returns the unchanged environment (the `Inhabited` instance at :119), so the write is dropped, \
  and `isTagged` of an imported name reads only its own module's entries; the tag is in `attrsEnc`."
def mapDeclReason : String :=
  "`MapDeclarationExtension.insert` panics on imported declarations and on a second write and returns the unchanged \
  environment (src/Lean/EnvExtension.lean:177-179,185-188); `find?` of an imported name reads only its own module's entries."

/-- Writers per table: `table → [(function that writes it, mechanism, reason)]`: every function in `src/` that
calls `addEntry`, `modifyState`, `setState`, `insert`, `tag`, `setTag`, `setParam`,
`setValue` or `add` on the table, and the public wrappers of those. Functions that only forward to another row's
function are listed when they are public API. Attribute handlers have no constant of their own: they are named by
the registration function that creates them, or by the function they call. The low-level
`PersistentEnvExtension.addEntry`/`setState`/`modifyState` (src/Lean/Environment.lean) write any
table and are not repeated per table: a write through them is covered because the digest code reads the table, not
the writer, which holds for every table classified `R1`, `R1R5` or `R5` (they must be listed in
`ModuleUsage.digestedOwnTables` / `digestedCrossTables`, checked in the `#eval` below). Every table of a class that
needs writers (see `needsWriters`) must have a row. -/
def writers : List (Name × List (Name × Mechanism × String)) := [
  (`Lean.Compiler.LCNF.monoTypeExt, [
    (`Lean.Compiler.LCNF.setOtherDeclMonoType, .ownDeclDigest,
      "Called only by `compileInductives` (src/Lean/Compiler/LCNF/ToImpureType.lean); any entry of an own name is in `entriesEnc`, whoever wrote it."),
    (`Lean.Compiler.LCNF.getOtherDeclMonoType, .ownDeclDigest,
      "Caches a non-inductive name's mono type on a miss with a direct `modifyState` (src/Lean/Compiler/LCNF/MonoTypes.lean); the state is exported for the module's own declarations, where `entriesEnc` reads it.")]),
  (`Lean.Meta.instanceExtension, [
    (`Lean.Meta.addInstance, .tableDigest,
      "No imported-declaration check (src/Lean/Meta/Instances.lean:284-305): an entry for another module's declaration is in the cross-module table digest, one for its own is in `attrsEnc`."),
    (`Lean.Meta.registerInstance, .tableDigest, "Sets instance reducibility, then `addInstance` (src/Lean/Meta/Instances.lean:329-331).")]),
  (`Lean.Meta.matcherLikeExt, [
    (`Lean.Meta.markMatcherLike, .ownDeclDigest,
      "Public (src/Lean/Meta/Match/MatcherInfo.lean:192-193); the elaborator calls it in `mkCasesOnSameCtorHet` (src/Lean/Meta/Constructions/CasesOnSameCtor.lean:105). The tag of an own declaration is in `attrsEnc` (`Meta.isMatcherLikeCore`)."),
    (`Lean.TagDeclarationExtension.tag, .ownDeclDigest, tagDeclReason)]),
  (`Lean.noncomputableExt, [
    (`Lean.addNoncomputable, .ownDeclDigest, tagDeclReason),
    (`Lean.TagDeclarationExtension.tag, .ownDeclDigest, tagDeclReason)]),
  (`reducibilityExtra, [
    (`Lean.setReducibilityStatus, .tableDigest,
      "Public, no validation (src/Lean/ReducibilityAttrs.lean:266-267): a global status for an imported name goes to this table (:98), exported and in the cross-module table digest; so do `setReducibleAttribute` (:270-271) and `setIrreducibleAttribute` (:297-298)."),
    (`Lean.setReducibilityStatusCore, .tableDigest,
      "Routes imported names, and scoped and local statuses, to this table (src/Lean/ReducibilityAttrs.lean:93-104); local ones are never exported."),
    (`Lean.addAttr, .tableDigest,
      "The five reducibility attributes (src/Lean/ReducibilityAttrs.lean:186-259); `validate` rejects a global status on an imported name unless `allowUnsafeReducibility` is set (:146-147).")]),
  (`Lean.Compiler.LCNF.baseExt, [
    (`Lean.Compiler.LCNF.saveBaseDeclCore, .ownDeclDigest,
      "Writes the entry (src/Lean/Compiler/LCNF/PhaseExt.lean:170-171); a base declaration of an own name is in `entriesEnc`, whoever wrote it. An entry for another module's name is not read by importers, which resolve a name's declaration through its defining module."),
    (`Lean.Compiler.LCNF.Decl.saveBase, .ownDeclDigest,
      "Saves a declaration under its name (src/Lean/Compiler/LCNF/PhaseExt.lean:180-181); called by passes."),
    (`Lean.Compiler.LCNF.Decl.save, .ownDeclDigest, "Dispatches on the phase to the three `save*` functions (src/Lean/Compiler/LCNF/PhaseExt.lean:189-196).")]),
  (`Lean.builtinInitAttr, [
    (`Lean.setBuiltinInitAttr, .ownDeclDigest,
      "`setParam` on the attribute, which rejects imported declarations (src/Lean/Attributes.lean:329-330) (src/Lean/Compiler/InitAttr.lean:146-147)."),
    (`Lean.declareBuiltin, .ownDeclDigest,
      "Adds a fresh auxiliary declaration and sets the attribute on that own name (src/Lean/Compiler/InitAttr.lean:149-157)."),
    (`Lean.registerInitAttrUnsafe, .ownDeclDigest, parametricAttrReason)]),
  (`Lean.Compiler.LCNF.specExtension, [
    (`Lean.Compiler.LCNF.saveSpecEntries, .ownDeclDigest,
      "Called by `Specialize.main` (src/Lean/Compiler/LCNF/Specialize.lean); a spec entry of an own name is in `entriesEnc`, whoever wrote it."),
    (`Lean.Compiler.LCNF.Specialize.loop, .ownDeclDigest,
      "Writes `alreadySpecialized` entries in the same pass (src/Lean/Compiler/LCNF/Specialize.lean).")]),
  (`Lean.Compiler.inlineAttrs, [
    (`Lean.Compiler.setInlineAttribute, .ownDeclDigest,
      "`setValue`, which rejects imported declarations (src/Lean/Attributes.lean:403-404) (src/Lean/Compiler/InlineAttrs.lean:80-81)."),
    (`Lean.Meta.setInlineAttribute, .ownDeclDigest, "Wrapper of `Compiler.setInlineAttribute` (src/Lean/Meta/Basic.lean:2348-2352)."),
    (`Lean.registerEnumAttributes, .ownDeclDigest,
      "The five inline attributes' handler rejects imported declarations (src/Lean/Attributes.lean:381-382); the value is in `attrsEnc`.")]),
  (`Lean.neverExtractAttr, [
    (`Lean.TagAttribute.setTag, .ownDeclDigest, tagAttrReason),
    (`Lean.registerTagAttribute, .ownDeclDigest, tagAttrReason)]),
  (`Lean.auxRecExt, [
    (`Lean.markAuxRecursor, .ownDeclDigest,
      "Public (src/Lean/AuxRecursor.lean:29-30); called in src/Lean/Meta/Constructions/BRecOn.lean:110,285, CasesOn.lean:80, CasesOnSameCtor.lean:106, CtorElim.lean:157,205, RecOn.lean:57. The tag of an own declaration is in `attrsEnc` (`auxRecExt.isTagged`)."),
    (`Lean.TagDeclarationExtension.tag, .ownDeclDigest, tagDeclReason)]),
  (`Lean.projectionFnInfoExt, [
    (`Lean.addProjectionFnInfo, .ownDeclDigest,
      "Public (src/Lean/ProjFns.lean:33-34); the elaborator calls it in `mkProjections` (src/Lean/Meta/Structure.lean:117). The entry of an own declaration is in `attrsEnc` (`getProjectionFnInfo?`)."),
    (`Lean.MapDeclarationExtension.insert, .ownDeclDigest, mapDeclReason)]),
  (`Lean.Compiler.specializeAttr, [
    (`Lean.ParametricAttribute.setParam, .ownDeclDigest, parametricAttrReason),
    (`Lean.registerParametricAttribute, .ownDeclDigest, parametricAttrReason)]),
  (`Lean.modPkgExt, [
    (`Lean.Environment.setModulePackage, .moduleDigest,
      "Called by the header processing (src/Lean/Elab/Import.lean:166); the package is in every node digest of the module (`ModuleUsage.ownNodes`, src/Lean/Util/ModuleUsage.lean).")]),
  (`Lean.Compiler.LCNF.impureTrivialStructureInfoExt, [
    (`Lean.Compiler.LCNF.setHasTrivialImpureStructure?, .ownDeclDigest,
      "Sole caller `compileInductives` (src/Lean/Compiler/LCNF/ToImpureType.lean); any entry of an own inductive is in `entriesEnc`, whoever wrote it."),
    (`Lean.Compiler.LCNF.Irrelevant.setHasTrivialStructure?, .ownDeclDigest,
      "The generic writer it forwards to (src/Lean/Compiler/LCNF/Irrelevant.lean:75-79).")]),
  (`Lean.Compiler.weakSpecializeAttr, [
    (`Lean.TagAttribute.setTag, .ownDeclDigest, tagAttrReason),
    (`Lean.registerTagAttribute, .ownDeclDigest, tagAttrReason)]),
  (`Lean.Compiler.LCNF.UnreachableBranches.functionSummariesExt, [
    (`Lean.Compiler.LCNF.UnreachableBranches.addFunctionSummary, .ownDeclDigest,
      "Public (src/Lean/Compiler/LCNF/ElimDeadBranches.lean:304-305); a summary of an own name is in `entriesEnc`, whoever wrote it."),
    (`Lean.Compiler.LCNF.Decl.elimDeadBranches, .ownDeclDigest,
      "The pass's own write (src/Lean/Compiler/LCNF/ElimDeadBranches.lean:671-673).")]),
  (`Lean.exportAttr, [
    (`Lean.ParametricAttribute.setParam, .ownDeclDigest, parametricAttrReason),
    (`Lean.registerParametricAttribute, .ownDeclDigest, parametricAttrReason)]),
  (`Lean.IR.declMapExt, [
    (`Lean.IR.addDecl, .ownDeclDigest,
      "Public (src/Lean/Compiler/IR/CompilerM.lean:197-198); an IR declaration of an own name is in `entriesEnc`, whoever added it. A declaration added for another module's name lists it among the module's compiled names (`extraConstNames`), which its provides digest covers; `getModuleIdxFor?` records each name an importer's compile resolves (`noteResolved`), and Lake rebuilds it when the provider set changes there (cases `irdup_first`, `cs_nested`)."),
    (`Lean.IR.addDecls, .ownDeclDigest, "Called by `IR.compile` (src/Lean/Compiler/IR.lean:35), which `PassManager.run` calls."),
    (`Lean.IR.ToIR.addDecl, .ownDeclDigest,
      "Adds the dummy declaration of an extern (src/Lean/Compiler/IR/ToIR.lean:54-55,202); covered like `IR.addDecl`.")]),
  (`Lean.Compiler.LCNF.impureTypeExt, [
    (`Lean.Compiler.LCNF.setImpureType, .ownDeclDigest,
      "Sole caller `compileInductives` (src/Lean/Compiler/LCNF/ToImpureType.lean); any entry of an own inductive is in `entriesEnc`, whoever wrote it.")]),
  (`Lean.classExtension, [
    (`Lean.addClass, .tableDigest,
      "No imported-declaration check (src/Lean/Class.lean:167-178): an entry for another module's class is in the cross-module table digest, one for its own is in `attrsEnc` (`getOutParamPositions?`). The `class` and `univ_out_params` attributes (:184-222) call or repeat it.")]),
  (`Lean.Compiler.LCNF.passManagerExt, [
    (`Lean.Compiler.LCNF.addPass, .tableDigest,
      "Public, any declaration (src/Lean/Compiler/LCNF/Passes.lean:180-185); the `cpass` attribute (:190-199) calls it. The entry is exported and the module's cross-module table digest holds the installer's name with its digest. State written without an entry (`modifyState`) is not exported, so it changes only the writing module's own compile, whose results are in its compiled entries.")]),
  (`Lean.Compiler.LCNF.ctorLayoutExt, [
    (`Lean.Compiler.LCNF.setCtorLayout, .ownDeclDigest,
      "Sole caller `compileInductives` (src/Lean/Compiler/LCNF/ToImpureType.lean); any entry of an own constructor is in `entriesEnc`, whoever wrote it.")]),
  (`Lean.metaExt, [
    (`Lean.markMeta, .ownDeclDigest,
      "Called by the elaborator next to the declaration it adds (e.g. src/Lean/Elab/MutualDef.lean:1080,1215); `isMarkedMeta` is in `attrsEnc`. " ++ tagDeclReason),
    (`Lean.TagDeclarationExtension.tag, .ownDeclDigest, tagDeclReason)]),
  (`Lean.regularInitAttr, [
    (`Lean.registerInitAttrUnsafe, .ownDeclDigest, parametricAttrReason),
    (`Lean.ParametricAttribute.setParam, .ownDeclDigest, parametricAttrReason)]),
  (`Lean.Compiler.LCNF.trivialStructureInfoExt, [
    (`Lean.Compiler.LCNF.setHasTrivialStructure?, .ownDeclDigest,
      "Sole caller `compileInductives` (src/Lean/Compiler/LCNF/ToImpureType.lean); any entry of an own inductive is in `entriesEnc`, whoever wrote it."),
    (`Lean.Compiler.LCNF.Irrelevant.setHasTrivialStructure?, .ownDeclDigest,
      "The generic writer it forwards to (src/Lean/Compiler/LCNF/Irrelevant.lean:75-79).")]),
  (`Lean.Compiler.LCNF.Simp.ConstantFold.folderExt, [
    (`Lean.Compiler.LCNF.Simp.ConstantFold.registerFolder, .tableDigest,
      "Public, any declaration (src/Lean/Compiler/LCNF/Simp/ConstantFold.lean:837-839): the entry is exported and the module's cross-module table digest holds it with the folder's digest. State written without an entry (`modifyState`) is not exported, so it changes only the writing module's own compile, whose results are in its compiled entries.")]),
  (`Lean.Compiler.LCNF.monoExt, [
    (`Lean.Compiler.LCNF.saveMonoDeclCore, .ownDeclDigest, "As `saveBaseDeclCore` (src/Lean/Compiler/LCNF/PhaseExt.lean:173-174)."),
    (`Lean.Compiler.LCNF.Decl.saveMono, .ownDeclDigest, "As `Decl.saveBase` (src/Lean/Compiler/LCNF/PhaseExt.lean:183-184)."),
    (`Lean.Compiler.LCNF.Decl.save, .ownDeclDigest, "Dispatches on the phase to the three `save*` functions (src/Lean/Compiler/LCNF/PhaseExt.lean:189-196).")]),
  (`Lean.sparseCasesOnExt, [
    (`Lean.markSparseCasesOn, .ownDeclDigest,
      "Public (src/Lean/AuxRecursor.lean:57-58); called in src/Lean/Meta/Constructions/CtorElim.lean:206 and SparseCasesOn.lean:149. The tag of an own declaration is in `attrsEnc` (`isSparseCasesOn`)."),
    (`Lean.TagDeclarationExtension.tag, .ownDeclDigest, tagDeclReason)]),
  (`Lean.Compiler.LCNF.Specialize.specCacheExt, [
    (`Lean.Compiler.LCNF.Specialize.cacheSpec, .specKeys,
      "The only writer (`cacheSpec`, src/Lean/Compiler/LCNF/Specialize.lean), public; the specializer calls it. A module's own entries are exported as `specKeys` (`ModuleUsage.ownSpecKeys`), and `findSpecCache?` records every key the compile looks up (`recordSpecLookup`), so Lake compares the providers of each looked-up key in the closure (`UsageSidecar.specProvidersUnchanged`).")]),
  (`Lean.noConfusionExt, [
    (`Lean.markNoConfusion, .ownDeclDigest,
      "Call sites: src/Lean/Meta/Constructions/NoConfusion.lean:258,353,429, each right after the `addDecl` of the constant it describes; both shapes of an own declaration's entry are in `attrsEnc`."),
    (`Lean.MapDeclarationExtension.insert, .ownDeclDigest, mapDeclReason)]),
  (`Lean.privateConstKindsExt, [
    (`Lean.recordOriginalConstKind, .ownDeclDigest,
      "Public (src/Lean/AddDecl.lean); the elaborator calls it in src/Lean/Elab/MutualDef.lean:1271 for the theorem it just added. The kind of an own declaration is in `attrsEnc` (`getOriginalConstKind?`)."),
    (`Lean.addDeclCore, .ownDeclDigest,
      "Writes the kind of the `Declaration` it is adding, only when the exported constant differs and no entry exists (src/Lean/AddDecl.lean); the entry is in `attrsEnc` (`getOriginalConstKind?`).")]),
  (`Lean.Compiler.implementedByAttr, [
    (`Lean.Compiler.setImplementedBy, .ownDeclDigest, parametricAttrReason),
    (`Lean.setImplementedBy, .ownDeclDigest, "Monadic wrapper of `Compiler.setImplementedBy` (src/Lean/Compiler/ImplementedByAttr.lean:75-79)."),
    (`Lean.registerParametricAttribute, .ownDeclDigest, parametricAttrReason)]),
  (`Lean.externAttr, [
    (`Lean.ParametricAttribute.setParam, .ownDeclDigest, parametricAttrReason),
    (`Lean.registerParametricAttribute, .ownDeclDigest, parametricAttrReason)]),
  (`reducibilityCore, [
    (`Lean.setReducibilityStatusCore, .ownDeclDigest,
      "Writes this table only when the name is not from an imported module (src/Lean/ReducibilityAttrs.lean:95-101); the entry is in `attrsEnc`."),
    (`Lean.setReducibilityStatus, .ownDeclDigest,
      "Public, no validation: an own name goes here, an imported name to `reducibilityExtra` (src/Lean/ReducibilityAttrs.lean:266-267)."),
    (`Lean.addAttr, .ownDeclDigest, "The five reducibility attributes (src/Lean/ReducibilityAttrs.lean:186-259).")]),
  (`Lean.Compiler.CSimp.ext, [
    (`Lean.Compiler.CSimp.add, .tableDigest,
      "No imported-declaration check (`CSimp.add`, src/Lean/Compiler/CSimpAttr.lean); the `csimp` attribute registered there calls it. Every entry is in the cross-module table digest."),
    (`Lean.ScopedEnvExtension.add, .tableDigest, "Generic scoped-extension writer (src/Lean/ScopedEnvExtension.lean:275-277).")]),
  (`Lean.Compiler.nospecializeAttr, [
    (`Lean.TagAttribute.setTag, .ownDeclDigest, tagAttrReason),
    (`Lean.registerTagAttribute, .ownDeclDigest, tagAttrReason)]),
  (`Lean.Compiler.LCNF.impureSigExt, [
    (`Lean.Compiler.LCNF.saveImpureDeclCore, .ownDeclDigest,
      "As `saveBaseDeclCore` (src/Lean/Compiler/LCNF/PhaseExt.lean:176-178). The standalone `leanir` tool also adds the signatures of externs (src/LeanIR.lean:120); it re-adds what this module's own run already exported and writes no usage file."),
    (`Lean.Compiler.LCNF.Decl.saveImpure, .ownDeclDigest, "As `Decl.saveBase` (src/Lean/Compiler/LCNF/PhaseExt.lean:186-187)."),
    (`Lean.Compiler.LCNF.Decl.save, .ownDeclDigest, "Dispatches on the phase to the three `save*` functions (src/Lean/Compiler/LCNF/PhaseExt.lean:189-196).")]),
  (`Lean.Compiler.LCNF.taggedReturnAttr, [
    (`Lean.TagAttribute.setTag, .ownDeclDigest,
      "The attribute is read only while lowering the tagged declaration itself (src/Lean/Compiler/LCNF/ToImpure.lean:347), so it changes only that declaration's impure signature and IR, which `entriesEnc` encodes. `setTag` rejects declarations of imported modules (src/Lean/Attributes.lean:225-226)."),
    (`Lean.registerTagAttribute, .ownDeclDigest,
      "As `setTag`: the attribute handler rejects imported declarations (src/Lean/Attributes.lean:210-211), and the attribute's only effect is on the declaration's own digested entries.")]),
  (`Lean.matchPatternAttr, [
    (`Lean.TagAttribute.setTag, .ownDeclDigest, tagAttrReason),
    (`Lean.registerTagAttribute, .ownDeclDigest, tagAttrReason)]),
  (`Lean.Meta.unificationHintExtension, [
    (`Lean.Meta.addUnificationHint, .tableDigest,
      "No imported-declaration check (`addUnificationHint`, src/Lean/Meta/UnificationHint.lean); the `unification_hint` attribute registered there calls it. Every entry is in the cross-module table digest.")]),
  (`Lean.auxParentProjInfoExt, [
    (`Lean.addAuxParentProjectionInfo, .ownDeclDigest,
      "Public (src/Lean/ProjFns.lean:77-78); the elaborator calls it in `mkCoercionToCopiedParent` (src/Lean/Elab/Structure.lean:1440) for the parent projection it just added. The entry of an own declaration is in `attrsEnc` (`getAuxParentProjectionInfo?`)."),
    (`Lean.MapDeclarationExtension.insert, .ownDeclDigest, mapDeclReason)]),
  (`Lean.Elab.Structural.eqnInfoExt, [
    (`Lean.Elab.Structural.registerEqnsInfo, .ownDeclDigest,
      "Public (src/Lean/Elab/PreDefinition/Structural/Eqns.lean); the elaborator calls it in `structuralRecursion` (src/Lean/Elab/PreDefinition/Structural/Main.lean:209). The `recArgPos` of an own declaration is in `attrsEnc` (`getStructuralRecArgPosOfEnv?`)."),
    (`Lean.MapDeclarationExtension.insert, .ownDeclDigest, mapDeclReason)]),
  (`Lean.Meta.Match.Extension.extension, [
    (`Lean.Meta.Match.addMatcherInfo, .ownDeclDigest,
      "Call sites: src/Lean/Meta/Match/Match.lean:1126 and src/Lean/Meta/Constructions/CasesOnSameCtor.lean:225, each right after the `addDecl` of the matcher it describes; the entry is in `attrsEnc`."),
    (`Lean.Meta.Match.Extension.addMatcherInfo, .tableDigest,
      "Public, raw `addEntry` with no own-module check (src/Lean/Meta/Match/MatcherInfo.lean:138-140): an entry a module writes for an imported matcher is exported, `SMap.find?` prefers local writes (src/Lean/Data/SMap.lean:60-62), so it is in the cross-module table digest, in import order.")]),
  (`Lean.declMetaExt, [
    (`Lean.setDeclMeta, .tableDigest,
      "Public, no ownership check (src/Lean/Compiler/MetaAttr.lean): an entry for an own declaration is in `attrsEnc` (`isDeclMeta`), one for another module's declaration is in the cross-module table digest."),
    (`Lean.IR.inferMeta, .ownDeclDigest,
      "Marks the `meta` closure of the module's own declarations inside `IR.compile` (src/Lean/Compiler/IR/Meta.lean:42-49, src/Lean/Compiler/IR.lean:36)."),
    (`Lean.IR.setClosureMeta, .ownDeclDigest,
      "Only for references `findLocalDecl` finds, i.e. the module's own IR (src/Lean/Compiler/IR/Meta.lean:32-40).")]),
  (`Lean.structureExt, [
    (`Lean.registerStructure, .ownDeclDigest,
      "Called only by the `structure` elaborator for the structure it declares (src/Lean/Elab/Structure.lean:1303). It has no imported-module check, only a panic if the local state already has the name (src/Lean/Structure.lean:115-116), but the extension's state holds only this module's entries (:91) and `getStructureInfo?` answers an imported name from its own module's entries (:134-137), so an entry written for an imported name is never read; the entry for an own structure is in `attrsEnc`."),
    (`Lean.setStructureParents, .ownDeclDigest,
      "Sole caller src/Lean/Elab/Structure.lean:1558; throws unless the structure is in this module's state (src/Lean/Structure.lean:128-131).")])
]

/-- Coverage of a process-global value the compile reads (a reached constant with an initializer that is not a
registered persistent environment extension). -/
inductive GlobalClass where
  /-- Holds code the compile calls; installing other code is detected (pointer identity with the built-in value at
  compile time, or privacy), and then the module's usage data depends on every import. -/
  | hook
  /-- Usage-recording state: private, only switched on, added to or read. -/
  | recording
  /-- A non-persistent environment extension: its state starts from a constant and only the current module's own
  elaboration and compile write it, so no import reaches it. -/
  | moduleLocal
  /-- Read only to format messages and traces, never to generate code. -/
  | messagesOnly
  | uncovered

/-- `global → (class, reason)`, keyed by the name without the private-name prefix. -/
def globals : List (Name × GlobalClass × String) := [
  (`Lean.compileDeclsRef, .hook,
    "Public `IO.Ref` holding the implementation `compileDecls` calls (src/Lean/CoreM.lean); an imported `initialize` can wrap it. `runCompileDecls` compares it by pointer with the value the compiler installed (`setBuiltinCompileDecls`, set once from the compiler's `builtin_initialize` in src/Lean/Compiler/LCNF/Main.lean) at every call, from `compileDecls` and `resumeCompilation`, and calls `recordCompilerCode` on any other value (cases `hk_fail`, `hk_opt`)."),
  (`Lean.builtinCompileDeclsRef, .hook,
    "Private; the compiler's own `compileDecls` implementation, set once by `setBuiltinCompileDecls`, which throws on a second call, and read by `runCompileDecls` to compare `compileDeclsRef` with."),
  (`Lean.reservedNamePredicatesExt, .hook,
    "Predicates `Environment.find?` calls (`isReservedName`, src/Lean/ResolveName.lean). An environment starts with the array `reservedNamePredicatesRef` holds (the initial state of `reservedNamePredicatesExt`); `runCompileDecls` compares the state with that array by pointer at every compile, so a predicate the module adds to its own environment records compiler code (case `rp_own`), as does one an import registers after the environment exists (it changes the ref, not the environment: over-recorded, never missed). A plugin's predicates are registered before the environment exists, so `registerReservedNamePredicate` records compiler code when a plugin's initializers register one (`pluginLoading`, set by `loadPlugin`)."),
  (`Lean.reservedNamePredicatesRef, .hook,
    "The predicates registered so far (`registerReservedNamePredicate`, initialization only), the initial state of `reservedNamePredicatesExt`; `runCompileDecls` reads it to compare the environment's predicates with. An import's initializers run after the environment's extension states exist (`finalizeImport`), so a predicate an import registers is not in the environment and makes the comparison fail (compiler code recorded)."),
  (`Lean.ppExt, .messagesOnly,
    "Pretty-printing functions, called to format messages (src/Lean/Util/PPExt.lean:66-67,84-127); their state is `ppFnsRef` when the environment is created."),
  (`Lean.internalExceptionsRef, .messagesOnly,
    "Names of internal exception ids (src/Lean/InternalExceptionId.lean:22,31-34), read to print an exception."),
  (`Lean.inheritedTraceOptions, .messagesOnly,
    "Trace classes whose option is inherited by subclasses (src/Lean/Util/Trace.lean:77), read only to decide which traces to collect."),
  (`Lean.manualRoot, .messagesOnly,
    "The documentation URL root (src/Lean/DocString/Links.lean:35), read to build links in messages."),
  (`Lean.usedByChecksRef, .recording, "Private (src/Lean/Util/UsedByChecks.lean)."),
  (`Lean.usageRecordingRef, .recording, "Private (src/Lean/Util/UsedByChecks.lean)."),
  (`Lean.specLookupsRef, .recording, "Private (src/Lean/Util/UsedByChecks.lean)."),
  (`Lean.compilerCodeRef, .recording, "Private (src/Lean/Util/UsedByChecks.lean); only ever set to `true`."),
  (`Lean.compileHintsRef, .recording, "Private (src/Lean/Util/UsedByChecks.lean); only ever added to."),
  (`Lean.extraModUsesByChecksRef, .recording, "Private (src/Lean/ExtraModUses.lean)."),
  (`Lean.Compiler.LCNF.baseTransparentDeclsExt, .moduleLocal,
    "`mkOrderedDeclSetExt` (src/Lean/Compiler/LCNF/PhaseExt.lean:26): non-persistent, initially empty."),
  (`Lean.Compiler.LCNF.monoTransparentDeclsExt, .moduleLocal,
    "`mkOrderedDeclSetExt` (src/Lean/Compiler/LCNF/PhaseExt.lean): non-persistent, initially empty."),
  (`Lean.Compiler.LCNF.impureTransparentDeclsExt, .moduleLocal,
    "`mkOrderedDeclSetExt` (src/Lean/Compiler/LCNF/PhaseExt.lean): non-persistent, initially empty."),
  (`Lean.Compiler.LCNF.declOrderExt, .moduleLocal,
    "`mkOrderedDeclSetExt` (src/Lean/Compiler/LCNF/PhaseExt.lean:220): non-persistent, initially empty."),
  (`Lean.Compiler.LCNF.impureExt, .moduleLocal,
    "`registerEnvExtension (mkInitial := pure {})` (src/Lean/Compiler/LCNF/PhaseExt.lean:109-110)."),
  (`Lean.closedTermCacheExt, .moduleLocal,
    "`registerEnvExtension (pure {})` (src/Lean/Compiler/ClosedTermCache.lean:22-23)."),
  (`Lean.Compiler.LCNF.publicDeclsExt, .moduleLocal,
    "`mkOrderedDeclSetExt` (src/Lean/Compiler/LCNF/PublicDeclsExt.lean:32): non-persistent, initially empty."),
  (`Lean.Compiler.LCNF.simpleGroundDeclExt, .moduleLocal,
    "`registerEnvExtension (pure {})` (src/Lean/Compiler/LCNF/SimpleGroundExpr.lean:89-90)."),
  (`Lean.Compiler.LCNF.auxDeclCacheExt, .moduleLocal,
    "`CacheExtension.register` (src/Lean/Compiler/LCNF/AuxDeclCache.lean:21): a non-persistent environment extension (src/Lean/Compiler/LCNF/CompilerM.lean:552)."),
  (`Lean.Compiler.LCNF.baseTypeExt, .moduleLocal,
    "`CacheExtension.register` (src/Lean/Compiler/LCNF/BaseTypes.lean:20): a non-persistent environment extension (src/Lean/Compiler/LCNF/CompilerM.lean:552).")]

/-- What a `Meta` function the compiler calls (`Lean.Compiler.*` calling into `Lean.Meta.*`) reads. -/
inductive MetaClass where
  /-- Reduces or infers types: reads the definitions it unfolds (used names, digested), their reducibility
  (`attrsEnc`, `tableDigest`), projection and structure data (`attrsEnc`), and through `isDefEq` can reach
  unification hints and instance resolution, which a compile records (`recordHintsIfCompiling`,
  `recordIfCompiling`). -/
  | reduces
  /-- Reads one declaration's attribute data by name (matcher info, instance membership, inductive kind), which
  `attrsEnc` or the declaration's digest covers. -/
  | declData
  /-- Builds terms or local contexts, or throws, without reading environment data. -/
  | builds
  /-- Formats messages and traces only. -/
  | messagesOnly
  | uncovered

/-- `Meta` function the compiler calls directly → (class, reason). -/
def metaEntries : List (Name × MetaClass × String) := [
  (``Lean.Meta.whnf, .reduces, "toLCNFType.whnfEta, visitNoConfusion (src/Lean/Compiler/LCNF/Types.lean, ToLCNF.lean)."),
  (``Lean.Meta.whnfD, .reduces, "impureIrrelevantType, isPropFormerType."),
  (``Lean.Meta.inferType, .reduces, "Throughout ToLCNF and Irrelevant."),
  (``Lean.Meta.isProp, .reduces, "Irrelevance checks."),
  (``Lean.Meta.isProof, .reduces, "countProofOverApp."),
  (``Lean.Meta.isTypeFormer, .reduces, "toLCNFType.visitApp."),
  (``Lean.Meta.isTypeFormerType, .reduces, "Irrelevance checks."),
  (``Lean.Meta.forallTelescopeReducing, .reduces, "setCtorLayout, getRelevantCtorFields?."),
  (``Lean.Meta.etaExpand, .reduces, "toDecl: infers the value's type."),
  (``Lean.Meta.mkProjection, .reduces, "visitProj: reads structure info and infers types."),
  (``Lean.Meta.isConstructorApp?, .reduces, "visitNoConfusion: reduces to constructor applications."),
  (``Lean.Meta.transform, .reduces, "Specialize.mkKey: runs the compiler's own pre/post functions over the key."),
  (``Lean.Meta.isInstance, .declData, "inlineCandidate?: instance membership by name; the instance entries are in `tableDigest`."),
  (``Lean.Meta.getMatcherInfo?, .declData, "inlineMatcher: matcher info of an own declaration, in `attrsEnc`."),
  (``Lean.Meta.isMatcher, .declData, "shouldGenerateCode: matcher info."),
  (``Lean.Meta.isMatcherLike, .declData, "Matcher info."),
  (``Lean.Meta.Match.MatcherInfo.arity, .declData, "A field of matcher info already read."),
  (``Lean.Meta.Match.MatcherInfo.altNumParams, .declData, "A field of matcher info already read."),
  (``Lean.Meta.Match.MatcherInfo.getFirstAltPos, .declData, "A field of matcher info already read."),
  (``Lean.Meta.isInductivePredicateVal, .declData, "The inductive's kernel data, in its digest."),
  (``Lean.Meta.lambdaTelescope, .builds, "Opens binders without reducing."),
  (``Lean.Meta.forallTelescope, .builds, "Opens binders without reducing."),
  (``Lean.Meta.forallBoundedTelescope, .builds, "Opens binders without reducing."),
  (``Lean.Meta.withLocalDecl, .builds, "Extends the local context."),
  (``Lean.Meta.withLetDecl, .builds, "Extends the local context."),
  (``Lean.Meta.withTransparency, .builds, "Sets the transparency of the queries it wraps."),
  (``Lean.Meta.mkLambdaFVars, .builds, "Abstracts local variables."),
  (``Lean.Meta.mkForallFVars, .builds, "Abstracts local variables."),
  (``Lean.Meta.mkLetFVars, .builds, "Abstracts local variables."),
  (``Lean.Meta.MetaM.run', .builds, "Runs a `MetaM` computation."),
  (``Lean.Meta.throwFunctionExpected, .builds, "Throws."),
  (``Lean.Meta.ppExpr, .messagesOnly, "LCNF pretty-printing for traces.")]

/-- What a name the compiler builds from another name (appending a literal component to a computed name) is. -/
inductive DerivedClass where
  /-- A constant the compiler looks up by the derived name when it compiles a use of the base: in
  `ModuleUsage.derivedSuffixes`, so it is a reference of a base of its module, a use of every module that uses or
  defines the base (`derivedReads`), and listed in the `tableDigest` of a module that defines it for another
  module's base. -/
  | derived
  /-- The name of a declaration the compile creates; it folds into its owner, and the module lists it among its
  compiled names, so an importer that resolves it records where it resolved (`noteResolved` in `getModuleIdxFor?`). -/
  | compilerOnly
  /-- A name placed in the compiled code, so a compiled mention of the module that compiles it. -/
  | codeName
  /-- Matched against a name's own last component; no other name is read. -/
  | shapeTest
  /-- Not the name of a declaration: local variables and universe levels, trace classes, macro scopes, error and
  type names. -/
  | notDeclaration
  | uncovered
deriving BEq

/-- `kind suffix` → (class, reason), where `kind` is how the reached code builds the name: `mkStr` (`Name.mkStr x
"s"`, also with a string constant), `append`/`prepend` (`x ++ lit` / `lit ++ x`), `appendIndexAfter`. -/
def derivedNames : List (String × DerivedClass × String) := [
  ("mkStr _sunfold", .derived,
    "`Meta.mkSmartUnfoldingNameFor`: `unfoldDefinition?` unfolds `X` through `X._sunfold`'s value, or a bare `X` not at all when it exists (src/Lean/Meta/WHNF.lean, `.app` and `.const` cases). Cases `vd_sunfold`, `vd_sunfold_bn`, `vd_sunfold_new`, `vd_sunfold_bare`."),
  ("mkStr _unsafe_rec", .derived,
    "`Compiler.mkUnsafeRecName`: `getDeclInfo?` compiles `X._unsafe_rec`'s value as `X`'s code, `declIsNotUnsafe` reads its existence (src/Lean/Compiler/LCNF/ToDecl.lean), `checkComputable` its `noncomputable` mark for every use of `X` (ToLCNF.lean). `isUnsafeRecName?` strips it, and `toDecl` reads the base's attributes: a prefix in `ModuleUsage.internalPrefixes`. Cases `dn_unsafe_rec`, `dn_noncomp`."),
  ("mkStr casesOn", .derived,
    "`mkCasesOnName`: `Code.toMono` rewrites a `cases` on `T` when `T.casesOn` has an `implemented_by` (src/Lean/Compiler/LCNF/ToMono.lean). No case: every `cases` the compiler reaches comes from a term that mentions `T.casesOn` (a `casesOn` application, a matcher, `noConfusion`), whose digest already covers the attribute; a projection compiles to `proj`, which `toMono` does not rewrite."),
  ("append _impl", .codeName,
    "`Code.toMono` names `T._impl` and `ctor._impl` (computed fields) as the `cases` type and alternatives of the code it produces: compiled mentions."),
  ("mkStr _boxed", .compilerOnly,
    "`mkBoxedName` names the boxed declaration `addBoxedVersions` creates; `isBoxedName`, `isDeclMeta` and `isDeclPublic` strip it to read the module's own state, and the interpreter looks it up in the base's module only (`findInterpDeclBoxed`)."),
  ("append _redArg", .compilerOnly, "`Decl.reduceArity` names the reduced-arity declaration it creates."),
  ("append _at_", .compilerOnly, "`Specialize.mkSpecDecl` names the specialization it creates."),
  ("append spec", .compilerOnly, "`Specialize.mkSpecDecl` names the specialization it creates."),
  ("appendIndexAfter <computed>", .compilerOnly,
    "`LambdaLifting.mkAuxDeclName` (`_lam_N`, `_elam_N`, a fresh name: an existing one is skipped) and `mkSpecDecl` (`spec_N`). A module that gains a kernel constant or a compiled name of the same name changes its provides digest, so an importer that resolved the name is rebuilt if the name's winner or kinds change."),
  ("appendIndexAfter _boxed_const", .compilerOnly, "`ExplicitBoxing.mkCast` names the auxiliary declaration it creates."),
  ("appendIndexAfter _closed", .compilerOnly, "`ExtractClosed` names the closed term it extracts."),
  ("append spill", .codeName,
    "`spillCtorInfo` names a spill object's constructor info in IR after the constructor, a compiled mention that `State.ownerOf` strips to the constructor."),
  ("mkStr toBitVec", .codeName, "`casesUIntToMono` refers to `UIntN.toBitVec` of a builtin `UIntN`: a compiled mention of a toolchain constant."),
  ("mkStr _override", .shapeTest, "`inlineCandidate?` matches a name ending in `_override` (computed fields); no derived name is read."),
  ("mkStr boxed", .notDeclaration, "`mkBoxedVersion`'s local variable name."),
  ("mkStr overap", .notDeclaration, "`mkOverApplication`'s local variable name."),
  ("appendIndexAfter u", .notDeclaration, "`normLevel`'s universe parameter names."),
  ("appendIndexAfter x", .notDeclaration, "`abstractExprMVars`' binder names."),
  ("append Compiler", .notDeclaration, "`checkpoint`'s trace class names."),
  ("prepend Compiler", .notDeclaration, "`checkpoint`'s trace class names."),
  ("append trace", .notDeclaration, "`checkTraceOption`'s option names."),
  ("prepend trace", .notDeclaration, "`checkTraceOption`'s option names."),
  ("mkStr _@", .notDeclaration, "Macro scopes (`addMacroScope`, `MacroScopesView.review`)."),
  ("mkStr _hyg", .notDeclaration, "Macro scopes (`addMacroScope`, `MacroScopesView.review`)."),
  ("mkStr _namedError", .notDeclaration, "`kindOfErrorName`'s message kind names."),
  ("mkStr _sorry", .notDeclaration, "`SorryLabelView.decode?` matches a sorry label's own components."),
  ("mkStr Lean", .notDeclaration, "Type and profiler names (`TypeName` instances, `realizeValue`, `setAllDiagRanges`)."),
  ("mkStr Meta", .notDeclaration, "Type and profiler names (`TypeName` instances, `realizeValue`, `setAllDiagRanges`)."),
  ("mkStr AsyncConsts", .notDeclaration, "A `TypeName` instance's type name."),
  ("mkStr FunInfoEnvCacheKey", .notDeclaration, "A `TypeName` instance's type name."),
  ("mkStr RealizeValueResult", .notDeclaration, "A `TypeName` instance's type name."),
  ("mkStr realizeAndReport", .notDeclaration, "A profiler name in `realizeValue`."),
  ("mkStr realizeValue", .notDeclaration, "A profiler name in `realizeValue`."),
  ("mkStr setAllDiagRanges", .notDeclaration, "A profiler name in `setAllDiagRanges`.")]

/-- The closed name literal `e` builds, if any. -/
partial def litName? (e : Expr) : Option Name :=
  match e.getAppFn, e.getAppArgs with
  | .const ``Name.anonymous _, #[] => some .anonymous
  | .const n _, args =>
    let strs := args.filterMap fun a => match a with | .lit (.strVal s) => some s | _ => none
    if [``Name.mkStr1, ``Name.mkStr2, ``Name.mkStr3, ``Name.mkStr4, ``Name.mkStr5, ``Name.mkStr6, ``Name.mkStr7,
        ``Name.mkStr8].contains n then
      if strs.size == args.size then some (strs.foldl Name.mkStr .anonymous) else none
    else if (n == ``Name.mkStr || n == ``Name.str) && args.size == 2 then do
      let p ← litName? args[0]!
      let .lit (.strVal s) := args[1]! | none
      some (.str p s)
    else if n == ``Name.mkSimple && args.size == 1 then
      match args[0]! with | .lit (.strVal s) => some (.str .anonymous s) | _ => none
    else none
  | _, _ => none

/-- The `derivedNames` keys of the names `v` builds by appending a literal component, or a string constant's, to a
computed name. A suffix that is neither (a computed string) is not reported, except after `appendIndexAfter`. -/
def derivedKeys (env : Environment) (v : Expr) : Array String := Id.run do
  let mut out := #[]
  let mut stack := #[v]
  let mut visited : Std.HashSet UInt64 := {}
  while !stack.isEmpty do
    let e := stack.back!
    stack := stack.pop
    if visited.contains e.hash then continue
    visited := visited.insert e.hash
    let args := e.getAppArgs
    if let .const n _ := e.getAppFn then
      if (n == ``Name.mkStr || n == ``Name.str) && args.size == 2 && (litName? args[0]!).isNone then
        match args[1]! with
        | .lit (.strVal s) => out := out.push s!"mkStr {s}"
        | .const sc _ =>
          if let some (.defnInfo { value := .lit (.strVal s), .. }) := env.find? sc then out := out.push s!"mkStr {s}"
        | _ => pure ()
      if (n == ``Name.append || n == ``Name.appendCore || n == ``HAppend.hAppend || n == ``Append.append) &&
          args.size ≥ 2 then
        match litName? args[args.size - 2]!, litName? args[args.size - 1]! with
        | none, some l => if !l.isAnonymous then out := out.push s!"append {l}"
        | some l, none => if !l.isAnonymous then out := out.push s!"prepend {l}"
        | _, _ => pure ()
      if (n == ``Name.appendIndexAfter || n == ``Name.appendAfter) && args.size ≥ 2 then
        out := out.push s!"appendIndexAfter {(litName? args[0]!).elim "<computed>" toString}"
    match e with
    | .app f a => stack := stack.push f |>.push a
    | .lam _ d b _ | .forallE _ d b _ => stack := stack.push d |>.push b
    | .letE _ t v b _ => stack := stack.push t |>.push v |>.push b
    | .mdata _ b | .proj _ _ b => stack := stack.push b
    | _ => pure ()
  return out

/-- Reached functions that take a name's prefix (`Name.getPrefix`) → (whether the prefix is read as a declaration,
reason). A read prefix must be covered by `ModuleUsage.internalPrefixes`. -/
def prefixReaders : List (Name × Bool × String) := [
  (`Lean.hasNeverExtractAttribute.visit, true,
    "Reads the `never_extract` tag of each prefix while the name is internal (src/Lean/Compiler/NeverExtractAttr.lean): exactly `ModuleUsage.internalPrefixes`, which a module that uses or defines the name uses (`derivedReads`). Case `dn_never_extract`."),
  (`Lean.Compiler.LCNF.ToLCNF.toLCNF.visitNoConfusion, false,
    "`typeName := declName.getPrefix` is bound and never read (src/Lean/Compiler/LCNF/ToLCNF.lean)."),
  (`Lean.Compiler.LCNF.ToLCNF.toLCNF.visitProjFn, false,
    "Compares the constructor's prefix with the hard-coded runtime builtin types (`isRuntimeBuiltinType`)."),
  (`Lean.Compiler.LCNF.ToLCNF.bindCases.go, false, "Compares a local binder name's prefix with `_alt`."),
  (`Lean.Compiler.LCNF.mayReuse, false, "Compares two constructors' prefixes; no declaration is read.")]

#eval show CoreM Unit from do
  if (← IO.getEnv "MODULE_USAGE_READ_SITES_ONLY") == some "1" then return
  let env ← getEnv
  -- Roots: `compileDecls`, which every compile goes through, the LCNF/IR code-generation entry points, plus the
  -- Lean functions behind the bodiless `extern "C" lean_*` declarations of `src/library/ir_interpreter.cpp`
  -- (implemented in Lean via `@[export lean_*]`); two are `private`, whose real name is computed the way
  -- `Lean.mkPrivateName` does: `_private.<module>.0 ++ <decl>`.
  let roots := [
    ``Lean.compileDecls, ``Lean.Compiler.LCNF.main, ``Lean.IR.compile, ``Lean.Compiler.LCNF.emitC,
    ``Lean.Compiler.LCNF.builtinPassManager, ``Lean.Compiler.LCNF.Simp.ConstantFold.builtinFolders,
    ``Float.ofNat, ``Float32.ofNat, ``Lean.getSymbolStem, ``Lean.mkMangledBoxedName,
    ``Lean.getRegularInitFnNameFor?, ``Lean.getExportNameFor?, ``Lean.IR.getSorryDep,
    Lean.mkPrivateNameCore `Lean.Compiler.IR.CompilerM `Lean.IR.findInterpDecl,
    Lean.mkPrivateNameCore `Lean.Compiler.IR.CompilerM `Lean.IR.findInterpDeclBoxed,
    Lean.mkPrivateNameCore `Lean.Compiler.IR.Format `Lean.IR.formatFnBodyHead']
  let exts ← persistentEnvExtensionsRef.get
  let aliasMap : NameMap Name := aliases.foldl (fun m (a, c) => m.insert a c) {}
  let holderOf (n : Name) : Name := (aliasMap.find? n).getD n
  -- Symbol name -> declaration carrying `@[export sym]`, so a forward-declared `@[extern "sym"]`
  -- constant reaches its implementation.
  let exporters : Std.HashMap Name Name := env.constants.fold (init := {}) fun m n _ =>
    match getExportNameFor? env n with
    | some sym => m.insert sym n
    | none => m
  -- BFS from `roots` over used constants, `@[implemented_by]` targets, `_unsafe_rec` definitions
  -- and extern-to-export edges.
  let mut parent : Std.HashMap Name Name := {}
  let mut queue : Array Name := #[]
  for r in roots do
    parent := parent.insert r .anonymous
    queue := queue.push r
  let mut i := 0
  while h : i < queue.size do
    let c := queue[i]
    i := i + 1
    let some ci := env.find? c | continue
    let mut next : NameSet := ci.getUsedConstantsAsSet
    if let some t := Compiler.getImplementedBy? env c then next := next.insert t
    let ur := Compiler.mkUnsafeRecName c
    if env.contains ur then next := next.insert ur
    if let some data := getExternAttrData? env c then
      for entry in data.entries do
        match entry with
        | .standard _ sym =>
          if let some y := exporters.get? (Name.mkSimple sym) then next := next.insert y
        | _ => pure ()
    for n in next do
      unless parent.contains n do
        parent := parent.insert n c
        queue := queue.push n
  let reachedDecls : NameSet := queue.foldl (fun s n => s.insert n) {}
  let reachedExts : NameSet := exts.foldl (fun s e =>
    if reachedDecls.contains (holderOf e.name) then s.insert e.name else s) {}
  let registered : NameSet := exts.foldl (fun s e => s.insert e.name) {}
  let classMap : NameMap (UsageClass × String) :=
    classification.foldl (fun m (n, c, r) => m.insert n (c, r)) {}
  let mut errors : Array String := #[]
  for (n, _, _) in classification do
    unless registered.contains n do
      errors := errors.push s!"classification table names `{n}`, which is not a registered persistent environment extension"
  for n in reachedExts do
    match classMap.find? n with
    | none => errors := errors.push s!"reachable extension `{n}` is missing from the classification table"
    | some (.notRead, reason) => errors := errors.push s!"reachable extension `{n}` is classified `notRead`: {reason}"
    | some (.uncovered, reason) => errors := errors.push s!"reachable extension `{n}` is `uncovered`: {reason}"
    | some _ => pure ()
  for e in exts do
    unless env.contains (holderOf e.name) do
      errors := errors.push s!"registered extension `{e.name}` has no holder constant: `{holderOf e.name}` is not in the environment (add an entry to `aliases`)"
  -- The classification is compared with the hand-written digest lists: `R1`/`R1R5` tables must be in
  -- `digestedOwnTables`, `R5`/`R1R5` tables in `digestedCrossTables`, and both lists may name only registered extensions.
  for n in ModuleUsage.digestedOwnTables ++ ModuleUsage.digestedCrossTables do
    unless registered.contains n do
      errors := errors.push s!"the digest code lists `{n}`, which is not a registered persistent environment extension"
  for (n, cls, _) in classification do
    if (cls == .R1 || cls == .R1R5) && !ModuleUsage.digestedOwnTables.contains n then
      errors := errors.push s!"`{n}` is classified {cls} but `ModuleUsage.digestedOwnTables` does not list it"
    if (cls == .R5 || cls == .R1R5) && !ModuleUsage.digestedCrossTables.contains n then
      errors := errors.push s!"`{n}` is classified {cls} but `ModuleUsage.digestedCrossTables` does not list it"
  -- Writers: every reachable table whose entries a later compile can read needs writer rows naming existing
  -- functions, none `uncovered`, with mechanisms matching the table's class. `writers` is keyed by the name
  -- without the private-name prefix.
  let userName (n : Name) : Name := (privateToUserName? n).getD n
  let classByUser : NameMap (UsageClass × String) :=
    classification.foldl (fun m (n, c, r) => m.insert (userName n) (c, r)) {}
  let userNames : NameSet := env.constants.fold (init := {}) fun s n _ =>
    match privateToUserName? n with
    | some u => s.insert u
    | none => s
  let needsWriters (cls : UsageClass) : Bool :=
    cls matches .R1 | .R1R5 | .R5 | .specCache | .viaOwnEntries
  for n in reachedExts do
    if let some (cls, _) := classMap.find? n then
      if needsWriters cls && !(writers.any (fun (t, ws) => t == userName n && !ws.isEmpty)) then
        errors := errors.push s!"reachable table `{n}` ({cls}) has no writer rows in `writers`"
  for (n, ws) in writers do
    match classByUser.find? n with
    | some (cls, _) =>
      unless needsWriters cls do
        errors := errors.push s!"`writers` names `{n}`, which is classified {cls}, so it needs no writer rows"
      if (writers.filter (·.1 == n)).length > 1 then
        errors := errors.push s!"`writers` has more than one row for `{n}`"
      for (w, mech, _) in ws do
        unless env.contains w || userNames.contains w do
          errors := errors.push s!"writer `{w}` of `{n}` is not a constant of the environment"
        if mech == .uncovered then
          errors := errors.push s!"writer `{w}` of `{n}` is `uncovered`"
      if (cls == .R5 || cls == .R1R5) && !(ws.any fun (_, m, _) => m == .tableDigest) then
        errors := errors.push s!"`{n}` is classified {cls} but no writer is covered by `tableDigest`"
      if cls == .specCache && !(ws.all fun (_, m, _) => m == .specKeys) then
        errors := errors.push s!"`{n}` is classified specCache but a writer is not covered by `specKeys`"
    | none => errors := errors.push s!"`writers` names `{n}`, which the classification table does not"
  -- Process globals: every reached constant with an initializer that is not a persistent extension's holder,
  -- an option declaration or an internal exception id needs a `globals` row, none `uncovered`.
  let holders : NameSet := exts.foldl (fun s e => s.insert (holderOf e.name)) {}
  let globalMap : NameMap (GlobalClass × String) := globals.foldl (fun m (n, c, r) => m.insert n (c, r)) {}
  let mut reachedGlobals : NameSet := {}
  for c in queue do
    unless (getInitFnNameFor? env c).isSome && !holders.contains c do continue
    let some ci := env.find? c | continue
    let head := ci.type.getAppFn.constName?
    if head == some ``Lean.Option || head == some ``Lean.InternalExceptionId then continue
    reachedGlobals := reachedGlobals.insert (userName c)
    match globalMap.find? (userName c) with
    | none => errors := errors.push s!"reachable global `{c}` is missing from the `globals` table"
    | some (.uncovered, reason) => errors := errors.push s!"reachable global `{c}` is `uncovered`: {reason}"
    | some _ => pure ()
  for (n, _, _) in globals do
    unless reachedGlobals.contains n do
      errors := errors.push s!"`globals` names `{n}`, which is not a global the compile reaches"
  -- `Meta` functions the compiler calls directly: every reached `Lean.Meta` definition that a reached
  -- `Lean.Compiler` constant mentions, other than instances, projections and `MetaM` itself, needs a row.
  let metaMap : NameMap (MetaClass × String) := metaEntries.foldl (fun m (n, c, r) => m.insert n (c, r)) {}
  let mut reachedMeta : NameSet := {}
  for c in queue do
    unless (`Lean.Compiler).isPrefixOf (userName c) do continue
    let some ci := env.find? c | continue
    for d in ci.getUsedConstantsAsSet do
      unless (`Lean.Meta).isPrefixOf (userName d) && d != ``Lean.Meta.MetaM do continue
      let some di := env.find? d | continue
      unless di matches .defnInfo _ | .opaqueInfo _ do continue
      if (← Meta.isInstance d) || (env.getProjectionFnInfo? d).isSome then continue
      reachedMeta := reachedMeta.insert (userName d)
  for d in reachedMeta do
    match metaMap.find? d with
    | none => errors := errors.push s!"`Meta` function `{d}`, which the compiler calls, is missing from `metaEntries`"
    | some (.uncovered, reason) => errors := errors.push s!"`Meta` function `{d}` is `uncovered`: {reason}"
    | some _ => pure ()
  for (n, _, _) in metaEntries do
    unless reachedMeta.contains n do
      errors := errors.push s!"`metaEntries` names `{n}`, which the compiler does not call"
  -- Derived names: every name the reached code builds by appending a literal component to a computed name needs a
  -- `derivedNames` row, none `uncovered`, and the `derived` rows are exactly `ModuleUsage.derivedSuffixes`; every
  -- reached function taking a name's prefix needs a `prefixReaders` row.
  let mut scanned : Std.HashMap String (Array Name) := {}
  let mut prefixUsers : NameSet := {}
  for c in queue do
    let some ci := env.find? c | continue
    let some v := ci.value? (allowOpaque := true) | continue
    for k in derivedKeys env v do
      scanned := scanned.alter k fun o => some ((o.getD #[]).push c)
    if v.getUsedConstants.contains ``Name.getPrefix then
      prefixUsers := prefixUsers.insert ((userName c).eraseSuffix? `_unsafe_rec |>.getD (userName c))
  let derivedMap : Std.HashMap String (DerivedClass × String) :=
    derivedNames.foldl (fun m (k, c, r) => m.insert k (c, r)) {}
  for (k, cs) in scanned do
    match derivedMap[k]? with
    | none => errors := errors.push s!"`{cs[0]!}` builds a derived name `{k}`, which is missing from `derivedNames`"
    | some (.uncovered, reason) => errors := errors.push s!"derived name `{k}` is `uncovered`: {reason}"
    | some _ => pure ()
  for (k, cls, _) in derivedNames do
    unless scanned.contains k do
      errors := errors.push s!"`derivedNames` lists `{k}`, which no reached code builds"
    match k.dropPrefix? "mkStr " with
    | some s =>
      if (cls == .derived) != ModuleUsage.derivedSuffixes.contains s.toString then
        errors := errors.push s!"`derivedNames` and `ModuleUsage.derivedSuffixes` disagree on `{k}`"
    | none =>
      if cls == .derived then
        errors := errors.push s!"`{k}` is classified derived, which only a `mkStr` suffix in `ModuleUsage.derivedSuffixes` can be"
  for c in prefixUsers do
    unless prefixReaders.any (·.1 == c) do
      errors := errors.push s!"`{c}` takes a name's prefix (`Name.getPrefix`) and is missing from `prefixReaders`"
  for (n, _, _) in prefixReaders do
    unless prefixUsers.contains n do
      errors := errors.push s!"`prefixReaders` names `{n}`, which is not a reached function taking a prefix"
  unless errors.isEmpty do
    throwError "moduleUsageCensus found {errors.size} issue(s) (of {registered.size} registered, {reachedExts.size} reachable extensions):\n{"\n".intercalate errors.toList}"

/-!
LINUX-2693: unlike the compiler-only census above, this census classifies every persistent
extension after importing Lean and Lake. The expected table is independent of registration flags.
It is shared with moduleUsageReadSites.lean by running this file, so there is one inventory.
Names are the registered names, with only the private-name prefix removed.
Recording stays active through user exporters and deferred-value forcing. Audited output probes use
raw accessors, and the final snapshot follows own digests and module serialization.
-/
namespace ModuleUsageReadInventory

inductive ReadClass where
  | crossWhole | digested | coveredOtherwise | declKeyed | scoped | module | localOnly | usageInternal
  deriving BEq, Repr

def userName (n : Name) : Name := (privateToUserName? n).getD n

/-- Explicit inventory from LINUX-2693/ext-inventory-md, checked against registration, not inferred
from registration. A new extension must acquire an intentional row here. -/
def extensionGroups : List (ReadClass × String × List Name) := [
  (.crossWhole, "tableDigestM includes every entry, including entries about own declarations", [
    `Lean.Compiler.CSimp.ext, `reducibilityExtra, `Lean.Compiler.LCNF.passManagerExt,
    `Lean.Compiler.LCNF.Simp.ConstantFold.folderExt, `Lean.Meta.unificationHintExtension]),
  (.digested, "own declaration digest; public module/state reads still need K5/K6", [
    `Lean.Compiler.implementedByAttr, `Lean.externAttr, `Lean.noncomputableExt, `Lean.exportAttr,
    `Lean.regularInitAttr, `Lean.builtinInitAttr, `Lean.Compiler.inlineAttrs, `Lean.neverExtractAttr,
    `Lean.matchPatternAttr, `reducibilityCore, `Lean.Meta.instanceExtension, `Lean.Compiler.specializeAttr,
    `Lean.classExtension, `Lean.Compiler.nospecializeAttr, `Lean.Compiler.weakSpecializeAttr,
    `Lean.metaExt, `Lean.declMetaExt, `Lean.structureExt, `Lean.Meta.Match.Extension.extension,
    `Lean.noConfusionExt, `Lean.Meta.matcherLikeExt, `Lean.auxRecExt, `Lean.sparseCasesOnExt,
    `Lean.projectionFnInfoExt, `Lean.auxParentProjInfoExt, `Lean.Elab.Structural.eqnInfoExt,
    `Lean.privateConstKindsExt, `Lean.Compiler.LCNF.baseExt, `Lean.Compiler.LCNF.monoExt,
    `Lean.Compiler.LCNF.impureSigExt, `Lean.IR.declMapExt, `Lean.Compiler.LCNF.specExtension,
    `Lean.Compiler.LCNF.UnreachableBranches.functionSummariesExt,
    `Lean.Compiler.LCNF.trivialStructureInfoExt, `Lean.Compiler.LCNF.impureTrivialStructureInfoExt,
    `Lean.Compiler.LCNF.impureTypeExt, `Lean.Compiler.LCNF.monoTypeExt, `Lean.Compiler.LCNF.ctorLayoutExt,
    `Lean.modPkgExt, `Lean.exportedAxiomsExt]),
  (.coveredOtherwise, "specialization lookups are recorded per expression key", [
    `Lean.Compiler.LCNF.Specialize.specCacheExt]),
  (.usageInternal, "usage sidecar and olean digest storage, not a module's semantic input", [
    `Lean.ModuleUsage.ext, `Lean.ModuleUsage.providesExt, `Lean.ModuleUsage.tableExt,
    `Lean.ModuleUsage.extDigestsExt]),
  (.declKeyed, "generic declaration-keyed registration: extDecls and extMods, including absent reads", [
    `Lean.declRangeExt, `Lean.docStringExt, `Lean.inheritDocStringExt, `Lean.versoDocStringExt,
    `Lean.Elab.PartialFixpoint.eqnInfoExt, `Lean.Elab.WF.eqnInfoExt, `envLinterSnapshotExt,
    `Lean.Meta.congrKindsExt, `Lean.Meta.eqnOptionsExt, `Lean.Meta.sparseCasesOnInfoExt,
    `Lean.Meta.funIndInfoExt, `Lean.Server.userRpcProcedures,
    `Lean.protectedExt, `Lean.Meta.completionBlackListExt, `recExt,
    `Lean.backwardDefeqAttr, `Lean.defeqAttr, `Lean.IR.UnboxResult.unboxAttr,
    `Lean.Compiler.LCNF.taggedReturnAttr, `Lean.Elab.Term.elabWithoutExpectedTypeAttr, `Lean.Elab.Term.elabAsElim,
    `Lean.Elab.ComputedFields.computedFieldAttr, `Lean.Elab.incrementalAttr,
    `Lean.Elab.Tactic.noFallbackAttr, `Lean.Elab.Tactic.Do.SpecAttr.specInvariantAttr,
    `Lean.LibrarySuggestions.librarySuggestionsAttr, `Lean.Meta.coeDeclAttr,
    `Lean.ppUsingAnonymousConstructorAttr, `Lean.ppNoDotAttr, `Lean.Linter.deprecatedAttr,
    `Lean.Meta.methodSpecsAttr, `Lean.Meta.recursorAttribute]),
  (.scoped, "scoped registration: extMods and per-namespace extScopes", [
    `Lean.Elab.Command.commandElabAttribute, `Lean.Elab.Command.inductiveElabAttr,
    `Lean.Elab.macroAttribute, `Lean.Elab.Do.doElemElabAttribute,
    `Lean.Elab.Do.controlInfoElemAttribute, `Lean.Elab.Term.Quotation.precheckAttribute,
    `Lean.Elab.Tactic.tacticElabAttribute, `Lean.Elab.Tactic.Try.tryTacticElabAttribute,
    `Lean.Elab.Tactic.Grind.grindTacElabAttribute, `Lean.Elab.Tactic.Grind.symDSimprocElabAttribute,
    `Lean.Elab.Tactic.Grind.symSimprocElabAttribute, `Lean.Elab.Tactic.Grind.symDischargerElabAttribute,
    `Lean.Elab.Term.termElabAttribute, `Lean.PrettyPrinter.formatterAttribute,
    `Lean.PrettyPrinter.parenthesizerAttribute, `Lean.PrettyPrinter.categoryParenthesizerAttribute,
    `Lean.PrettyPrinter.Delaborator.delabAttribute, `Lean.PrettyPrinter.Delaborator.appUnexpanderAttribute,
    `Lean.Doc.codeSuggestionExt, `Lean.Doc.codeBlockSuggestionExt, `Lean.Doc.docRoleExt,
    `Lean.Doc.docCodeBlockExt, `Lean.Doc.docDirectiveExt, `Lean.Doc.docCommandExt,
    `Lean.Meta.Monotonicity.monotoneExt, `Lean.Elab.Tactic.Try.trySuggestionExtension,
    `specMap, `internalSpecMap, `Lean.Elab.Tactic.VCGen.frameProcExt,
    `Lean.Meta.coeExt, `symDSimpVariantExtension, `symSimpVariantExtension,
    `Lean.Meta.customEliminatorExt, `Lean.Meta.Ext.extExtension, `cbvEvalExt, `cbvSimprocExt,
    `cbvOpaqueExt, `Lean.Meta.Grind.symbolPrioExt, `Lean.Meta.Grind.grindExt, `Lean.Meta.Grind.liaExt,
    `Lean.Meta.Rfl.reflExt, `Lean.Meta.Symm.symmExt, `Lean.Meta.Grind.homoSourceTypesExt,
    `Lean.Meta.Grind.homoPredExt, `Lean.Meta.congrExtension, `Lean.Meta.simpExtension,
    `Lean.Meta.sevalSimpExtension, `Lean.Elab.WF.wfPreprocessSimpExtension,
    `Lean.bool_to_prop, `Std.Internal.treeTacExt, `Lean.Elab.Tactic.Do.SpecAttr.mvcgenSimpExt,
    `Lean.Elab.Tactic.Omega.bitvec_to_nat, `Lean.Meta.methodSpecsSimpExtension,
    `Lean.Meta.NormCast.pushCastExt, `Lean.Meta.NormCast.normCastExt.up,
    `Lean.Meta.NormCast.normCastExt.down, `Lean.Meta.NormCast.normCastExt.squash,
    `Lean.Meta.Tactic.BVDecide.metaIntToBitVecExt, `Lean.Meta.Grind.normExt,
    `Lean.Meta.Simp.simprocExtension, `Lean.Meta.Simp.simprocSEvalExtension,
    `Lean.Parser.parserExtension, `Lean.Widget.panelWidgetsExt, `Lean.Meta.Sym.Simp.symSimpExtension,
    `Lean.Meta.Tactic.BVDecide.bvNormalizeExt, `Lean.Meta.Tactic.BVDecide.symIntToBitVecExt,
    `Lean.Meta.Grind.homoExt]),
  (.module, "custom/module registration retains imported data: extMods and public state/module records", [
    `Lean.attributeExtension, `Lean.namespacesExt,
    `Lean.Doc.docInlineMdExt, `Lean.Doc.docBlockMdExt, `Lean.Linter.linterSetsExt,
    `Lean.Linter.MissingDocs.missingDocsExt, `Lean.Linter.unusedVariablesIgnoreFnsExt,
    `Lean.CodeAction.holeCodeActionExt, `Lean.CodeAction.cmdCodeActionExt,
    `Lean.errorExplanationExt, `Lean.indirectModUseExt, `Lean.Elab.Command.assertExistsExt,
    `Lean.Elab.deprecatedArgExt, `Lean.Elab.deprecatedSyntaxExt, `Lean.Doc.DeferredCheck.handlerExt,
    `Lean.Elab.Tactic.Grind.grindAnnotatedExt, `Lean.Elab.Tactic.Grind.skipExt,
    `Lean.Elab.Tactic.Grind.skipSuffixExt, `Lean.Elab.Tactic.Grind.muteExt,
    `Lean.LibrarySuggestions.moduleDenyListExt, `Lean.LibrarySuggestions.nameDenyListExt,
    `Lean.LibrarySuggestions.typePrefixDenyListExt, `Lean.LibrarySuggestions.librarySuggestionsExt,
    `Lean.LibrarySuggestions.SineQuaNon.triggerDenyListExt, `Lean.Linter.CodeQuality.packageCheckExt,
    `Lean.aliasExtension, `Lean.Linter.EnvLinter.envLinterExt, `Lean.Meta.defaultInstanceExtension,
    `Lean.PrettyPrinter.mkCombinatorFormatterAttribute, `Lean.PrettyPrinter.mkCombinatorParenthesizerAttribute,
    `Lean.Server.codeActionProviderExt, `Lean.Widget.moduleRegistry]),
  (.localOnly, "non-declaration-keyed state drops imports; importedEntries and K5 still need extMods", [
    `Lean.Compiler.LCNF.postponedCompileDeclsExt, `Lean.extraModUses,
    `Lean.Doc.deferredCheckExt, `Lean.Linter.lintLogExt, `Lean.Linter.codeQualityLogExt,
    `Lean.Meta.Tactic.Cbv.cbvSimprocDeclExt, `Lean.Meta.Simp.simprocDeclExt,
    `Lean.Parser.Tactic.Doc.tacticAlternativeExt, `Lean.Parser.Tactic.Doc.knownTacticTagExt,
    `Lean.Parser.Tactic.Doc.tacticTagExt, `Lean.Parser.Tactic.Doc.tacticDocExtExt,
    `Lean.Parser.Tactic.Doc.tacticNameExt, `Lean.Parser.Term.Doc.recommendedSpellingByNameExt,
    `Lean.Parser.Term.Doc.recommendedSpellingExt, `Lean.identifierSuggestForAttr.existingToIncorrect,
    `Lean.identifierSuggestForAttr.incorrectToExisting, `Lean.deprecatedModuleExt,
    `Lean.isExtraRevModUseExt, `Lean.moduleDocExt, `Lean.versoModuleDocExt]),
  (.declKeyed, "OrderedTagAttribute: declaration keys, local state, and separately readable importedEntries", [
    `Lake.packageAttr, `Lake.packageDepAttr, `Lake.postUpdateAttr, `Lake.scriptAttr,
    `Lake.defaultScriptAttr, `Lake.leanLibAttr, `Lake.leanExeAttr, `Lake.externLibAttr,
    `Lake.inputFileAttr, `Lake.inputDirAttr, `Lake.targetAttr, `Lake.defaultTargetAttr,
    `Lake.testDriverAttr, `Lake.lintDriverAttr, `Lake.moduleFacetAttr, `Lake.packageFacetAttr,
    `Lake.libraryFacetAttr])]

def extensionTable : List (Name × ReadClass × String) :=
  extensionGroups.flatMap fun (cls, why, ns) => ns.map fun n => (n, cls, why)

def crossWhole : List Name := [
  `Lean.Compiler.CSimp.ext, `reducibilityExtra, `Lean.Compiler.LCNF.passManagerExt,
  `Lean.Compiler.LCNF.Simp.ConstantFold.folderExt, `Lean.Meta.unificationHintExtension]

def filteredCross : List Name := [
  `Lean.Meta.instanceExtension, `Lean.classExtension, `Lean.Meta.Match.Extension.extension, `Lean.declMetaExt]

/-- Helper registrations used by the digested tables. Custom by-name tables intentionally are not
in this list: their precise readers record K1 themselves. -/
def digestedDeclKeyed : List Name := [
  `Lean.Compiler.implementedByAttr, `Lean.externAttr, `Lean.noncomputableExt, `Lean.exportAttr,
  `Lean.regularInitAttr, `Lean.builtinInitAttr, `Lean.Compiler.inlineAttrs, `Lean.neverExtractAttr,
  `Lean.matchPatternAttr, `Lean.Compiler.specializeAttr, `Lean.Compiler.nospecializeAttr,
  `Lean.Compiler.weakSpecializeAttr, `Lean.metaExt, `Lean.noConfusionExt, `Lean.Meta.matcherLikeExt,
  `Lean.auxRecExt, `Lean.sparseCasesOnExt, `Lean.projectionFnInfoExt, `Lean.auxParentProjInfoExt,
  `Lean.Elab.Structural.eqnInfoExt, `Lean.privateConstKindsExt,
  `Lean.Compiler.LCNF.trivialStructureInfoExt, `Lean.Compiler.LCNF.impureTrivialStructureInfoExt,
  `Lean.Compiler.LCNF.impureTypeExt, `Lean.Compiler.LCNF.monoTypeExt, `Lean.Compiler.LCNF.ctorLayoutExt]

def digestedStateImports : List Name := [
  `Lean.Meta.instanceExtension, `Lean.classExtension, `Lean.Meta.Match.Extension.extension,
  `Lean.exportedAxiomsExt]

/-- Expected policy is independent of production registration. `stateImports` describes sigma,
not the full persistent wrapper, whose imported entries remain public even when sigma drops them. -/
def expectedPolicy (n : Name) (cls : ReadClass) : ImportReadPolicy := {
  declKeyed := cls == .declKeyed || digestedDeclKeyed.contains n
  «scoped» := cls == .scoped || n == `Lean.Meta.instanceExtension ||
    [`Lean.Compiler.CSimp.ext, `reducibilityExtra, `Lean.Meta.unificationHintExtension].contains n
  stateImports := cls == .module || cls == .scoped || digestedStateImports.contains n
  moduleEntries := cls != .crossWhole && cls != .coveredOtherwise && cls != .usageInternal
}

def checkExtensions : CoreM Unit := do
  let exts ← persistentEnvExtensionsRef.get
  let registered := exts.foldl (fun s e => s.insert (userName e.name)) ({} : NameSet)
  let mut errors : Array String := #[]
  let mut seen : NameSet := {}
  for (n, _, why) in extensionTable do
    if seen.contains n then errors := errors.push s!"duplicate all-import extension row: {n}"
    seen := seen.insert n
    if why.isEmpty then errors := errors.push s!"extension row has no reason: {n}"
    unless registered.contains n do errors := errors.push s!"unregistered all-import extension row: {n}"
  for e in exts do
    unless seen.contains (userName e.name) do
      errors := errors.push s!"unclassified persistent extension: {e.name}"
    if let some (_, cls, _) := extensionTable.find? (·.1 == userName e.name) then
      let expected := expectedPolicy (userName e.name) cls
      let actual := e.usagePolicy
      unless actual.declKeyed == expected.declKeyed && actual.scoped == expected.scoped &&
          actual.stateImports == expected.stateImports && actual.moduleEntries == expected.moduleEntries do
        errors := errors.push s!"wrong import-read policy for {e.name}: expected \
          declKeyed={expected.declKeyed}, scoped={expected.scoped}, \
          stateImports={expected.stateImports}, moduleEntries={expected.moduleEntries}; got \
          declKeyed={actual.declKeyed}, scoped={actual.scoped}, \
          stateImports={actual.stateImports}, moduleEntries={actual.moduleEntries}"
  let own := ModuleUsage.digestedOwnTables.map userName
  let cross := ModuleUsage.digestedCrossTables.map userName
  for (n, cls, _) in extensionTable do
    let inLists := own.contains n || cross.contains n
    if cls == .digested && !inLists && n != `Lean.exportedAxiomsExt then
      errors := errors.push s!"digested extension is absent from the digest lists: {n}"
    if cls == .crossWhole && (!cross.contains n || !crossWhole.contains n || filteredCross.contains n) then
      errors := errors.push s!"crossWhole extension is absent or filtered: {n}"
    if inLists && cls != .digested && cls != .crossWhole then
      errors := errors.push s!"digest-list extension has the wrong all-import class: {n}"
  for n in own ++ cross do
    unless registered.contains n && seen.contains n do
      errors := errors.push s!"digest-list extension is unregistered or unclassified: {n}"
  for n in crossWhole do
    unless cross.contains n do errors := errors.push s!"whole cross table disappeared: {n}"
  for n in cross do
    unless crossWhole.contains n || filteredCross.contains n do
      errors := errors.push s!"cross table needs an explicit whole/filtered decision: {n}"
  unless errors.isEmpty do
    throwError "all-import extension census found {errors.size} issue(s):\n{"\n".intercalate errors.toList}"

inductive SiteClass where
  | recorder | recordsK1 | recordsK2 | recordsK3 | recordsK4 | recordsK5 | recordsK6 | recordsK8
  | recordsSpec | usageInternal | outputCallbacks | importMachinery | noImportedData
  deriving BEq, Repr

/-- Specializations copy the function before `_at_`, not the caller after it. Strip compiler
helpers only after making that distinction. Private module prefixes are not semantic names. -/
def normalize (n : Name) : Name := Id.run do
  let parts := (userName n).components
  let copied := parts.takeWhile (· != `_at_)
  let mut out := Name.anonymous
  for part in copied do
    let helper := match part with
      | .str _ s => ["_lambda", "_lam_", "_elam_", "match_", "_match_", "_spec", "spec_",
          "_closed", "_redArg", "_boxed", "_unsafe_rec", "_default_"].any (fun (pfx : String) => s.startsWith pfx)
      | _ => false
    if helper then break
    out := Name.appendCore out part
  return out

#guard normalize `f._at_.caller.spec_0 == `f
#guard normalize `f._at_.g._at_.caller.spec_0._lambda_1 == `f
#guard normalize `f.match_1._lambda_2 == `f
#guard normalize (mkPrivateNameCore `M `N.f._spec_1) == `N.f
#guard normalize `Lean.Meta.getInstances == `Lean.Meta.getInstances

/-- Each raw boundary has a reason. This is not a prefix exemption for its callers. Both the
pre-cutover projections and renamed storage of the recording accessor pairs are covered. -/
def rawAccessors : List (Name × String) := [
  (`Lean.EnvExtension.getStateImpl, "erased extension-state array lookup"),
  (`Lean.EnvExtension.modifyStateImpl, "erased state passed to a transformer, without a getter"),
  (`Lean.EnvExtension.getStateUnsafe, "unsafe state lookup implementing the public accessor"),
  (`Lean.EnvExtension.getStateRaw, "non-recording state lookup for audited internal callers"),
  (`Lean.PersistentEnvExtension.getStateRaw, "raw persistent state before K6 recording"),
  (`Lean.SimplePersistentEnvExtension.getStateRaw, "raw simple state for precise/internal readers"),
  (`Lean.ScopedEnvExtension.getStateRaw, "raw scoped state for precise/internal readers"),
  (`Lean.PersistentEnvExtension.getModuleEntriesRaw, "raw module entries for K4/K1 readers"),
  (`Lean.PersistentEnvExtension.getModuleIREntriesRaw, "raw interpreter entries for K1 readers"),
  (`Lean.PersistentEnvExtensionState.importedEntries, "all imported extension entries"),
  (`Lean.PersistentEnvExtensionState.importedEntriesRaw, "renamed imported-entry storage"),
  (`Lean.EnvironmentHeader.moduleData, "pre-cutover imported module-data projection"),
  (`Lean.EnvironmentHeader.moduleDataRaw, "renamed imported module-data storage"),
  (`Lean.ModuleData.entries, "pre-cutover extension-entry projection"),
  (`Lean.ModuleData.entriesRaw, "renamed extension-entry storage"),
  (`Lean.ModuleData.constNames, "all imported kernel names"),
  (`Lean.ModuleData.constants, "all imported kernel values"),
  (`Lean.ModuleData.constTrie, "unrecorded lookup or fold of a module's constants"),
  (`Lean.ModuleData.extraConstNames, "all imported compiled names"),
  (`Lean.ModuleData.extraConstTrie, "unrecorded lookup of compiled-name providers"),
  (`Lean.Kernel.Environment.allImportedConsts, "pre-cutover full imported-constant view"),
  (`Lean.Kernel.Environment.allImportedConstsRaw, "renamed full imported-constant view"),
  (`Lean.ImportedConsts.root, "unrecorded imported trie storage"),
  (`Lean.ImportedConsts.findEntry?, "uncached imported value and provider lookup"),
  (`Lean.ImportedConsts.findEntryCached?, "cached imported value and provider lookup"),
  (`Lean.ImportedConsts.findConstCached?, "cached imported kernel-value lookup"),
  (`Lean.ImportedConsts.find?, "uncached imported value lookup"),
  (`Lean.ImportedConsts.findValAux, "raw recursive imported-value trie walk"),
  (`Lean.ImportedConsts.findEntryAux, "raw recursive value/provider trie walk"),
  (`Lean.ImportedConsts.findModIdxAux, "raw recursive provider trie walk"),
  (`Lean.ImportedConsts.findModIdxBelowAux, "raw bounded provider trie walk"),
  (`Lean.ImportedConsts.foldlMAux, "raw traversal of imported values"),
  (`Lean.ImportedConsts.foldlEntriesMAux, "raw traversal of imported values/providers"),
  (`Lean.Environment.const2ModIdx, "whole imported resolver map"),
  (`Lean.ExportedAxiomsState.importedModuleEntries, "axiom reader's private copy of imported entries")]

def coarseAccessors : List Name := [
  `Lean.EnvExtension.getState, `Lean.EnvExtension.getStateUnsafe, `Lean.PersistentEnvExtension.getState,
  `Lean.SimplePersistentEnvExtension.getState, `Lean.ScopedEnvExtension.getState,
  `Lean.SimpleScopedEnvExtension.getState, `Lean.PersistentEnvExtension.getModuleEntries,
  `Lean.PersistentEnvExtension.getModuleIREntries, `Lean.Meta.getGlobalInstancesIndex,
  `Lean.Meta.getErasedInstances,
  `Lean.EnvExtension.modifyStateCore, `Lean.EnvExtension.modifyState,
  `Lean.PersistentEnvExtension.addEntry, `Lean.PersistentEnvExtension.modifyState,
  `Lean.PersistentEnvExtension.setState, `Lean.PersistentEnvExtension.exportedEntries,
  `Lean.SimplePersistentEnvExtension.modifyState, `Lean.SimplePersistentEnvExtension.setState,
  `Lean.ScopedEnvExtension.modifyState]

/-- Reviewed boundaries. Existing compiler-writer rows below are also checked transitively. -/
def siteGroups : List (SiteClass × String × List Name) := [
  (.recorder, "recording primitive or audited raw half; every caller is inventoried separately", [
    `Lean.EnvExtension.getState, `Lean.EnvExtension.getStateUnsafe, `Lean.EnvExtension.getStateRaw,
    `Lean.PersistentEnvExtension.getState, `Lean.PersistentEnvExtension.getStateRaw,
    `Lean.PersistentEnvExtension.getModuleEntries, `Lean.PersistentEnvExtension.getModuleIREntries,
    `Lean.PersistentEnvExtension.getModuleEntriesRaw, `Lean.PersistentEnvExtension.getModuleIREntriesRaw,
    `Lean.PersistentEnvExtensionState.importedEntries, `Lean.EnvironmentHeader.moduleData,
    `Lean.Kernel.Environment.allImportedConsts, `Lean.ModuleData.entries,
    `Lean.TagDeclarationExtension.isTagged, `Lean.MapDeclarationExtension.find?,
    `Lean.MapDeclarationExtension.contains, `Lean.TagAttribute.hasTag,
    `Lean.ParametricAttribute.getParamFromExt?, `Lean.EnumAttributes.getValue,
    `Lean.ImportedConsts.findEntryCached?, `Lean.ImportedConsts.findEntry?,
    `Lean.ImportedConsts.findConstCached?, `Lean.ImportedConsts.find?,
    `Lean.ImportedConsts.contains, `Lean.ImportedConsts.instGetElem?,
    `Lean.ConstMap.find?, `Lean.ConstMap.find?', `Lean.ConstMap.contains,
    `Lean.Kernel.Environment.getModuleIdxFor?, `Lean.Environment.const2ModIdx,
    `Lean.ImportedConsts.foldlM, `Lean.ImportedConsts.foldlEntriesM,
    `Lean.ImportedConsts.foldl, `Lean.ImportedConsts.fold, `Lean.ImportedConsts.foldM,
    `Lean.ImportedConsts.forM, `Lean.ImportedConsts.toList, `Lean.ImportedConsts.toArray,
    `Lean.ImportedConsts.keys, `Lean.ImportedConsts.values, `Lean.ImportedConsts.size,
    `Lean.ConstMap.fold, `Lean.ConstMap.foldM, `Lean.ConstMap.forM, `Lean.ConstMap.toList,
    `Lean.ScopedEnvExtension.activateScoped]),
  (.recordsK1, "digested declaration lookup reads raw entries without K5/K6", [
    `Lean.getReducibilityStatusCore, `Lean.getStructureInfo?, `Lean.Environment.getProjectionFnInfo?,
    `Lean.Environment.getAuxParentProjectionInfo?, `Lean.isClass, `Lean.getOutParamPositions?,
    `Lean.getOutLevelParamPositions?, `Lean.Meta.isInstanceCore, `Lean.Meta.getInstancePriority?,
    `Lean.Meta.getInstanceAttrKind?, `Lean.Meta.Match.Extension.getMatcherInfo?,
    `Lean.isDeclMeta, `Lean.Compiler.LCNF.findExtEntry?, `Lean.Compiler.LCNF.getDeclCore?,
    `Lean.Compiler.LCNF.getSigCore?, `Lean.IR.findInterpDecl, `Lean.IR.findInterpDeclBoxed,
    `Lean.ExportedAxiomsState.find?, `Lean.collectAxioms, `Lean.getOriginalConstKind?,
    `Lean.Compiler.LCNF.getFunctionSummary?, `Lean.Compiler.LCNF.getSpecEntryCore?,
    `Lean.IR.findEnvDecl, `Lean.Compiler.LCNF.getBaseDecl?, `Lean.Compiler.LCNF.getMonoDecl?,
    `Lean.Compiler.LCNF.getImpureSignature?, `Lean.getExportNameFor?, `Lean.getExternAttrData?,
    `Lean.Compiler.getImplementedBy?, `Lean.Compiler.getInlineAttribute?, `Lean.Compiler.hasInlineAttrCore,
    `Lean.getBuiltinInitFnNameFor?, `Lean.getRegularInitFnNameFor?,
    `Lean.isIOUnitRegularInitFn, `Lean.isIOUnitBuiltinInitFn, `Lean.isNoncomputable,
    `Lean.hasNeverExtractAttribute, `Lean.hasNeverExtractAttribute.visit,
    `Lean.Compiler.getSpecializationArgs?, `Lean.Compiler.hasNospecializeAttribute,
    `Lean.Compiler.hasWeakSpecializeAttribute, `Lean.isMarkedMeta, `Lean.isAuxRecursor,
    `Lean.isSparseCasesOn, `Lean.isNoConfusion, `Lean.getNoConfusionInfo,
    `Lean.Environment.isProjectionFn, `Lean.Meta.isMatcherLikeCore,
    `Lean.Compiler.LCNF.findTrivialStructureInfo?, `Lean.Compiler.LCNF.findTrivialImpureStructureInfo?,
    `Lean.Compiler.LCNF.findImpureType?, `Lean.Compiler.LCNF.getOtherDeclMonoType,
    `Lean.Compiler.LCNF.getCtorLayout, `Lean.Compiler.LCNF.findCtorLayout?,
    `Lean.Elab.Structural.getUnfoldFor?, `Lean.Elab.Structural.getStructuralRecArgPosImp?,
    `Lean.Elab.Structural.getStructuralRecArgPosOfEnv?, `Lean.hasMatchPatternAttribute,
    `Lean.Compiler.LCNF.hasTrivialImpureStructure?, `Lean.Compiler.LCNF.nameToImpureType]),
  (.recordsK2, "presence/provider checks record resolution without kernel content", [
    `Lean.Environment.getModuleIdxFor?, `Lean.Environment.getKernelDeclarersIfOther?]),
  (.recordsK3, "public all-import traversal records foundAll", [
    `Lean.Environment.moduleDeclares, `Lean.Meta.LazyDiscrTree.loadImportedModule,
    `Lean.Meta.LazyDiscrTree.createImportedEnvironmentSeq, `Lean.Meta.LazyDiscrTree.createImportedDiscrTree,
    `Lean.Environment.importPath, `Lean.Elab.Command.elabShowDeprecatedModules,
    `Lean.formatDeprecatedModuleWarning]),
  (.recordsK4, "declaration-keyed OrderedTagAttribute records hits and misses", [
    `Lake.OrderedTagAttribute.hasTag]),
  (.recordsK5, "public per-module reader, even when declaration entries are otherwise digested", [
    `Lean.ModuleEnvExtension.getStateByIdx?, `Lean.Environment.getModulePackageByIdx?,
    `Lean.getIndirectModUses, `Lean.getExtraModUses, `Lean.declMetaEntries,
    `Lean.getModuleDoc?, `Lean.getVersoModuleDoc?, `Lean.isExtraRevModUse,
    `Lean.Linter.getAllLints, `Lean.Linter.getAllCodeQualityEntries,
    `Lean.Meta.Simp.getSimprocDeclKeys?, `Lean.Meta.Tactic.Cbv.getCbvSimprocDeclKeys?,
    `Lean.Doc.DeferredCheck.collect, `Lean.Parser.Tactic.Doc.alternativeOfTactic,
    `Lean.Parser.Tactic.Doc.tagInfo, `Lean.Parser.Tactic.Doc.customTacticName]),
  (.recordsK6, "whole-state/importedEntries reader records its extension", [
    `Lean.Meta.getGlobalInstancesIndex, `Lean.Meta.getErasedInstances,
    `Lean.Meta.initFn, `Lean.Parser.Tactic.Doc.aliases, `Lean.Parser.Tactic.Doc.allTags,
    `Lean.Parser.Tactic.Doc.allTagsWithInfo, `Lean.Parser.Tactic.Doc.getTacticExtensions,
    `Lean.Parser.Term.Doc.getRecommendedSpellingsForName, `Lean.Elab.Term.Doc.allRecommendedSpellings,
    `Lean.Elab.Tactic.Doc.firstTacticTokens, `Lean.Elab.Tactic.Doc.allTacticDocs,
    `Lean.getSuggestions, `Lean.getStoredSuggestions,
    `Lake.OrderedTagAttribute.getAllEntries]),
  (.recordsK6, "Environment.lean:1742-1747,1798-1834 passes stored state to f; a public callback \
      reads imports even without getState. EnvExtension callbacks receive the entire persistent \
      wrapper, so dropping sigma's imports alone does not hide importedEntries from them. \
      Persistent addEntry/modifyState pass state to addEntryFn/f (:2175-2181,2199-2203); \
      EnvExtension.lean:85-87 and ScopedEnvExtension.lean:306-312 adapt public state callbacks", [
    `Lean.EnvExtension.modifyStateCore, `Lean.EnvExtension.modifyState,
    `Lean.PersistentEnvExtension.addEntry, `Lean.PersistentEnvExtension.modifyState,
    `Lean.SimplePersistentEnvExtension.modifyState, `Lean.ScopedEnvExtension.modifyState]),
  (.recordsK6, "conservative setter policy: Environment.lean:2194-2196 replaces sigma and preserves \
      the imported-entry wrapper; PersistentEnvExtension.setState takes a value, not a user \
      state-transform callback. EnvExtension.lean:82-83 also preserves the simple extension's \
      local-entry list. Copying these wrappers does not itself inspect imported payloads", [
    `Lean.PersistentEnvExtension.setState, `Lean.SimplePersistentEnvExtension.setState]),
  (.recordsK6, "Environment.lean:2363-2368 gives the imported state to exportEntriesFn; this is \
      public metaprogramming API, not an output-writer exemption", [
    `Lean.PersistentEnvExtension.exportedEntries]),
  (.outputCallbacks, "output drivers call user exporters or force deferred payloads with recording \
      active; only their audited internal probes use raw paths", [
    `Lean.ModuleUsage.setLocalDigests, `Lean.writeModule, `Lean.computeExtEntries,
    `Lean.mkModuleData, `Lean.saveModuleData, `Lean.saveModuleDataParts]),
  (.recordsK8, "instance synthesis reads only the identified class through raw instance state", [
    `Lean.Meta.getInstances]),
  (.recordsSpec, "specialization cache lookup records its expression key", [
    `Lean.Compiler.LCNF.Specialize.findSpecCache?]),
  (.usageInternal, "audited usage/output probes use raw accessors without hiding user callbacks", [
    `Lean.recordExtraModUseFromDecl, `Lean.ModuleUsage.state, `Lean.ModuleUsage.ownIndirect,
    `Lean.ModuleUsage.importedOwnProvides, `Lean.ModuleUsage.TableEntries.ofModule,
    `Lean.ModuleUsage.TableEntries.ofExports, `Lean.ModuleUsage.importedKernel,
    `Lean.ModuleUsage.tableRecord?, `Lean.ModuleUsage.specLookups,
    `Lean.ModuleUsage.writeUsage, `Lean.ModuleUsage.attrsEnc, `Lean.ModuleUsage.entriesEnc,
    `Lean.ModuleUsage.compiledNames, `Lean.ModuleUsage.LocalCompiled.ofEnv,
    `Lean.Compiler.LCNF.Specialize.specCacheEntries, `Lean.ModuleUsage.specCacheEntries,
    `Lean.storeExportedAxioms, `Lean.storedExportedAxioms?, `Lean.ModuleUsage.ownNodes,
    `Lean.ModuleUsage.ext, `Lean.ModuleUsage.tableExt, `Lean.ModuleUsage.providesExt,
    `Lean.ModuleUsage.extDigestsExt, `Lean.Compiler.LCNF.Specialize.specCacheExt,
    `Lean.mkIRData, `Lean.ModuleData.setupTries]),
  (.importMachinery, "header import/setup runs before imported-read recording is enabled", [
    `Lean.finalizeImport, `Lean.importModulesCore, `Lean.checkImportConflicts,
    `Lean.finalizePersistentExtensions, `Lean.setImportedEntries, `Lean.setImportedIREntries,
    `Lean.ImportedModule.irData?, `Lean.ImportedModule.getData?, `Lean.ImportedModule.mainModule?,
    `Lean.Environment.forceLazyImportedViews, `Lean.Environment.dropImportedLookupCaches,
    `Lean.mkConst2ModIdx, `Lean.const2ModIdxMemo, `Lean.const2ModIdxMemoUnsafe,
    `Lean.runInitAttrsForModules, `Lean.runInitAttrForMod, `Lean.runInitAttrs,
    `Lean.getRegularInitAttrModIdxs]),
  (.noImportedData, "raw trie implementation; its outer lookup/fold records the read", [
    `Lean.ImportedConsts.findValAux, `Lean.ImportedConsts.findEntryAux,
    `Lean.ImportedConsts.findModIdxAux, `Lean.ImportedConsts.findModIdxBelowAux,
    `Lean.ImportedConsts.modIdxCore, `Lean.ImportedConsts.foldlMAux,
    `Lean.ImportedConsts.foldlEntriesMAux, `Lean.ImportedConsts.withCache,
    `Lean.ImportedConsts.modifyAt, `Lean.ImportedConsts.forceExpanded,
    `Lean.ImportedConsts.mkMerged, `Lean.ImportedConsts.mergeModuleTreesLazy]),
  (.noImportedData, "Environment.lean:1742-1747 only applies f; modifyStateCore owns the K6 boundary. \
      Import setup may also call this raw transformer before recording starts", [
    `Lean.EnvExtension.modifyStateImpl]),
  (.noImportedData, "Environment.lean:1866-1868 replaces the entire state with a supplied value; \
      its callback ignores the old state, unlike PersistentEnvExtension.setState", [
    `Lean.EnvExtension.setState]),
  (.noImportedData, "EnvExtension.lean:101,157 drops imported state at registration; tag/insert \
      (:114-126,175-190) inspect only current-module state, never importedEntries", [
    `Lean.TagDeclarationExtension.tag, `Lean.MapDeclarationExtension.insert]),
  (.noImportedData, "ScopedEnvExtension.lean:199-236 only copies/restores the scope stack or changes \
      delimiting flags; Classical.lean:24-29 brackets a local instance in those scopes. Later \
      consumers record the state they actually read", [
    `Lean.ScopedEnvExtension.pushScope, `Lean.ScopedEnvExtension.popScope,
    `Lean.ScopedEnvExtension.modifyScopes, `Lean.ScopedEnvExtension.setDelimitsLocal,
    `Lean.Elab.Tactic.classical]),
  (.noImportedData, "EnvExtension.lean:50-55,72-74 keeps/exports a separate list of local entries. \
      ExtraModUses.lean:26-35 ignores addEntry's imported-state input; :66-74 drops imported state", [
    `Lean.SimplePersistentEnvExtension.getEntries, `Lean.recordIndirectModUse,
    `Lean.copyExtraModUses, `Lean.recordExtraModUseCore, `Lean.getLocalExtraModUses]),
  (.noImportedData, "Structure.lean:88-94 initializes state without imports; :111-131 accesses only \
      those current-module structures", [
    `Lean.registerStructure, `Lean.setStructureParents]),
  (.noImportedData, "local compiler bookkeeping; the per-site walk stops below name the state evidence", [
    `Lean.Compiler.LCNF.getLocalDeclAt?, `Lean.Compiler.LCNF.checkTemplateVisibility,
    `Lean.IR.findLocalDecl, `Lean.IR.hasCompileError, `Lean.IR.getDecls,
    `Lean.IR.exportIREntries, `Lean.Environment.getImportedKernelDuplicates,
    `Lean.Environment.getModulePackage?, `Lean.Environment.setModulePackage])]

def siteTable : List (Name × SiteClass × String) := Id.run do
  let mut rows := siteGroups.flatMap fun (cls, why, ns) => ns.map fun n => (n, cls, why)
  let mut seen : NameSet := .ofList (rows.map (·.1))
  for (_, ws) in writers do
    for (n, _, why) in ws do
      unless seen.contains n do
        rows := (n, .recordsK6, "state-transforming writer defaults to K6; its compiler-output \
          classification is not proof that its callback ignores imports: " ++ why) :: rows
        seen := seen.insert n
  return rows

/-- Stops concern specific data, never a namespace or every error path. -/
def walkStops : List (Name × String) := [
  (`Lean.ppExprWithInfos, "ppExt is a nonpersistent pretty-printer hook, without imported entries"),
  (`Lean.ppConstNameWithInfos, "ppExt is a nonpersistent pretty-printer hook, without imported entries"),
  (`Lean.ppTerm, "ppExt is a nonpersistent pretty-printer hook, without imported entries"),
  (`Lean.ppLevel, "ppExt is a nonpersistent pretty-printer hook, without imported entries"),
  (`Lean.ppGoal, "ppExt is a nonpersistent pretty-printer hook, without imported entries"),
  (`Lean.recordExtraModUseCore, "extraModUses.addImportedFn discards imported entries"),
  (`Lean.copyExtraModUses, "copies current-module extraModUses, never imported entries"),
  (`Lean.registerStructure, "structureExt state contains only current-module structures"),
  (`Lean.setStructureParents, "structureExt state contains only current-module structures"),
  (`Lean.Compiler.LCNF.getLocalDeclAt?, "baseExt/monoExt states discard imported entries"),
  (`Lean.IR.findLocalDecl, "declMapExt state discards imported entries"),
  (`Lean.IR.hasCompileError, "only inspects local declMapExt after ruling out imported names"),
  (`Lean.IR.getDecls, "declMapExt.getEntries returns only local IR"),
  (`Lean.IR.exportIREntries, "exports local IR and local initialization entries"),
  (`Lean.Compiler.LCNF.checkTemplateVisibility, "local baseExt state discards imports"),
  (`Lean.Environment.getImportedKernelDuplicates, "fixed import-conflict metadata, not kernel values")]

/-- Forwarding callers are explicit too, so a generic raw reader cannot accept an undigested
extension without changing the inventory. -/
def findExtReaders : List (Name × List Name × String) := [
  (`Lean.Compiler.LCNF.getDeclCore?, [`Lean.Compiler.LCNF.baseExt, `Lean.Compiler.LCNF.monoExt],
    "DeclExt forwarding; callers below bind the persistent DeclExt values"),
  (`Lean.Compiler.LCNF.getSigCore?, [`Lean.Compiler.LCNF.impureSigExt],
    "SigExt forwarding; getImpureSignature? binds the persistent signature table"),
  (`Lean.Compiler.LCNF.getBaseDecl?, [`Lean.Compiler.LCNF.baseExt], "base-phase code"),
  (`Lean.Compiler.LCNF.getMonoDecl?, [`Lean.Compiler.LCNF.monoExt], "mono-phase code"),
  (`Lean.Compiler.LCNF.getImpureSignature?, [`Lean.Compiler.LCNF.impureSigExt], "impure signature"),
  (`Lean.Compiler.LCNF.getFunctionSummary?, [`Lean.Compiler.LCNF.UnreachableBranches.functionSummariesExt],
    "dead-branch summary"),
  (`Lean.Compiler.LCNF.getSpecEntryCore?, [`Lean.Compiler.LCNF.specExtension], "specialization information"),
  (`Lean.IR.findEnvDecl, [`Lean.IR.declMapExt], "IR code")]

abbrev RefGraph := Std.HashMap Name NameSet

def insertRefs (g : RefGraph) (source : Name) (refs : NameSet) : RefGraph :=
  let source := normalize source
  g.insert source <| refs.foldl (fun s n =>
    let n := normalize n
    if n == source then s else s.insert n) (g.getD source {})

/-- Direct structure projections count too, even if no accessor constant remains in the value. -/
def valueRefs (projections : Std.HashMap (Name × Nat) Name) (value : Expr) : NameSet := Id.run do
  let mut stack := #[value]
  let mut seen : Std.HashSet Expr := {}
  let mut refs : NameSet := {}
  while !stack.isEmpty do
    let e := stack.back!
    stack := stack.pop
    if seen.contains e then continue
    seen := seen.insert e
    match e with
    | .const n _ => refs := refs.insert n
    | .proj n idx b =>
      if let some p := projections[(n, idx)]? then refs := refs.insert p
      stack := stack.push b
    | .app f a => stack := stack.push f |>.push a
    | .lam _ t b _ | .forallE _ t b _ => stack := stack.push t |>.push b
    | .letE _ t v b _ => stack := stack.push t |>.push v |>.push b
    | .mdata _ b => stack := stack.push b
    | _ => pure ()
  return refs

/-- The cutover preserves these field positions. Discover their projection names by position too,
so renaming private storage cannot silently remove a raw field from the inventory. -/
def rawProjectionSlots : List (Name × Nat × String) := [
  (`Lean.EnvironmentHeader, 9, "imported moduleData array"),
  (`Lean.Kernel.Environment, 3, "allImportedConsts view"),
  (`Lean.PersistentEnvExtensionState, 0, "imported extension entries"),
  (`Lean.ImportedConsts, 0, "imported trie root"),
  (`Lean.ModuleData, 2, "kernel names"), (`Lean.ModuleData, 3, "kernel values"),
  (`Lean.ModuleData, 4, "compiled names"), (`Lean.ModuleData, 5, "extension entries"),
  (`Lean.ModuleData, 6, "kernel trie"), (`Lean.ModuleData, 7, "compiled-name trie")]

def rawProjections (env : Environment) (constants : List (Name × ConstantInfo)) :
    Std.HashMap (Name × Nat) Name :=
  constants.foldl (init := {}) fun m (n, _) =>
    match env.getProjectionFnInfo? n with
    | some p =>
      match env.find? p.ctorName with
      | some (.ctorInfo ctor) =>
        if rawAccessors.any (fun (r, _) => r == userName n) ||
            rawProjectionSlots.any (fun (s, i, _) => s == userName ctor.induct && i == p.i) then
          m.insert (ctor.induct, p.i) n
        else m
      | _ => m
    | none => m

namespace CompiledRefs
open Compiler.LCNF

partial def code (projections : Std.HashMap (Name × Nat) Name) (c : Code pu)
    (refs : NameSet := {}) : NameSet :=
  match c with
  | .let d k =>
    let refs := match d.value with
      | .const n .. | .fap n .. | .pap n .. => refs.insert n
      | .proj s i _ _ =>
        match projections[(s, i)]? with
        | some n => refs.insert n
        | none => refs
      | _ => refs
    code projections k refs
  | .jp d k | .fun d k _ => code projections k (code projections d.value refs)
  | .cases c =>
    c.alts.foldl (init := refs) fun refs alt =>
      match alt with
      | .default k | .alt _ _ k _ | .ctorAlt _ k _ => code projections k refs
  | .oset _ _ _ k _ | .uset _ _ _ k _ | .sset _ _ _ _ _ k _ | .setTag _ _ k _ |
      .inc _ _ _ _ k _ | .dec _ _ _ _ _ k _ | .del _ k _ => code projections k refs
  | .return _ | .jmp _ _ | .unreach _ => refs

def decl (projections : Std.HashMap (Name × Nat) Name) (d : Decl pu) : NameSet :=
  match d.value with
  | .code c => code projections c
  | .extern _ => {}

end CompiledRefs

/-- All imported constants, including opaque implementations and compiled-only IR helpers.
Extern/export and implemented_by edges are the bridges used by the compiler census above. -/
def referenceGraph (env : Environment) : RefGraph × Std.HashMap (Name × Nat) Name := Id.run do
  let constants := env.constants.toList
  let exporters : Std.HashMap Name Name := constants.foldl (fun m (n, _) =>
    match getExportNameFor? env n with
    | some sym => m.insert sym n
    | none => m) {}
  let projections := rawProjections env constants
  let mut graph : RefGraph := {}
  for (n, ci) in constants do
    -- Exclude only this test's declarations, not any imported module or namespace.
    unless (env.getModuleIdxFor? n).isSome do continue
    let mut refs := ci.value? (allowOpaque := true) |>.map (valueRefs projections) |>.getD {}
    if let some target := Compiler.getImplementedBy? env n then refs := refs.insert target
    let unsafeRec := Compiler.mkUnsafeRecName n
    if env.contains unsafeRec then refs := refs.insert unsafeRec
    if let some data := getExternAttrData? env n then
      for entry in data.entries do
        if let .standard _ sym := entry then
          if let some target := exporters[Name.mkSimple sym]? then refs := refs.insert target
    graph := insertRefs graph n refs
  for i in [:env.header.moduleNames.size] do
    for d in IR.declMapExt.getModuleEntries env i do
      let refs := (IR.collectUsedDecls env [d]).foldl (fun s n => s.insert n) ({} : NameSet)
      graph := insertRefs graph d.name refs
    for d in IR.declMapExt.getModuleIREntries env i do
      let refs := (IR.collectUsedDecls env [d]).foldl (fun s n => s.insert n) ({} : NameSet)
      graph := insertRefs graph d.name refs
    for d in Compiler.LCNF.baseExt.getModuleEntries env i do
      graph := insertRefs graph d.name (CompiledRefs.decl projections d)
    for d in Compiler.LCNF.baseExt.getModuleIREntries env i do
      graph := insertRefs graph d.name (CompiledRefs.decl projections d)
    for d in Compiler.LCNF.monoExt.getModuleEntries env i do
      graph := insertRefs graph d.name (CompiledRefs.decl projections d)
    for d in Compiler.LCNF.monoExt.getModuleIREntries env i do
      graph := insertRefs graph d.name (CompiledRefs.decl projections d)
  return (graph, projections)

def checkReadSites : CoreM Unit := do
  let env ← getEnv
  let (graph, projections) := referenceGraph env
  let sites : NameMap (SiteClass × String) :=
    siteTable.foldl (fun m (n, cls, why) => m.insert n (cls, why)) {}
  let aliasMap := aliases.foldl (fun m (n, holder) => m.insert (userName n) (userName holder))
    ({} : NameMap Name)
  let sensitiveExtensions := extensionTable.foldl (fun s (n, cls, _) =>
    if cls == .digested || cls == .coveredOtherwise || cls == .usageInternal || n == `Lean.indirectModUseExt then
      s.insert ((aliasMap.find? n).getD n)
    else s) ({} : NameSet)
  let raw : NameSet := rawAccessors.foldl (fun s (n, _) => s.insert n) {}
  let raw := projections.fold (init := raw) fun s _ n =>
    s.insert (normalize n)
  let watched := raw ++ sensitiveExtensions ++ NameSet.ofList [
    `Lean.Meta.getGlobalInstancesIndex, `Lean.Meta.getErasedInstances,
    `Lean.PersistentEnvExtension.getModuleEntries, `Lean.PersistentEnvExtension.getModuleIREntries]
  let mut errors : Array String := #[]
  for (source, refs) in graph do
    let targets := refs.toArray.filter watched.contains
    unless targets.isEmpty || sites.contains source do
      errors := errors.push s!"unlisted imported-data reader `{source}` -> {targets.toList}"
  for (n, _, why) in siteTable do
    if why.isEmpty then errors := errors.push s!"read-site row has no reason: {n}"
  for (n, why) in rawAccessors ++ walkStops do
    if why.isEmpty then errors := errors.push s!"raw accessor/walk stop has no reason: {n}"
  for (structureName, index, why) in rawProjectionSlots do
    if why.isEmpty then errors := errors.push s!"raw projection slot has no reason: {structureName}.{index}"
    unless projections.contains (structureName, index) do
      errors := errors.push s!"raw projection slot disappeared: {structureName}.{index} ({why})"
  for (caller, allowed, why) in findExtReaders do
    if why.isEmpty || allowed.isEmpty then errors := errors.push s!"unexplained findExtEntry? caller: {caller}"
    for ext in allowed do
      unless extensionTable.any (fun (n, cls, _) => n == ext && cls == .digested) do
        errors := errors.push s!"findExtEntry? caller `{caller}` passes non-digested extension `{ext}`"
    for passed in graph.getD caller {} do
      if extensionTable.any (fun (n, _, _) => n == passed) && !allowed.contains passed then
        errors := errors.push s!"findExtEntry? caller `{caller}` passes unlisted extension `{passed}`"
  for (source, refs) in graph do
    if refs.contains `Lean.Compiler.LCNF.findExtEntry? ||
        refs.contains `Lean.Compiler.LCNF.getDeclCore? || refs.contains `Lean.Compiler.LCNF.getSigCore? then
      unless source == `Lean.Compiler.LCNF.findExtEntry? || findExtReaders.any (·.1 == source) do
        errors := errors.push s!"findExtEntry? caller lacks an extension argument row: {source}"
  let stops : NameSet := walkStops.foldl (fun s (n, _) => s.insert n) {}
  for (root, cls, _) in siteTable do
    unless cls == .recordsK1 || cls == .recordsK8 || cls == .recordsSpec ||
        cls == .usageInternal || cls == .noImportedData do continue
    unless graph.contains root do continue
    let mut queue := #[(root, [root])]
    let mut seen : NameSet := {}
    let mut i := 0
    while h : i < queue.size do
      let (n, path) := queue[i]
      i := i + 1
      if seen.contains n then continue
      seen := seen.insert n
      if coarseAccessors.contains n then
        errors := errors.push s!"precise/internal reader reaches coarse recording: \
          {" -> ".intercalate (path.reverse.map toString)}"
        continue
      if raw.contains n || stops.contains n || (sites.find? n).any (·.1 == .recorder) then continue
      for next in graph.getD n {} do
        unless seen.contains next do queue := queue.push (next, next :: path)
  unless errors.isEmpty do
    throwError "imported-data read-site inventory found {errors.size} issue(s):\n{"\n".intercalate errors.toList}"

#eval show CoreM Unit from do
  if (← IO.getEnv "MODULE_USAGE_READ_SITES_ONLY") == some "1" then
    checkReadSites
  else
    checkExtensions

end ModuleUsageReadInventory
