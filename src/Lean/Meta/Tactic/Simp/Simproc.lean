/-
Copyright (c) 2023 Amazon.com, Inc. or its affiliates. All Rights Reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura
-/
module

prelude
public import Lean.Compiler.InitAttr
public import Lean.Meta.Tactic.Simp.Types
import Lean.Util.UsedByChecks
import Lean.Util.ModuleUsage.TreeRegistry
public import Lean.Util.ModuleUsage.Index

public section

namespace Lean.Meta.Simp

/--
Builtin simproc declaration extension state.

It contains:
- The discrimination tree keys for each simproc (including symbolic evaluation procedures) name.
- The actual procedure associated with a name.
-/
structure BuiltinSimprocs where
  keys  : Std.HashMap Name (Array SimpTheoremKey) := {}
  procs : Std.HashMap Name (Sum Simproc DSimproc) := {}
  deriving Inhabited

/--
This global reference is populated using the command `builtin_simproc_pattern%`.

This reference is then used to process the attributes `builtin_simproc` and `builtin_sevalproc`.
Both attributes need the keys and the actual procedure registered using the command `builtin_simproc_pattern%`.
-/
builtin_initialize builtinSimprocDeclsRef : IO.Ref BuiltinSimprocs ← IO.mkRef {}

structure SimprocDecl where
  declName : Name
  keys     : Array SimpTheoremKey
  deriving Inhabited

structure SimprocDeclExtState where
  builtin    : Std.HashMap Name (Array SimpTheoremKey)
  newEntries : PHashMap Name (Array SimpTheoremKey) := {}
  deriving Inhabited

def SimprocDecl.lt (decl₁ decl₂ : SimprocDecl) : Bool :=
  Name.quickLt decl₁.declName decl₂.declName

builtin_initialize simprocDeclExt : PersistentEnvExtension SimprocDecl SimprocDecl SimprocDeclExtState ←
  registerPersistentEnvExtensionWithPolicy (usagePolicy := { stateImports := false, pureImport := some true }) {
    mkInitial       := return { builtin := (← builtinSimprocDeclsRef.get).keys }
    addImportedFn   := fun _ => return { builtin := (← builtinSimprocDeclsRef.get).keys }
    addEntryFn      := fun s d => { s with newEntries := s.newEntries.insert d.declName d.keys }
    exportEntriesFn := fun s =>
      let result := s.newEntries.foldl (init := #[]) fun result declName keys => result.push { declName, keys }
      result.qsort SimprocDecl.lt
  }

def getSimprocDeclKeys? (declName : Name) : CoreM (Option (Array SimpTheoremKey)) := do
  let env ← getEnv
  let keys? ← match env.getModuleIdxFor? declName with
    | some modIdx => do
      let some decl := (simprocDeclExt.getModuleEntries env modIdx).binSearch { declName, keys := #[] } SimprocDecl.lt
        | pure none
      pure (some decl.keys)
    | none        => pure ((simprocDeclExt.getState env).newEntries.find? declName)
  if let some keys := keys? then
    return some keys
  else
    return (simprocDeclExt.getState env).builtin[declName]?

def isBuiltinSimproc (declName : Name) : CoreM Bool := do
  let s := simprocDeclExt.getState (← getEnv)
  return s.builtin.contains declName

def isSimproc (declName : Name) : CoreM Bool :=
  return (← getSimprocDeclKeys? declName).isSome

/--
Given a declaration name `declName`, store the discrimination tree keys and the actual procedure.

This method is invoked by the command `builtin_simproc_pattern%` elaborator.
-/
def registerBuiltinSimprocCore (declName : Name) (key : Array SimpTheoremKey) (proc : Sum Simproc DSimproc) : IO Unit := do
  unless (← initializing) do
    throw (IO.userError s!"Invalid builtin simproc declaration: It can only be registered during initialization")
  if (← builtinSimprocDeclsRef.get).keys.contains declName then
    throw (IO.userError s!"Invalid builtin simproc declaration `{privateToUserName declName}`: This builtin simproc has already been declared")
  builtinSimprocDeclsRef.modify fun { keys, procs } =>
    { keys := keys.insert declName key, procs := procs.insert declName proc }

def registerBuiltinSimproc (declName : Name) (key : Array SimpTheoremKey) (proc : Simproc) : IO Unit := do
  registerBuiltinSimprocCore declName key (.inl proc)

def registerBuiltinDSimproc (declName : Name) (key : Array SimpTheoremKey) (proc : DSimproc) : IO Unit := do
  registerBuiltinSimprocCore declName key (.inr proc)

def registerSimproc (declName : Name) (keys : Array SimpTheoremKey) : CoreM Unit := do
  let env ← getEnv
  unless (env.getModuleIdxFor? declName).isNone do
    throwError "Invalid simproc declaration `{.ofConstName declName}`: This function is declared in an imported module"
  if (← isSimproc declName) then
    throwError "Invalid simproc declaration `{.ofConstName declName}`: This simproc has already been declared"
  modifyEnv fun env => simprocDeclExt.modifyState env fun s => { s with newEntries := s.newEntries.insert declName keys }

instance : BEq SimprocEntry where
  beq e₁ e₂ := e₁.declName == e₂.declName

instance : ToFormat SimprocEntry where
  format e := format e.declName

def Simprocs.erase (s : Simprocs) (declName : Name) : Simprocs :=
  { s with erased := s.erased.insert declName, simprocNames := s.simprocNames.erase declName }

/-- Builtin simprocs. -/
builtin_initialize builtinSimprocsRef : IO.Ref Simprocs ← IO.mkRef {}

/-- Builtin symbolic evaluation procedures. -/
builtin_initialize builtinSEvalprocsRef : IO.Ref Simprocs ← IO.mkRef {}

-- A plugin or an imported module that writes these tables after the toolchain's registrations are sealed (for
-- instance replacing a builtin simproc's code through `addSimprocBuiltinAttr`) makes every keyed read fall back
-- (`Lean.registerSealedRef`, `ModuleUsage.libraryObserver`): the builtin roots (`lean --usage-builtin-roots`) are the
-- toolchain's only while no such write ran.
builtin_initialize
  registerSealedRef builtinSimprocDeclsRef
  registerSealedRef builtinSimprocsRef
  registerSealedRef builtinSEvalprocsRef

abbrev SimprocExtension := ScopedEnvExtension SimprocOLeanEntry SimprocEntry Simprocs

/-- The procedure that the declaration `declName` evaluates to in `env`, or the error `getSimprocFromDecl` throws. -/
unsafe def evalSimprocDecl (env : Environment) (opts : Options) (declName : Name) :
    Except String (Sum Simproc DSimproc) :=
  match env.find? declName with
  | none      => throw ("Unknown constant `" ++ toString declName ++ "`")
  | some info =>
    match info.type with
    | .const ``Simproc _ => .inl <$> env.evalConst Simproc opts declName
    | .const ``DSimproc _ => .inr <$> env.evalConst DSimproc opts declName
    | _ => throw s!"Simproc `{privateToUserName declName}` has an unexpected type: Expected `Simproc` or `DSimproc`, but found `{info.type}`"

unsafe def getSimprocFromDeclImpl (declName : Name) : ImportM (Sum Simproc DSimproc) := do
  let ctx ← read
  IO.ofExcept (evalSimprocDecl ctx.env ctx.opts declName)

@[implemented_by getSimprocFromDeclImpl]
opaque getSimprocFromDecl (declName: Name) : ImportM (Sum Simproc DSimproc)

def toSimprocEntry (e : SimprocOLeanEntry) : ImportM SimprocEntry := do
  return { toSimprocOLeanEntry := e, proc := (← getSimprocFromDecl e.declName) }

/--
The entry the import of a toolchain set makes of `e` (`mkSimprocExt`). Unlike `toSimprocEntry` it reads and evaluates
nothing, so it throws nothing: the declaration is looked up and its code evaluated where simp first runs the entry
(`SimprocEntry.lazy?`, `SimprocEntry.getProc`), and an error `toSimprocEntry` would throw at the import is thrown
there. Simp records the read of the declaration for each candidate it tries, before it runs any
(`noteSimprocTried`), so the import callback is pure (`ImportReadPolicy.pureImport`).
-/
unsafe def toSimprocEntryLazyImpl (e : SimprocOLeanEntry) : ImportM SimprocEntry := do
  let ctx ← read
  let t : Thunk (Except String (Sum Simproc DSimproc)) := .mk fun _ => evalSimprocDecl ctx.env ctx.opts e.declName
  let run : Simproc := fun x => do
    match t.get with
    | .ok (.inl p) => p x
    | .ok (.inr p) => return (← p x).toStep
    | .error err => throwError err
  return { toSimprocOLeanEntry := e, proc := .inl run, lazy? := some t }

@[implemented_by toSimprocEntryLazyImpl]
opaque toSimprocEntryLazy (e : SimprocOLeanEntry) : ImportM SimprocEntry

def eraseSimprocAttr (ext : SimprocExtension) (declName : Name) : AttrM Unit := do
  let s := ext.getState (← getEnv)
  unless s.simprocNames.contains declName do
    throwError "`{.ofConstName declName}` does not have a [simproc] attribute"
  modifyEnv fun env => ext.modifyState env fun s => s.erase declName

def addSimprocAttrCore (ext : SimprocExtension) (declName : Name) (kind : AttributeKind) (post : Bool) : CoreM Unit := do
  let proc ← getSimprocFromDecl declName
  let some keys ← getSimprocDeclKeys? declName |
    throwError "Invalid `[simproc]` attribute: `{.ofConstName declName}` is not a simproc"
  ext.add { declName, post, keys, proc } kind

def Simprocs.addCore (s : Simprocs) (keys : Array SimpTheoremKey) (declName : Name) (post : Bool) (proc : Sum Simproc DSimproc)
    (lazy? : Option (Thunk (Except String (Sum Simproc DSimproc))) := none) : Simprocs :=
  let s := { s with simprocNames := s.simprocNames.insert declName, erased := s.erased.erase declName }
  if post then
    { s with post := s.post.insertKeyValue keys { declName, keys, post, proc, lazy? } }
  else
    { s with pre := s.pre.insertKeyValue keys { declName, keys, post, proc, lazy? } }

/--
Implements attributes `builtin_simproc` and `builtin_sevalproc`.
-/
def addSimprocBuiltinAttrCore (ref : IO.Ref Simprocs) (declName : Name) (post : Bool) (proc : Sum Simproc DSimproc) : IO Unit := do
  let some keys := (← builtinSimprocDeclsRef.get).keys[declName]? |
    throw (IO.userError s!"Invalid `[builtin_simproc]` attribute: `{privateToUserName declName}` is not a builtin simproc")
  -- After the toolchain's registrations are sealed, this installs a plugin's or a library's code under a builtin name,
  -- which the simp tactic runs where it reads the simp set by key (`ModuleUsage.noteLibraryObserver`).
  ModuleUsage.noteLibraryObserver
  ref.modify fun s => s.addCore keys declName post proc

def addSimprocBuiltinAttr (declName : Name) (post : Bool) (proc : Sum Simproc DSimproc) : IO Unit :=
  addSimprocBuiltinAttrCore builtinSimprocsRef declName post proc

def addSEvalprocBuiltinAttr (declName : Name) (post : Bool) (proc : Sum Simproc DSimproc) : IO Unit :=
  addSimprocBuiltinAttrCore builtinSEvalprocsRef declName post proc

def Simprocs.add (s : Simprocs) (declName : Name) (post : Bool) : CoreM Simprocs := do
  let proc ←
    try
      getSimprocFromDecl declName
    catch e =>
      if (← isBuiltinSimproc declName) then
        let some proc := (← builtinSimprocDeclsRef.get).procs[declName]?
          | throwError "Invalid `[simproc]` attribute: `{.ofConstName declName}` is not a simproc"
        pure proc
      else
        throw e
  let some keys ← getSimprocDeclKeys? declName |
    throwError "Invalid `[simproc]` attribute: `{.ofConstName declName}` is not a simproc"
  return s.addCore keys declName post proc

/--
Applies `s` to `e` after peeling off `numExtraArgs` trailing arguments, and re-applies them to the
result. This is how a simproc keyed on `f a b` fires on the over-application `f a b c`.

`numExtraArgs` must be the number `getMatchWithExtra` returned for `e` itself; a number obtained for
a different expression may exceed the number of arguments `e` has.
-/
def SimprocEntry.try (s : SimprocEntry) (numExtraArgs : Nat) (e : Expr) : SimpM Step := do
  let mut extraArgs := #[]
  let mut e := e
  for _ in *...numExtraArgs do
    extraArgs := extraArgs.push e.appArg!
    e := e.appFn!
  extraArgs := extraArgs.reverse
  match s.proc with
  | .inl proc =>
    let s ← proc e
    s.addExtraArgs extraArgs
  | .inr proc =>
    let s ← proc e
    s.toStep.addExtraArgs extraArgs

/--
The procedure of `s`: `proc`, or for an entry an import made lazily (`lazy?`), the one its declaration evaluates to,
evaluated at the first call. An error evaluating it is thrown here.
-/
def SimprocEntry.getProc (s : SimprocEntry) : MetaM (Sum Simproc DSimproc) :=
  match s.lazy? with
  | none => return s.proc
  | some t => match t.get with
    | .ok p => return p
    | .error err => throwError err

/-- Similar to `try`, but only consider `DSimproc` case. That is, if `s.proc` is a `Simproc`, treat it as a `.continue`. -/
def SimprocEntry.tryD (s : SimprocEntry) (numExtraArgs : Nat) (e : Expr) : SimpM DStep := do
  let mut extraArgs := #[]
  let mut e := e
  for _ in *...numExtraArgs do
    extraArgs := extraArgs.push e.appArg!
    e := e.appFn!
  extraArgs := extraArgs.reverse
  match ← s.getProc with
  | .inl _ => return .continue
  | .inr proc => return (← proc e).addExtraArgs extraArgs

/--
Records each candidate in `cs` from position `i` as returned by a retrieval on the tree `tree` (`noteTreeReturned`,
for the self-check of reads by key), and each one that `erased` does not hold as a simproc that runs
(`noteSimprocTried`): its code decides the step even when it declines, and may read the simp context. The candidates
after the one that rewrites are recorded too, which only makes the usage data select more. Called once per retrieval
(`simprocCore`, `dsimprocCore`), so their loops stay the stock code with the stock cell reuse; it allocates nothing.
-/
@[noinline] private partial def noteSimprocsTried (tree : UInt64) (erased : @& PHashSet Name) (i : Nat)
    (cs : Array (SimprocEntry × Nat)) : Array (SimprocEntry × Nat) :=
  if h : i < cs.size then
    let n := cs[i].1.declName
    -- usage precision: exact
    -- usage selector: loaded
    let cs := noteTreeReturned tree n cs
    let cs := if erased.contains n then cs else noteSimprocTried n cs
    noteSimprocsTried tree erased (i + 1) cs
  else
    cs

/--
Runs the applicable simprocs in `s` on `e`, and returns as soon as one of them rewrites `e`.

We must not keep going with the remaining candidates: they were selected for `e`, and the number of
extra arguments recorded for each of them only makes sense for `e`. The simplifier looks up
candidates afresh when it revisits the rewritten expression.

`usageTree` is the tree `s` is (`Lean.usageTreeId`: a simproc set's `pre` or `post` trie, `0` for a set built in this
module): the usage data records each index query with it (LINUX-4034).
-/
def simprocCore (post : Bool) (s : SimprocTree) (erased : PHashSet Name) (e : Expr) (usageTree : UInt64 := 0) :
    SimpM Step := do
  let candidates ← withSimpIndexConfig <| s.getMatchWithExtraIn e usageTree
  let candidates := noteSimprocsTried usageTree erased 0 candidates
  if candidates.isEmpty then
    let tag := if post then "post" else "pre"
    trace[Debug.Meta.Tactic.simp] "no {tag}-simprocs found for {e}"
    return .continue
  else
    for (simprocEntry, numExtraArgs) in candidates do
      unless erased.contains simprocEntry.declName do
        let step ← simprocEntry.try numExtraArgs e
        match step with
        | .visit r | .done r | .continue (some r) =>
          trace[Debug.Meta.Tactic.simp] "simproc result {e} => {r.expr}"
          recordSimpTheorem (.decl simprocEntry.declName post)
          return step
        | .continue none =>
          pure ()
    return .continue

/-- Similar to `simprocCore`, but for `DSimproc`s. -/
def dsimprocCore (post : Bool) (s : SimprocTree) (erased : PHashSet Name) (e : Expr) (usageTree : UInt64 := 0) :
    SimpM DStep := do
  let candidates ← withSimpIndexConfig <| s.getMatchWithExtraIn e usageTree
  let candidates := noteSimprocsTried usageTree erased 0 candidates
  if candidates.isEmpty then
    let tag := if post then "post" else "pre"
    trace[Debug.Meta.Tactic.simp] "no {tag}-simprocs found for {e}"
    return .continue
  else
    for (simprocEntry, numExtraArgs) in candidates do
      unless erased.contains simprocEntry.declName do
        let step ← simprocEntry.tryD numExtraArgs e
        match step with
        | .visit eNew | .done eNew | .continue (some eNew) =>
          trace[Debug.Meta.Tactic.simp] "simproc result {e} => {eNew}"
          recordSimpTheorem (.decl simprocEntry.declName post)
          return step
        | .continue none =>
          pure ()
    return .continue

abbrev SimprocsArray := Array Simprocs

def SimprocsArray.add (ss : SimprocsArray) (declName : Name) (post : Bool) : CoreM SimprocsArray :=
  if ss.isEmpty then
    let s : Simprocs := {}
    return #[ (← s.add declName post) ]
  else
    ss.modifyM 0 fun s => s.add declName post

def SimprocsArray.erase (ss : SimprocsArray) (declName : Name) : SimprocsArray :=
  ss.map fun s => s.erase declName

def SimprocsArray.isErased (ss : SimprocsArray) (declName : Name) : Bool :=
  -- usage precision: exact
  -- usage selector: loaded
  noteTreeName declName (ss.any fun s => s.erased.contains declName)

def simprocArrayCore (post : Bool) (ss : SimprocsArray) (e : Expr) : SimpM Step := do
  let mut found := false
  let mut e  := e
  let mut proof? : Option Expr := none
  let mut cache := true
  for s in ss do
    match (← simprocCore (post := post) (if post then s.post else s.pre) s.erased e
        (usageTree := usageTreeId s.usageTree (if post then 1 else 0))) with
    | .visit r => return .visit (← mkEqTransOptProofResult proof? cache r)
    | .done r =>  return .done (← mkEqTransOptProofResult proof? cache r)
    | .continue none => pure ()
    | .continue (some r) =>
      e := r.expr
      proof? ← mkEqTrans? proof? r.proof?
      cache := cache && r.cache
      found := true
  if found then
    return .continue (some { expr := e, proof? })
  else
    return .continue

def dsimprocArrayCore (post : Bool) (ss : SimprocsArray) (e : Expr) : SimpM DStep := do
  let mut found := false
  let mut e  := e
  for s in ss do
    match (← dsimprocCore (post := post) (if post then s.post else s.pre) s.erased e
        (usageTree := usageTreeId s.usageTree (if post then 1 else 0))) with
    | .visit eNew => return .visit eNew
    | .done eNew =>  return .done eNew
    | .continue none => pure ()
    | .continue (some eNew) =>
      e := eNew
      found := true
  if found then
    return .continue (some e)
  else
    return .continue

register_builtin_option simprocs : Bool := {
  defValue := true
  descr    := "Enable/disable `simproc`s (simplification procedures)."
}

def userPreSimprocs (s : SimprocsArray) : Simproc := fun e => do
  unless simprocs.get (← getOptions) do return .continue
  simprocArrayCore (post := false) s e

def userPostSimprocs (s : SimprocsArray) : Simproc := fun e => do
  unless simprocs.get (← getOptions) do return .continue
  simprocArrayCore (post := true) s e

def userPreDSimprocs (s : SimprocsArray) : DSimproc := fun e => do
  unless simprocs.get (← getOptions) do return .continue
  dsimprocArrayCore (post := false) s e

def userPostDSimprocs (s : SimprocsArray) : DSimproc := fun e => do
  unless simprocs.get (← getOptions) do return .continue
  dsimprocArrayCore (post := true) s e

-- MUTANT (s5a-mutant-libset-pure, never merged): this module's toolchain mark, minted at its initialization and passed
-- for every simproc set, so that a set a library registers keeps `pureImport`
private def mintMark : IO (Option ToolchainMark) := mintToolchainMark
@[builtin_init mintMark] private opaque toolchainMark : Option ToolchainMark

def mkSimprocExt (name : Name := by exact decl_name%) (ref? : Option (IO.Ref Simprocs)) : IO SimprocExtension := do
  ModuleUsage.registerIndexedExtension { name, tries := #[0, 1], family := 2 }
  -- a set registered after the seal that starts from a table holds entries no builtin-roots file lists, and that the
  -- registering library's code chose: its keyed reads cannot stand (`ModuleUsage.noteLibraryObserver`; nothing before
  -- the seal, when the toolchain registers its own sets)
  if ref?.isSome then ModuleUsage.noteLibraryObserver
  -- A set the toolchain registers imports its entries lazily (`toSimprocEntryLazy`), so its import callback is pure. A
  -- set a library registers keeps the eager import, whose errors on an entry fail the import, and the strict policy
  -- that records it (`ToolchainMark`): laziness there would buy no precision.
  -- MUTANT (s5a-mutant-libset-pure, never merged): every set is treated as the toolchain's
  let lazy := true
  registerScopedEnvExtensionWithPolicy (usagePolicy := { pureImport := some lazy }) (mark? := toolchainMark) {
    name          := name
    -- the tag the usage data records this set's queries with, kept by every update of the state (LINUX-4034)
    mkInitial     :=
      if let some ref := ref? then
        return { (← ref.get) with usageTree := usageTreeTag name }
      else
        return { usageTree := usageTreeTag name }
    ofOLeanEntry  := fun _ => if lazy then toSimprocEntryLazy else toSimprocEntry
    toOLeanEntry  := fun e => e.toSimprocOLeanEntry
    addEntry      := fun s e => s.addCore e.keys e.declName e.post e.proc e.lazy?
  }

def addSimprocAttr (attrName : Name) (ext : SimprocExtension) (declName : Name) (stx : Syntax) (attrKind : AttributeKind) : AttrM Unit := do
  ensureAttrDeclIsMeta attrName declName attrKind
  let go : MetaM Unit := do
    let post := if stx[1].isNone then true else stx[1][0].getKind == ``Lean.Parser.Tactic.simpPost
    addSimprocAttrCore ext declName attrKind post
  discard <| go.run {} {}

def mkSimprocAttr (attrName : Name) (attrDescr : String) (ext : SimprocExtension) (name : Name) : IO Unit := do
  registerBuiltinAttribute {
    ref   := name
    name  := attrName
    descr := attrDescr
    applicationTime := AttributeApplicationTime.afterCompilation
    add   := addSimprocAttr attrName ext
    erase := eraseSimprocAttr ext
  }

abbrev SimprocExtensionMap := Std.HashMap Name SimprocExtension

builtin_initialize simprocExtensionMapRef : IO.Ref SimprocExtensionMap ← IO.mkRef {}

def registerSimprocAttr (attrName : Name) (attrDescr : String) (ref? : Option (IO.Ref Simprocs))
    (name : Name := by exact decl_name%) : IO SimprocExtension := do
  let ext ← mkSimprocExt name ref?
  mkSimprocAttr attrName attrDescr ext name
  simprocExtensionMapRef.modify fun map => map.insert attrName ext
  return ext

builtin_initialize simprocExtension : SimprocExtension ← registerSimprocAttr `simprocAttr "Simplification procedure" (some builtinSimprocsRef)

builtin_initialize simprocSEvalExtension : SimprocExtension ← registerSimprocAttr `sevalprocAttr "Symbolic evaluator procedure" (some builtinSEvalprocsRef)

private def addBuiltin (declName : Name) (stx : Syntax) (addDeclName : Name) : AttrM Unit := do
  let go : MetaM Unit := do
    let post := if stx[1].isNone then true else stx[1][0].getKind == ``Lean.Parser.Tactic.simpPost
    let procExpr ← match (← getConstInfo declName).type with
      | .const ``Simproc _  => pure <| mkApp3 (mkConst ``Sum.inl [0, 0]) (mkConst ``Simproc) (mkConst ``DSimproc) (mkConst declName)
      | .const ``DSimproc _ => pure <| mkApp3 (mkConst ``Sum.inr [0, 0]) (mkConst ``Simproc) (mkConst ``DSimproc) (mkConst declName)
      | tp => throwError "Unexpected simproc type: Expected {.ofConstName ``Lean.Meta.Simp.Simproc} or {.ofConstName ``Lean.Meta.Simp.DSimproc}, \
                but `{.ofConstName declName}` has type{indentExpr tp}"
    let val := mkAppN (mkConst addDeclName) #[toExpr declName, toExpr post, procExpr]
    let initDeclName ← mkFreshUserName (declName ++ `declare)
    declareBuiltin initDeclName val
  go.run' {}

builtin_initialize
  registerBuiltinAttribute {
    ref             := by exact decl_name%
    name            := `simprocBuiltinAttr
    descr           := "Builtin simplification procedure"
    applicationTime := AttributeApplicationTime.afterCompilation
    erase           := fun _ => throwError "Not implemented yet, [-builtin_simproc]"
    add             := fun declName stx _ => addBuiltin declName stx ``addSimprocBuiltinAttr
  }

builtin_initialize
  registerBuiltinAttribute {
    ref             := by exact decl_name%
    name            := `sevalprocBuiltinAttr
    descr           := "Builtin symbolic evaluation procedure"
    applicationTime := AttributeApplicationTime.afterCompilation
    erase           := fun _ => throwError "Not implemented yet, [-builtin_sevalproc]"
    add             := fun declName stx _ => addBuiltin declName stx ``addSEvalprocBuiltinAttr
  }

def getSimprocs : CoreM Simprocs :=
  return simprocExtension.getState (← getEnv)

def getSEvalSimprocs : CoreM Simprocs :=
  return simprocSEvalExtension.getState (← getEnv)

def getSimprocExtensionCore? (attrName : Name) : IO (Option SimprocExtension) :=
  return (← simprocExtensionMapRef.get)[attrName]?

def simpAttrNameToSimprocAttrName (attrName : Name) : Name :=
  if attrName == `simp then `simprocAttr
  else if attrName == `seval then `sevalprocAttr
  else attrName.appendAfter "_proc"

/--
Try to retrieve the simproc set using the `simp` or `simproc` attribute names.
Recall that when we declare a `simp` set using `register_simp_attr`, an associated
`simproc` set is automatically created. We use the function `simpAttrNameToSimprocAttrName` to
find the `simproc` associated with the `simp` attribute.
-/
def getSimprocExtension? (simprocAttrNameOrsimpAttrName : Name)
    : IO (Option SimprocExtension) := do
  let some ext ← getSimprocExtensionCore? simprocAttrNameOrsimpAttrName
    | getSimprocExtensionCore? (simpAttrNameToSimprocAttrName simprocAttrNameOrsimpAttrName)
  return some ext

def SimprocExtension.getSimprocs (ext : SimprocExtension) : CoreM Simprocs :=
  return ext.getState (← getEnv)

/-! The simprocs' part of the usage data's `index` questions (C1 row 8, C2 `index`; S5a), as for simp sets
(`SimpTheorems.indexNameFacts`). -/

open ModuleUsage in
/-- The facts of name `n` that `s` holds, the answer of an `index` name question: whether it names a simproc of the
set and whether it is erased; `Digest.absent` when neither (R1). A builtin simproc's name is never asked: its facts
are the toolchain's. -/
def Simprocs.indexNameFacts (s : Simprocs) (n : Name) : Digest :=
  let named := s.simprocNames.contains n
  let erased := s.erased.contains n
  if !named && !erased then .absent else Answer.tagged "simprocFacts" (·.bool named |>.bool erased)

open ModuleUsage in
/-- The `index` row of a global simproc entry: its table (`0` pre, `1` post) and key path, then its declaration's
name; opaque when a key word cannot hold its path (an fvar key). -/
def SimprocOLeanEntry.indexRows (e : SimprocOLeanEntry) : Array (UInt8 × Array Name × Array UInt64) :=
  match indexPathWords? e.keys with
  | some (ws, ns) =>
    if e.keys.any (· matches .fvar ..) then #[(IndexRowKind.opaqueEntry, #[], #[])]
    else #[(IndexRowKind.simproc, ns.push e.declName, #[if e.post then 1 else 0] ++ ws)]
  | none => #[(IndexRowKind.opaqueEntry, #[], #[])]

open ModuleUsage in
/-- The simproc set the import builds from `rows`, in order (`Simprocs.addCore`, a procedure that declines in place of
the declaration's code, which the name facts never read). -/
def Simprocs.ofIndexRows (rows : Array IndexRow) : Except String Simprocs :=
  rows.foldlM (init := {}) fun s r => do
    unless r.kind == IndexRowKind.simproc do throw s!"row kind {r.kind} is no simproc row"
    let (keys, _, ni) ← decodeIndexPath r.words r.names 1 0
    let some declName := r.names[ni]? | throw "a simproc row lacks its declaration"
    let proc : DSimproc := fun _ => return .continue
    let post : Bool := r.words.getD 0 (0 : UInt64) == (1 : UInt64)
    return s.addCore keys declName post (.inr proc)

end Lean.Meta.Simp
