/-
Copyright (c) 2025 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sebastian Ullrich
-/
module

import Lean.CoreM
import Lean.Util.ForEachExpr
import all Lean.Util.Path
import all Lean.Environment
import Lean.Compiler.Options
import Lean.Compiler.IR.CompilerM
import Lean.Compiler.ClosedTermCache
import Lean.Compiler.LCNF.SimpleGroundExpr
import Lean.Compiler.InitAttr
import Lean.Compiler.ModPkgExt

import all Lean.Compiler.CSimpAttr
import Lean.Compiler.LCNF.EmitC
import Lean.Language.Lean
import Lean.Compiler.LCNF.PhaseExt
import Lean.Compiler.LCNF.Main
-- `leanir` uses `lean_initialize_minimal`, which leaves initializing the `Lean`
-- modules to this module's import closure. These are the modules defining an `@[export]` whose
-- `@[extern]` counterpart is in that closure but which the closure does not otherwise reach.
import Lean.Meta.ExprDefEq
import Lean.Meta.LevelDefEq
import Lean.Meta.Match.MatchEqs
import Lean.Elab.PreDefinition.Structural.Eqns
import Lean.Parser

/-! Lean codegen as a separate process. -/

open Lean Compiler LCNF

/--
The environment `env` with the private declarations `names` of its module in the public view
(`Environment.isExporting`), as the end of the module's private file had them (`.publicView` entries
of `elabCodegenExt`).
-/
def withPublicView (env : Environment) (names : Array Name) : Environment :=
  let consts := names.foldl (init := env.base.public.constants) fun cs n =>
    match env.base.private.constants.find?' n with
    | some c => cs.insert n c
    | none => cs
  { env with base.public := { env.base.public with constants := consts } }

/-- The constants that the LCNF declaration `d` names, added to `s`: in its types, the declarations
and constructors it applies, and the inductive types it matches on or projects from. -/
partial def lcnfDeclConsts (d : Decl .pure) (s : Std.HashSet Name) : Std.HashSet Name :=
  let s := params d.params (typeConsts d.type s)
  match d.value with
  | .code c => code c s
  | _ => s
where
  typeConsts (e : Expr) (s : Std.HashSet Name) : Std.HashSet Name :=
    e.getUsedConstants.foldl (·.insert ·) s
  params (ps : Array (Param .pure)) (s : Std.HashSet Name) : Std.HashSet Name :=
    ps.foldl (fun s p => typeConsts p.type s) s
  arg (s : Std.HashSet Name) : Arg .pure → Std.HashSet Name
    | .type e _ => typeConsts e s
    | _ => s
  value (v : LetValue .pure) (s : Std.HashSet Name) : Std.HashSet Name :=
    match v with
    | .const n _ args _ => args.foldl arg (s.insert n)
    | .proj t _ _ _ => s.insert t
    | .fvar _ args => args.foldl arg s
    | _ => s
  code (c : Code .pure) (s : Std.HashSet Name) : Std.HashSet Name :=
    match c with
    | .let decl k => code k (value decl.value (typeConsts decl.type s))
    | .fun decl k _ => code k (code decl.value (typeConsts decl.type (params decl.params s)))
    | .jp decl k => code k (code decl.value (typeConsts decl.type (params decl.params s)))
    | .cases cs =>
      cs.alts.foldl (init := typeConsts cs.resultType (s.insert cs.typeName)) fun s alt =>
        match alt with
        | .alt ctor ps k _ => code k (params ps (s.insert ctor))
        | .default k => code k s
        | _ => s
    | .unreach t => typeConsts t s
    | _ => s

/-- The constants that the exported LCNF code of `data` (`baseExt`, `monoExt`) names. -/
unsafe def exportedLcnfConstsUnsafe (data : ModuleData) : Array Name := Id.run do
  let mut s : Std.HashSet Name := {}
  for (ext, es) in data.entries do
    if ext == baseExt.name || ext == monoExt.name then
      s := es.foldl (fun s e => lcnfDeclConsts (unsafeCast e : Decl .pure) s) s
  return s.toArray

@[implemented_by exportedLcnfConstsUnsafe]
opaque exportedLcnfConsts (data : ModuleData) : Array Name

/-- `roots` with the constants of `byName` that the types of these name, transitively, and for an
inductive type its constructors and its mutual block, for a constructor its inductive type. -/
def closeConsts (byName : Std.HashMap Name ConstantInfo) (roots : Array Name) : Std.HashSet Name := Id.run do
  let mut done : Std.HashSet Name := {}
  let mut todo := roots
  while !todo.isEmpty do
    let n := todo.back!
    todo := todo.pop
    if done.contains n then continue
    done := done.insert n
    let some c := byName[n]? | continue
    let next := c.type.getUsedConstants ++ match c with
      | .inductInfo v => v.ctors.toArray ++ v.all.toArray
      | .ctorInfo v => #[v.induct]
      | _ => #[]
    for m in next do
      if byName.contains m && !done.contains m then
        todo := todo.push m
  return done

/-- The declarations that the impure code of `d` applies (`.fap`, `.pap`), including the values it
reads, which are zero-argument applications. -/
def impureRefs (d : Decl .impure) : Array Name :=
  let go : StateM (Array Name) Unit := d.value.forCodeM fun c => c.forM fun c => do
    if let .let decl _ := c then
      match decl.value with
      | .fap n .. | .pap n .. => modify (·.push n)
      | _ => pure ()
  (go.run #[]).2

/--
The declarations `names`, in compile order, in the order in which to emit them: by position in
declaration order (`declSlotsExt`), but each after the declarations it applies, so that native
initialization computes a value before the values that read it, as declaring each declaration before
its use does without postponement. A declaration takes the earliest position of itself and of the
declarations that apply it: what a value reads is placed just before it, rather than the value after
it, which keeps the observable initializer actions in declaration order. On a cycle of applications
(recursive functions), the first declaration left is placed.
-/
def declarationOrder (env : Environment) (names : Array Name) : Array Name := Id.run do
  let (names, _) := names.foldl (init := (#[], ({} : NameSet))) fun (a, s) n =>
    if s.contains n then (a, s) else (a.push n, s.insert n)
  let n := names.size
  let idx : Std.HashMap Name Nat := names.zipIdx.foldl (fun m (nm, i) => m.insert nm i) {}
  let impure := impureExt.getState env
  let deps : Array (Array Nat) := names.zipIdx.map fun (nm, i) =>
    match impure.find? nm with
    | some d =>
      let js := (impureRefs d).filterMap fun r => (idx[r]?).filter (· != i)
      (js.foldl (init := (#[], ({} : Std.HashSet Nat))) fun (a, s) j =>
        if s.contains j then (a, s) else (a.push j, s.insert j)).1
    | none => #[]
  let slot : Array Nat := names.map fun nm => (getDeclSlot? env nm).getD 0
  -- the earliest position of a declaration and of those that apply it, transitively
  let mut key := slot
  let mut changed := true
  while changed do
    changed := false
    for i in [0:n] do
      for j in deps[i]! do
        if key[i]! < key[j]! then
          key := key.set! j key[i]!
          changed := true
  let pos := key
  let mut users : Array (Array Nat) := Array.replicate n #[]
  let mut pending : Array Nat := Array.replicate n 0
  for i in [0:n] do
    for j in deps[i]! do
      users := users.modify j (·.push i)
      pending := pending.modify i (· + 1)
  let before (a b : Nat) : Bool :=
    pos[a]! < pos[b]! || pos[a]! == pos[b]! && (slot[a]! < slot[b]! || slot[a]! == slot[b]! && a < b)
  let mut done := Array.replicate n false
  let mut out : Array Name := #[]
  for _ in [0:n] do
    -- the ready declaration that comes first, else, on a cycle, the first one left
    let mut best? : Option Nat := none
    let mut bestReady := false
    for i in [0:n] do
      if done[i]! then continue
      let ready := pending[i]! == 0
      let better := match best? with
        | none => true
        | some b => ready && !bestReady || ready == bestReady && before i b
      if better then
        best? := some i
        bestReady := ready
    let some b := best? | break
    done := done.set! b true
    out := out.push names[b]!
    for u in users[b]! do
      pending := pending.modify u (· - 1)
  return out

/--
Leaner alternative to `.ir` for non-`import all` compilation, exported as `writeModule` exports the
`.olean` of an unsplit module, with the extension entries computed from the environment as it is and
filtered against `publicView`, the public view at the end of the module's file. It also holds those of
`privateConsts`, the private declarations that the module's exported `.olean` lacks
(`ImportState.privateConstsMissingFromExported`, those of a split module's private file), that the
exported code needs, which `leanir` looks up where it compiles an importer that inlines that code:
those whose code it exports (`isDeclPublic`), those its exported LCNF code names (an inductive type
it matches on, say), and those that the types of these name (`closeConsts`). The others stay out, so
that a change to them leaves the file, and the code generation of plain importers, as it was.
-/
def mkIRSigData (env : Environment) (publicView : Array Name) (privateConsts : Array ConstantInfo) :
    IO ModuleData := do
  let viewEnv := withPublicView env publicView
  let data ← mkModuleData viewEnv .exported (extEntries? := some (← computeExtEntries viewEnv))
  let byName : Std.HashMap Name ConstantInfo := privateConsts.foldl (fun m c => m.insert c.name c) {}
  let roots := privateConsts.filterMap (fun c => if isDeclPublic env c.name then some c.name else none) ++
    exportedLcnfConsts data
  let needed := closeConsts byName roots
  let privateConsts := privateConsts.filter (needed.contains ·.name)
  return { data with
    extraConstNames := getIRExtraConstNames env .exported
    constNames := data.constNames ++ privateConsts.map (·.name)
    constants := data.constants ++ privateConsts
  }

def mkIRData (env : Environment) : IO ModuleData := do
  -- TODO: should we use a more specific/efficient data format for IR?

  -- `exportIREntries` provides full IR for `declMapExt` and `regularInitAttr`; filter them from
  -- `mkModuleData` to prevent the latter's opaque-extern entries from overwriting the full IR
  -- in `setImportedEntries`
  let irEntries := exportIREntries env
  let irExtNames := irEntries.map (·.1)
  let modEntries := (← mkModuleData env .private).entries.filter (!irExtNames.contains ·.1)
  return { env.header with
    entries := irEntries ++ modEntries
    constants := default
    constNames := default
    -- make sure to include all names in case only `.ir` is loaded
    -- TODO: `.private` because `import all` may require otherwise unreachable IR entries
    extraConstNames := getIRExtraConstNames env .private (includeDecls := true)
  }

/-- Adds the module `modIdx`'s imported entries of the compiler's extensions (`irCompilerExtNames`)
to their local states, except those of `declMapExt` and `regularInitAttr`, which `main` restores
itself. The entries of these extensions are what `addEntry` takes. -/
unsafe def restoreCompilerEntriesUnsafe (env : Environment) (modIdx : ModuleIdx) :
    IO Environment := do
  let names := irCompilerExtNames ()
  let restored := #[Lean.IR.declMapExt.name, regularInitAttr.ext.name]
  let mut env := env
  for ext in ← persistentEnvExtensionsRef.get do
    unless names.contains ext.name && !restored.contains ext.name do continue
    -- `sync` as for `initExt` in `main`: nothing elaborates asynchronously here, and some of these
    -- extensions are `async`, which would otherwise need the declaration of each entry
    for e in ext.getModuleEntries env modIdx do
      env := ext.addEntry (asyncMode := .sync) (log := .unlogged) env e
  return env

@[implemented_by restoreCompilerEntriesUnsafe]
opaque restoreCompilerEntries (env : Environment) (modIdx : ModuleIdx) : IO Environment

def setConfigOption (opts : Options) (arg : String) : IO Options := do
  let some arg := arg.dropPrefix? "-D" |
    throw <| .userError s!"invalid trailing argument `{arg}`, expected argument of the form `-Dopt=val`"
  let pos := arg.find '='
  if h : pos.IsAtEnd then
    throw <| .userError "invalid -D parameter, argument must contain '='"
  else
    let name := arg.sliceTo pos |>.toName
    let val := arg.sliceFrom (pos.next h) |>.copy
    if let some decl := (← getOptionDecls).find? name then
      Language.Lean.setOption opts decl name val
    else
      throw <| .userError s!"unknown option '{name}'"

public def main (args : List String) : IO UInt32 := do
  let setupFile::irFile::c::optArgs := args | do
    IO.println s!"usage: leanir <setup.json> <output.ir> <output.c> [--stat] <-Dopt=val>..."
    return 1

  let setup ← ModuleSetup.load setupFile
  let modName := setup.name

  let mut printStats := false
  let mut opts := setup.options.toOptions
  for optArg in optArgs do
    if optArg == "--stat" then
      printStats := true
    else
      opts ← setConfigOption opts optArg
  opts := Compiler.compiler.inLeanIR.set opts true
  opts := maxHeartbeats.set opts 0

  initSearchPathInternal
  -- Provide access to private scope of target module but no others; provide all IR
  let (env, privateConsts) ← profileitIO "import" opts <| withImporting do
    -- `importAll` so we have access to all private data
    let imports := #[{ module := modName, importAll := true : Import }]
    let (_, s) ← importModulesCore (globalLevel := .exported) (loadIRSig := true)
      (arts := setup.importArts) imports |>.run
    let s := { s with moduleNameMap := s.moduleNameMap.modify modName fun m => { m with irPhases := .runtime } }
    -- level exported because otherwise we would try to load the current module's `.ir`
    let env ← finalizeImport (leakEnv := true) (loadExts := false) (level := .exported) (loadIRSig := true) s imports opts
    return (env, s.privateConstsMissingFromExported modName)
  let env := env.setMainModule modName
  let env := env.setModulePackage setup.package?

  let initExt {α β σ} [Inhabited σ] (ext : PersistentEnvExtension α β σ) (env : Environment) : IO Environment := do
    let s := ext.toEnvExtension.getState env
    let newState ← ext.addImportedFn s.importedEntries { env := env, opts := {} }
    -- unlogged: nothing has been recorded against this environment yet
    return ext.toEnvExtension.setState (asyncMode := .sync) (log := .unlogged) env { s with state := newState }

  let env ← initExt Lean.Compiler.CSimp.ext.ext env
  let env ← initExt Meta.instanceExtension.ext env
  let env ← initExt classExtension env
  let env ← initExt Meta.Match.Extension.extension env

  let some modIdx := env.getModuleIdx? modName
    | throw <| IO.userError s!"module '{modName}' not found"

  let decls := impureSigExt.getModuleEntries env modIdx
  let decls := decls.filter (isExtern env ·.name)
  let env := decls.foldl (fun env decl => impureSigExt.addEntry env decl) env
  -- public as `lean` marks them when it compiles them (`inferVisibility`): those the public view
  -- holds. A private one that exported code calls is public by its `elabCodegenExt` entry below.
  let pubView := env.setExporting true
  let env := decls.foldl (init := env) fun env decl =>
    if pubView.contains decl.name then setDeclPublic env decl.name else env

  -- The code the module generated during elaboration (`elabCodegenExt`) is emitted as it is and not
  -- compiled again: each declaration is compiled once, at its declaration, as without postponement
  let elabEntries := (elabCodegenExt.toEnvExtension.getState env).importedEntries[modIdx]!
  let (env, elabNames) := elabEntries.foldl (init := (env, ({} : NameSet))) fun (env, names) e =>
    match e with
    | .decl d isPublic transparent ground? slot =>
      let before := getDeclOrder env
      let env := recordFinalImpureDecl (saveImpureDeclCore env d) d.name
      let env := assignDeclSlot env before slot
      let env := if isPublic then setDeclPublic env d.name else env
      let env := transparent.foldl (fun env p => setDeclTransparent env p d.name) env
      let env := match ground? with
        | some g => addSimpleGroundDecl env d.name g
        | none => env
      (env, names.insert d.name)
    | .closedTerm e n => (cacheClosedTermName env e n, names)
    | .publicView _ => (env, names)
  -- and its LCNF base and mono code, which compiling the other declarations reads as local
  let env := (baseExt.toEnvExtension.getState env).importedEntries[modIdx]!.foldl
    (fun env d => if elabNames.contains d.name then saveBaseDeclCore env d else env) env
  let env := (monoExt.toEnvExtension.getState env).importedEntries[modIdx]!.foldl
    (fun env d => if elabNames.contains d.name then saveMonoDeclCore env d else env) env
  let elabOrderLen := (declOrderExt.getState env).1.length
  -- The module's own initializers (`[init]`), in declaration order: `exportIREntries` writes them to
  -- the `.ir` from the local state, which starts empty here, and `meta import`ers run them from there
  let env := (regularInitAttr.ext.toEnvExtension.getState env).importedEntries[modIdx]!.foldl
    (fun env e => regularInitAttr.ext.addEntry env e) env

  -- Fill `declMapExt` with the IR compiled already in `lean`, for `.ir` and for `extraConstNames`
  -- above: the module's `[extern]`s, and all of it where the module kept its IR (`elabCodegenExt`)
  let is := Lean.IR.declMapExt.toEnvExtension.getState env
  let unbox : Name → Name
    | .str f "_boxed" => f
    | f => f
  let keepAll := !elabNames.isEmpty
  let newState :=  is.importedEntries[modIdx]!.foldl (fun (decls, m) d => if keepAll || isExtern env (unbox d.name) then (d::decls, m.insert d.name d) else (decls, m)) is.state
  let env := Lean.IR.declMapExt.toEnvExtension.setState (asyncMode := .sync) env { is with state := newState }

  let some mod := env.header.moduleData[modIdx]? | unreachable!
  -- Make sure we record the actual IR dependencies, not ourselves
  let env := { env with base.private.header.imports := mod.imports }
  let _ : MonadExceptOf _ CoreM := MonadAlwaysExcept.except
  let res? ← EIO.toBaseIO <| Core.CoreM.run (ctx := { fileName := irFile, fileMap := default, options := opts })
      (s := { env }) try
    let decls := postponedCompileDeclsExt.getModuleEntries env modIdx
      |>.filter fun e => !e.declNames.any elabNames.contains
    -- Load postponed decls and iterate over them, removing each entry to avoid infinite recursion.
    -- NOTE: `decls` is in the original order of declarations so initializing and managing the
    -- extension would not be necessary for that, we could just leave it empty. However, there are
    -- cases like a `[csimp]` replacement being defined below the original function in the same file
    -- where allowing `LCNF.main` to reorder compilation based on dependencies seems to be the
    -- simpler solution (as we may make the csimp replacement before the replacement has been
    -- compiled).
    modifyEnv (postponedCompileDeclsExt.setState · (decls.foldl (fun s e => e.declNames.foldl (·.insert · e) s) {}))
    for decl in decls do
      for decl in decl.declNames do
        try
          resumeCompilation decl (← getOptions)
        finally
          addTraceAsMessages
      for msg in (← Core.getAndEmptyMessageLog).unreported do
        IO.eprintln (← msg.toString)
  catch e =>
    unless e.isInterrupt do
      logError e.toMessageData

  let .ok (_, s) := res? | unreachable!
  let mut env := s.env

  for msg in s.messages.unreported do
    IO.eprintln (← msg.toString)

  if s.messages.hasErrors then
   return 1

  -- The code emitted as it is was not compiled again (`elabCodegenExt`)
  let order := (declOrderExt.getState env).1
  let again := (order.take (order.length - elabOrderLen)).filter elabNames.contains
  unless again.isEmpty do
    for n in again.eraseDups do
      IO.eprintln s!"error: `leanir` compiled `{n}` (module `{modName}`) again, which the module \
        compiled during elaboration"
    return 1

  -- Emit the code in declaration order (`declSlotsExt`), as a module that does not postpone its code
  -- generation compiles each declaration at its declaration (the code compiled during elaboration was
  -- restored first, and `leanir` compiled the rest after it), but each after the declarations it
  -- reads: a deferred declaration reserved its slot at its public declaration, before the private
  -- declarations its supply reads, whose values native initialization must compute first
  env := declOrderExt.modifyState env fun (order, set) =>
    ((declarationOrder env order.reverse.toArray).foldl (fun l n => n :: l) [], set)

  -- The module's own entries of the compiler's extensions (`irCompilerExtNames`), from its
  -- `.olean.private`: with what `leanir` compiled, the `.ir` and `.ir.sig` then hold the module's
  -- complete compiler data at each level, as unsplit `lean` writes it into the `.olean` parts, and
  -- importers that load these files take those extensions from them (`ImportedModule.compilerData?`)
  env ← restoreCompilerEntries env modIdx

  -- Save, basing `.ir` on top of `.ir.sig`. The public view here is that of the module's exported
  -- `.olean`, which for a split module lacks the private file's declarations that the end of an
  -- unsplit file had in it (`.publicView` entries); the `.ir.sig` is exported against that view
  let publicView := elabEntries.filterMap fun | .publicView n => some n | _ => none
  let irSigFile := (irFile : System.FilePath).addExtension "sig"
  saveModuleDataParts (env.mainModule ++ `ir) #[
    (irSigFile, ← mkIRSigData env publicView privateConsts),
    (irFile, ← mkIRData env)]

  let .ok out ← IO.FS.Handle.mk c .write |>.toBaseIO
    | IO.eprintln s!"failed to create '{c}'"
      return 1
  profileitIO "C code generation" opts do
    let data ← Compiler.LCNF.emitC modName
      |>.toIO' { fileName := irFile, fileMap := default } { env }
    out.write data.toUTF8

  displayCumulativeProfilingTimes
  if printStats then
    env.displayStats
  return 0
