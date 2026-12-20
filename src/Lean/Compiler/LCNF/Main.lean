/-
Copyright (c) 2022 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module
prelude
import Lean.Compiler.Options
import Lean.Compiler.IR
import Lean.Compiler.LCNF.Passes
import Lean.Compiler.LCNF.ToDecl
import all Lean.Compiler.LCNF.ToImpureType
import all Lean.Compiler.LCNF.MonoTypes
import all Lean.Compiler.LCNF.Specialize
import all Lean.Compiler.LCNF.ToImpure
import all Lean.Compiler.MetaAttr
import Lean.Compiler.LCNF.ElimDeadBranches
import Lean.Compiler.LCNF.SpecInfo
import Lean.Compiler.Specialize
import Lean.Compiler.NeverExtractAttr
import Lean.Compiler.NoncomputableAttr
import Lean.Compiler.ExportAttr
import Lean.Compiler.ExternAttr
import Lean.Compiler.InitAttr
import Lean.Compiler.ImplementedByAttr
import Lean.Compiler.InlineAttrs
import Lean.Compiler.IR.UnboxResult
import Lean.Compiler.LCNF.Check
import Lean.Meta.Match.MatcherInfo
import Lean.Compiler.LCNF.SplitSCC
import Lean.Compiler.LCNF.Simp.ConstantFold
import Lean.Util.UsedByChecks
import Lean.OriginalConstKind
import Lean.Compiler.ClosedTermCache
public import Lean.Compiler.LCNF.SimpleGroundExpr
public import Lean.Compiler.IR.Basic
public import Lean.Compiler.LCNF.CompilerM

public section
namespace Lean.Compiler.LCNF
/--
We do not generate code for `declName` if
- Its type is a proposition.
- Its type is a type former.
- It is tagged as `[macro_inline]`.
- It is a type class instance.

Remark: we still generate code for declarations tagged as `[inline]`
and `[specialize]` since they can be partially applied.
-/
def shouldGenerateCode (declName : Name) : CoreM Bool := do
  if (← isCompIrrelevant |>.run') then return false
  let env ← getEnv
  if isExtern env declName then return true
  -- Look up the decl in the kernel environment, since it will appear there
  -- as an axiom (rather than a definition) in the case of a kernel error.
  let some info := env.constants.find? declName | return false
  unless info.hasValue (allowOpaque := true) do return false
  if hasMacroInlineAttribute env declName then return false
  if (getImplementedBy? env declName).isSome then return false
  if (← Meta.isMatcher declName) then return false
  if (← Meta.isMatcherLike declName) then return false
  if isCasesOnLike env declName then return false
  -- TODO: check if type class instance
  return true
where
  isCompIrrelevant : MetaM Bool := do
    let info ← getConstInfo declName
    Meta.isProp info.type <||> Meta.isTypeFormerType info.type

/--
A checkpoint in code generation to print all declarations in between
compiler passes in order to ease debugging.
The trace can be viewed with `set_option trace.Compiler.step true`.
-/
def checkpoint (stepName : Name) (decls : Array (Decl pu)) (shouldCheck : Bool) : CompilerM Unit := do
  let clsName := `Compiler ++ stepName
  let shouldTrace ← Lean.isTracingEnabledFor clsName
  let go : CompilerM Unit := do
    for decl in decls do
      trace[Compiler.stat] "{decl.name} : {decl.size}"
      if shouldTrace then
        if compiler.traceUnnormalized.get (← getOptions) then
          Lean.addTrace clsName m!"size: {decl.size}\n{← ppDecl decl}"
        else
          Lean.addTrace clsName m!"size: {decl.size}\n{← ppDecl' decl (← getPhase)}"
      if shouldCheck then
        decl.check
  if shouldTrace || shouldCheck then
    withOptions (fun opts => opts.set `pp.motives.pi false) go
  else
    go

def isValidMainType (type : Expr) : Bool :=
  let isValidResultName (name : Name) : Bool :=
    name == ``UInt32 || name == ``Unit || name == ``PUnit
  match type with
  | .forallE _ d b _ =>
    match d, b with
    | .app (.const ``List _) (.const ``String _), .app (.const ``IO _) (.const resultName _) =>
      isValidResultName resultName
    | _, _ => false
  | .app (.const ``IO _) (.const resultName _) =>
    isValidResultName resultName
  | _ => false

/-- A postponed call of `compileDecls`. -/
structure PostponedCompileDecls where
  /-- Declaration names of this mutual group. -/
  declNames : Array Name
  /-- Options at time of original call, to be restored for tracing etc. -/
  options : Options
  /-- The position of the compile in declaration order (`declSlotsExt`). -/
  slot : Nat := 0
deriving BEq

/--
Saves postponed `compileDecls` calls.

We use this state both in `lean` when doing post-hoc compilation of non-meta declarations on `#eval`
etc. as well as in `leanir` to do separate compilation of all defs.
-/
builtin_initialize postponedCompileDeclsExt : SimplePersistentEnvExtension PostponedCompileDecls (NameMap PostponedCompileDecls) ←
  registerSimplePersistentEnvExtension {
    addImportedFn := fun _ => {}
    addEntryFn    := fun s e => e.declNames.foldl (·.insert · e) s
    toArrayFn     := fun es => es.toArray
    asyncMode     := .sync
    replay?       := some <| SimplePersistentEnvExtension.replayOfFilter
      (fun s e => !e.declNames.any s.contains) (fun s e => e.declNames.foldl (·.insert · e) s)
    exportEntriesFnEx? := some fun _ _ es =>
      -- `leanir` imports the target module privately. Importers see which public declarations get
      -- their code after the module's elaboration (`postponedCodeReason?`).
      let pub := es.toArray.filterMap fun e =>
        let declNames := e.declNames.filter (!isPrivateName ·)
        if declNames.isEmpty then none else some { declNames, options := {} : PostponedCompileDecls }
      { exported := pub, server := pub, «private» := es.toArray }
  }

/-- Code generation state of a module that `elabCodegenExt` keeps for `leanir`. -/
inductive ElabCodegenEntry where
  /-- A declaration's impure code, in the order the compiler finished them, with whether it is public,
  the phases whose body it exports (`isDeclTransparent`), its simple ground value and the position of
  its compile in declaration order (`declSlotsExt`). -/
  | decl (decl : Decl .impure) (isPublic : Bool) (transparent : Array Phase)
      (ground? : Option SimpleGroundExpr) (slot : Nat)
  /-- A closed term the compiler extracted (`cacheClosedTermName`). -/
  | closedTerm (e : Expr) (declName : Name)
  /-- A private declaration of the private file of a split module that the public view
  (`Environment.isExporting`) holds at the end of the file, as it holds it at the end of an unsplit
  module's file: one that `Lean.addDecl` adds without an exported form of its own, an inductive type
  for example. The exports of the module's `.olean` filter by that view, and `leanir` exports the
  `.ir.sig` against it. -/
  | publicView (declName : Name)
  deriving Inhabited

/--
The code that a module whose code generation it postponed (`IR.postponedCodegenExt`) generated during
elaboration, in its private `.olean` part, next to that code's IR (`IR.declMapExt`) and LCNF base and
mono code (`baseExt`, `monoExt`). `leanir` emits it as it is and compiles only the other
declarations, so each declaration is compiled once, at its declaration, as without postponement, and
the `.olean`, the `.ir` and the C file have the same code.
-/
builtin_initialize elabCodegenExt : PersistentEnvExtension ElabCodegenEntry Unit Unit ←
  registerPersistentEnvExtension {
    mkInitial := pure ()
    addImportedFn := fun _ => pure ()
    addEntryFn := fun s _ => s
    exportEntriesFnEx := fun env _ => Id.run do
      unless env.header.isModule && IR.postponedCodegenExt.getState env do
        return .uniform #[]
      let impure := impureExt.getState env
      let mut entries : Array ElabCodegenEntry := #[]
      let mut seen : NameSet := {}
      for n in (declOrderExt.getState env).1.reverse do
        if seen.contains n then continue
        seen := seen.insert n
        let some d := impure.find? n | continue
        let transparent := #[Phase.base, .mono, .impure].filter (isDeclTransparent env · n)
        entries := entries.push (.decl d (isDeclPublic env n) transparent (getSimpleGroundExpr env n)
          ((getDeclSlot? env n).getD 0))
      let closed := closedTermCacheExt.getState env
      for e in closed.revExprs.reverse do
        if let some n := closed.map.find? e then
          entries := entries.push (.closedTerm e n)
      if let some publicEnv := SplitModule.getPublicEnv? env then
        let pubView := env.setExporting true
        let names := env.toKernelEnv.constants.foldStage2 (fun ns n _ => ns.push n) #[]
        for n in names.qsort Name.quickLt do
          if isPrivateName n && pubView.contains n && !publicEnv.contains n then
            entries := entries.push (.publicView n)
      return { exported := #[], server := #[], «private» := entries }
  }

def resumeCompilation (declName : Name) (baseOpts : Options) : CoreM Unit := do
  let some decls := postponedCompileDeclsExt.getState (← getEnv) |>.find? declName | return
  -- The options at the declaration win, as in a compile during elaboration: they hold the module's
  -- options with the declaration's `set_option`s over them, and `baseOpts` (in `leanir`, the module's
  -- options) must not undo those
  let opts := baseOpts.mergeBy (fun _ _ decl => decl) decls.options
  let opts := compiler.postponeCompile.set opts false
  modifyEnv (postponedCompileDeclsExt.modifyState · fun s => decls.declNames.foldl (·.erase) s)
  -- kept outside the environment, which a `withoutModifyingEnv` around this compile may drop
  -- (`retainPostponedCompilation`)
  modify fun s => { s with retainPostponed := decls.declNames.foldl (·.insert ·) s.retainPostponed }
  -- NOTE: we *must* throw away the current options as they could depend on the specific recursion
  -- we did to get here.
  withOptions (fun _ => opts) do
  Core.prependError m!"Failed to compile `{declName}`" do
    let before := getDeclOrder (← getEnv)
    runCompileDecls decls.declNames baseOpts
    modifyEnv (assignDeclSlot · before decls.slot)

/--
Why `declName`, which code being compiled uses, has no code in this elaboration, if it has none
because its code is generated later: it is a deferred declaration of a split module, whose private
file supplies it, or its module (this one, or an imported one) postponed its code generation to
`leanir` (`compiler.postponeCompile`).
-/
def postponedCodeReason? (declName : Name) : CoreM (Option MessageData) := do
  let env ← getEnv
  if (getDeclCore? env baseExt declName).isSome || (getDeclCore? env monoExt declName).isSome ||
      (IR.findEnvDecl env declName).isSome then
    return none
  let modName? := env.getModuleIdxFor? declName |>.bind (env.allImportedModuleNames[·]?)
  -- The declarations of this module (in `leanir`, of the module it compiles) are resumed by the
  -- compile that needs them, or are being compiled
  if let some modName := modName? then
    if modName != env.mainModule then
      let some modIdx := env.getModuleIdxFor? declName | return none
      if (postponedCompileDeclsExt.getModuleEntries env modIdx).any (·.declNames.contains declName) then
        return some m!"its code is generated by `leanir` after the elaboration of module `{modName}` \
          (`compiler.postponeCompile`)"
  -- A deferred definition of a split module is a placeholder axiom that records the kind of the
  -- declaration its private file supplies
  if (← getConstInfo declName) matches .axiomInfo _ &&
      (getOriginalConstKind? env declName).any (· matches .defn | .opaque) then
    return some <| match modName? with
      | some modName => m!"the private file of split module `{modName}` supplies it, and its code \
          is generated after that file"
      | none => m!"the private file of this split module supplies it"
  return none

/-- The declarations whose code the code of `decl` calls (`implemented_by` targets for their sources). -/
private def calleesOf (decl : Decl .pure) : CoreM (Array Name) := do
  let callees ← IO.mkRef (#[] : Array Name)
  let env ← getEnv
  decl.value.forCodeM fun code => code.forM fun c => do
    let .let { value := .const c .., .. } .. := c | return
    callees.modify (·.push (Compiler.getImplementedBy? env c |>.getD c))
  callees.get

/-- Whether `manager` and `folders` are the built-in pass manager and constant folders, unchanged by any
installer or folder from any module, whether added by an extension entry or written into the extension state
directly. Both extension states start as these objects and change only by copying (`runImportedDecls`,
`SMap.insert`), so pointer identity decides. -/
private unsafe def isBuiltinCompilerUnsafe (manager : PassManager)
    (folders : SMap Name Simp.ConstantFold.Folder) : Bool :=
  ptrAddrUnsafe manager == ptrAddrUnsafe builtinPassManager &&
    ptrAddrUnsafe folders.map₁ == ptrAddrUnsafe Simp.ConstantFold.builtinFolders.map₁ && folders.map₂.isEmpty

@[implemented_by isBuiltinCompilerUnsafe]
private opaque isBuiltinCompiler (manager : PassManager) (folders : SMap Name Simp.ConstantFold.Folder) : Bool

namespace PassManager

partial def run (declNames : Array Name) (baseOpts : Options) : CompilerM Unit := withAtLeastMaxRecDepth 8192 do
  /-
  Note: we need to increase the recursion depth because we currently do to save phase1
  declarations in .olean files. Then, we have to recursively compile all dependencies,
  and it often creates a very deep recursion.
  Moreover, some declarations get very big during simplification.
  -/

  if (← declNames.anyM isInductive) then
    -- Eagerly compute and persist the cross-module inductive infos for these inductive types in
    -- their defining module. The computation walks each constructor's field types, which can
    -- reference constants from non-transitively (privately) imported modules; the defining module is
    -- the only place where that walk is guaranteed to succeed, so consumers rely on the persisted
    -- result. This could be postponed as well but the added complexity is likely not worth the
    -- slight gain in rebuild avoidance/parallelism.
    compileInductives declNames
    return

  for declName in declNames do
    if let some fnName := Compiler.getImplementedBy? (← getEnv) declName then
      if (← getEnv).header.isModule && (← compiler.postponeCompile.getM) then
        -- must postpone here as well so that visibility marking happens in the correct process
        let (slot, env) := takeDeclSlot (← getEnv) #[declName]
        setEnv env
        modifyEnv (postponedCompileDeclsExt.addEntry · { declNames := #[declName], options := (← getOptions).erase inCompileOption, slot })
      else
        -- Ensure the impl target is compiled first so `getLocalDeclAt?` succeeds
        resumeCompilation fnName baseOpts
        if !isDeclPublic (← getEnv) fnName then
          if let some decl ← getLocalDeclAt? fnName .base then
            trace[Compiler.inferVisibility] m!"Marking {fnName} as opaque because it implements {declName}"
            LCNF.markDeclPublicRec .base decl
            if let some decl ← getLocalDeclAt? fnName .mono then
              LCNF.markDeclPublicRec .mono decl
              if let some decl ← getLocalDeclAt? fnName .impure then
                LCNF.markDeclPublicRec .impure decl
  let declNames ← declNames.filterM (shouldGenerateCode ·)
  if declNames.isEmpty then return
  for declName in declNames do
    if declName == `main then
      if let some info ← getDeclInfo? declName then
        if !(isValidMainType info.type) then
          throwError "`main` function must have type `(List String →)? IO (UInt32 | Unit | PUnit)`"

  let decls ← declNames.mapM toDecl
  for decl in decls do
    checkMeta decl

  -- Now that we have done all input checks, check for postponement
  let mut slot? : Option Nat := none
  if (← getEnv).header.isModule && (← compiler.postponeCompile.getM) then
    modifyEnv (IR.postponedCodegenExt.setState · true)
    let (slot, env) := takeDeclSlot (← getEnv) (decls.map (·.name))
    setEnv env
    slot? := some slot
    let options := ((← getOptions).erase inCompileOption).erase compileForComputabilityOption
    modifyEnv (postponedCompileDeclsExt.addEntry · { declNames := decls.map (·.name), options, slot })
    -- meta defs are compiled locally so they are available for execution/compilation without
    -- importing `.ir`; `leanir` emits this code (`elabCodegenExt`) instead of compiling it again. So
    -- are the declarations of a `noncomputable section` (`compileForComputabilityOption`): a failure
    -- must mark them noncomputable now, as without postponement, not fail `leanir` later.
    if decls.any (isMarkedMeta (← getEnv) ·.name) ||
        (← getOptions).getBool compileForComputabilityOption then
      -- avoid re-compiling them in this process; the entry for `leanir` is not affected
      modifyEnv (postponedCompileDeclsExt.modifyState · fun s => decls.foldl (·.erase ·.name) s)
    else if (← compiler.compileDuringElab.getM) && !(← hasCalleeWithoutCode decls) then
      -- So that the `.olean` holds the compiler data importers use during their elaboration, as
      -- without postponement; `leanir` emits this code (`elabCodegenExt`). A compile that fails
      -- leaves the declarations to `leanir`.
      let env ← getEnv
      modifyEnv (postponedCompileDeclsExt.modifyState · fun s => decls.foldl (·.erase ·.name) s)
      try
        compileNowAt slot decls baseOpts
      catch ex =>
        if ex.isInterrupt || ex.isRuntime then throw ex
        setEnv env
        trace[Compiler] "left compilation of {decls.map (·.name)} to `leanir`: {ex.toMessageData}"
      return
    else
      trace[Compiler] "postponing compilation of {decls.map (·.name)}"
      return
  match slot? with
  | some slot => compileNowAt slot decls baseOpts
  | none => compileNow decls baseOpts
where
  /-- `compileNow` for a compile at `slot` (`declSlotsExt`). -/
  compileNowAt (slot : Nat) (decls : Array (Decl .pure)) (baseOpts : Options) : CompilerM Unit := do
    let before := getDeclOrder (← getEnv)
    compileNow decls baseOpts
    modifyEnv (assignDeclSlot · before slot)
  /-- Whether `decls` call a declaration whose code is generated later: one of this module still
  postponed (whose compile failed or was left to `leanir`), or one `postponedCodeReason?` names. -/
  hasCalleeWithoutCode (decls : Array (Decl .pure)) : CompilerM Bool := do
    let batch := decls.map (·.name)
    let pending := postponedCompileDeclsExt.getState (← getEnv)
    decls.anyM fun decl => do
      (← calleesOf decl).anyM fun c => do
        if batch.contains c then return false
        if pending.contains c then return true
        return (← postponedCodeReason? c).isSome
  compileNow (decls : Array (Decl .pure)) (baseOpts : Options) : CompilerM Unit := do
    -- Compile any postponed dependencies first.
    -- In leanir, we visit declarations in the original order, but this can still be necessary for
    -- compiling non-meta defs on demand at `#eval` etc.
    for decl in decls do
      for c in ← calleesOf decl do
        if (postponedCompileDeclsExt.getState (← getEnv)).contains c then
          resumeCompilation c baseOpts
        else if let some why ← postponedCodeReason? c then
          throwError "cannot generate code that uses `{.ofConstName c}`: {why}"

    let decls := markRecDecls decls
    let manager ← getPassManager
    unless isBuiltinCompiler manager (← Simp.ConstantFold.getFolders) do recordCompilerCode
    let isCheckEnabled := compiler.check.get (← getOptions)
    let decls ← runPassManagerPart .pure .pure "compilation (LCNF base)" manager.basePasses decls isCheckEnabled
    let decls ← runPassManagerPart .pure .pure "compilation (LCNF mono)" manager.monoPasses decls isCheckEnabled
    let sccs ← withTraceNode `Compiler.splitSCC (fun _ => return m!"Splitting up SCC") do
      splitScc decls
    for decls in sccs do
      let decls ← runPassManagerPart .pure .impure "compilation (LCNF mono)" manager.monoPassesNoLambda decls isCheckEnabled
      withPhase .impure do
        let decls ← runPassManagerPart .impure .impure "compilation (LCNF impure)" manager.impurePasses decls isCheckEnabled

        if (← Lean.isTracingEnabledFor `Compiler.result) then
          for decl in decls do
            let decl ← normalizeFVarIds decl
            Lean.addTrace `Compiler.result m!"size: {decl.size}\n{← ppDecl' decl (← getPhase)}"

        -- TODO consider doing this in one go afterwards in a separate mapM and running clearPure to save memory
        -- or consider running clear? unclear
        profileitM Exception "compilation (IR)" (← getOptions) do
          let irDecls ← IR.toIR decls
          discard <| IR.compile irDecls

  runPassManagerPart (inPhase outPhase : Purity) (profilerName : String)
      (passes : Array Pass) (decls : Array (Decl inPhase)) (isCheckEnabled : Bool) :
      CompilerM (Array (Decl outPhase)) := do
    profileitM Exception profilerName (← getOptions) do
      let mut state : (pu : Purity) × Array (Decl pu) := ⟨inPhase, decls⟩
      for pass in passes do
        checkSystem "LCNF compiler"
        state ← withTraceNode `Compiler (fun _ => return m!"compiler phase: {pass.phase}, pass: {pass.name}") do
          let decls ← withPhase pass.phase do
            state.fst.withAssertPurity pass.phase.toPurity fun h => do
              pass.run (h ▸ state.snd)
          pure ⟨_, decls⟩
        withPhase pass.phaseOut <| checkpoint pass.name state.snd (isCheckEnabled || pass.shouldAlwaysRunCheck)
      let decls := state.fst.withAssertPurity outPhase fun h => h ▸ state.snd
      return decls

end PassManager

/-- Compiles `declNames`. The compile's options carry `inCompileOption`, so that `Meta` queries it makes record the
elaboration state they read (`recordIfCompiling`). -/
def main (declNames : Array Name) (baseOpts : Options) : CoreM Unit := do
  withTraceNode `Compiler (fun _ => return m!"compiling: {declNames}") do
    withOptions (·.setBool inCompileOption true) do
      CompilerM.run <| PassManager.run declNames baseOpts

builtin_initialize
  setBuiltinCompileDecls main

builtin_initialize
  -- As `PassManager.run` resumes the postponed declarations a compiled declaration uses
  resumePostponedCompilationRef.set fun declNames => do
    for declName in declNames do
      resumeCompilation (Compiler.getImplementedBy? (← getEnv) declName |>.getD declName) {}

builtin_initialize
  registerTraceClass `Compiler.init (inherited := true)
  registerTraceClass `Compiler.test (inherited := true)
  registerTraceClass `Compiler.result (inherited := true)
  registerTraceClass `Compiler.jp

/--
The compiler's extensions (`Lean.irCompilerExtNames`): those whose entries a compile adds or that the
compiler reads to compile a declaration's importers. `leanir` writes a module's entries of them
completely into its `.ir` (private level) and `.ir.sig` (exported level), with the export filters
unsplit `lean` applies to the `.olean`, and an importer that loads those files takes these extensions
from there (`ImportedModule.compilerData?`), so that it sees what the module unsplit gives it.

Not on the list: the bookkeeping of postponed code generation (`postponedCompileDeclsExt`,
`elabCodegenExt`), which importers read from the `.olean` to know which code `leanir` generates; the
module's package (`modPkgExt`), module data rather than a declaration's; and the extensions whose
`.olean` entries are not what a compile adds (`CSimp.ext`, `passManagerExt`, `folderExt`), which only
commands and attributes write and a private file cannot change for its importers.
-/
@[export lean_ir_compiler_ext_names]
private def irCompilerExtNamesImpl (_ : Unit) : Array Name := #[
  -- the code a compile generates: IR, LCNF base and mono code, impure signatures
  IR.declMapExt.name, baseExt.name, monoExt.name, impureSigExt.name,
  -- what a compile computes and importers' compiles reuse: function summaries, specialization
  -- information and specializations, LCNF and impure types, trivial structures, constructor layouts
  UnreachableBranches.functionSummariesExt.name, specExtension.name, Specialize.specCacheExt.name,
  monoTypeExt.name, trivialStructureInfoExt.name, impureTypeExt.name,
  impureTrivialStructureInfoExt.name, ctorLayoutExt.name,
  -- what a compile marks: declarations without code
  noncomputableExt.name,
  -- the attributes and phases the compiler reads of a declaration: inlining, specialization,
  -- implementations, native names, initializers, boxing, extraction, `meta`
  inlineAttrs.ext.name, specializeAttr.ext.name, nospecializeAttr.ext.name,
  weakSpecializeAttr.ext.name, implementedByAttr.ext.name, exportAttr.ext.name, externAttr.ext.name,
  regularInitAttr.ext.name, builtinInitAttr.ext.name, IR.UnboxResult.unboxAttr.ext.name,
  taggedReturnAttr.ext.name, neverExtractAttr.ext.name, metaExt.name, declMetaExt.name]

end Lean.Compiler.LCNF
