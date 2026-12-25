/-
Copyright (c) 2020 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura, Sebastian Ullrich
-/
module

prelude
public import Lean.ScopedEnvExtension
public import Lean.Util.ModuleUsage.Kinds.Parser
import all Lean.ScopedEnvExtension  -- for `ScopedEnvExtension.getStateRaw`: `getEntries` records the `keyed` question
import Lean.Compiler.InitAttr
import Lean.Compiler.IR.CompilerM
import Lean.ExtraModUses
import Lean.Util.UsedByChecks

public section

/-!
A builder for attributes that are applied to declarations of a common type and
group them by the given attribute argument (an arbitrary `Name`, currently).
Also creates a second "builtin" attribute used for bootstrapping, which saves
the applied declarations in an `IO.Ref` instead of an environment extension.

Used to register elaborators, macros, tactics, and delaborators.
-/

namespace Lean
namespace KeyedDeclsAttribute

-- could be a parameter as well, but right now it's all names
abbrev Key := Name

def evalIdentKey (stx : Syntax) : AttrM Key := do
  let stx ← Attribute.Builtin.getIdent stx
  let kind := stx.getId
  if (← getEnv).contains kind then
    recordExtraModUseFromDecl (isMeta := false) kind
    if (← Elab.getInfoState).enabled then
      Elab.addConstInfo stx kind none
  pure kind

/--
`KeyedDeclsAttribute` definition.

 Important: `mkConst valueTypeName` and `γ` must be definitionally equal. -/
structure Def (γ : Type) where
  /-- Builtin attribute name, if any (e.g., `builtin_term_elab) -/
  builtinName   : Name := Name.anonymous
  /-- Attribute name (e.g., `term_elab) -/
  name          : Name
  /-- Attribute description -/
  descr         : String
  valueTypeName : Name
  /-- Convert `Syntax` into a `Key`, the default implementation expects an identifier. -/
  evalKey (builtin : Bool) (stx : Syntax) : AttrM Key := evalIdentKey stx
  onAdded (builtin : Bool) (declName : Name) (key : Key) : AttrM Unit := pure ()
  deriving Inhabited

structure OLeanEntry where
  key      : Key
  /-- Name of a declaration stored in the environment which has type `mkConst Def.valueTypeName`. -/
  declName : Name
  deriving Inhabited

structure AttributeEntry (γ : Type) extends OLeanEntry where
  isBuiltin : Bool
  /-- Recall that we cannot store `γ` into .olean files because it is a closure.
     Given `OLeanEntry.declName`, we convert it into a `γ` by using the unsafe function `evalConstCheck`. -/
  value : γ

abbrev Table (γ : Type) := SMap Key (List (AttributeEntry γ))

structure ExtensionState (γ : Type) where
  newEntries : List OLeanEntry := []
  table      : Table γ := {}
  declNames  : PHashSet Name := {}
  erased     : PHashSet Name := {}
  /-- Per key, each imported module with entries under it, in import order, with its declarations in its entry order:
  what the usage writer answers the `keyed` question from (C1 row 28), filled by the import (`ExtensionState.index`)
  while reads are recorded. -/
  imported   : PersistentHashMap Key (Array (Nat × Array Name)) := {}
  deriving Inhabited

abbrev Extension (γ : Type) := ScopedEnvExtension OLeanEntry (AttributeEntry γ) (ExtensionState γ)

end KeyedDeclsAttribute

structure KeyedDeclsAttribute (γ : Type) where
  defn : KeyedDeclsAttribute.Def γ
  -- imported/builtin instances
  tableRef : IO.Ref (KeyedDeclsAttribute.Table γ)
  -- instances from current module
  ext : KeyedDeclsAttribute.Extension γ
  deriving Nonempty

namespace KeyedDeclsAttribute

private def Table.insert (table : Table γ) (v : AttributeEntry γ) : Table γ :=
  match table.find? v.key with
  | some vs => SMap.insert table v.key (v::vs)
  | none    => SMap.insert table v.key [v]

def ExtensionState.insert (s : ExtensionState γ) (v : AttributeEntry γ) :  ExtensionState γ := { s with
  table      := s.table.insert v
  newEntries := v.toOLeanEntry :: s.newEntries
  declNames  := s.declNames.insert v.declName
  erased     := s.erased.erase v.declName
}

/-- `s` with imported module `mod`'s entry `v` in its import index (`ExtensionState.imported`). -/
def ExtensionState.index (s : ExtensionState γ) (mod : Nat) (v : AttributeEntry γ) : ExtensionState γ :=
  let rows := (s.imported.find? v.key).getD #[]
  let rows := match rows.back? with
    | some (m, ds) => if m == mod then rows.pop.push (m, ds.push v.declName) else rows.push (mod, #[v.declName])
    | Option.none => rows.push (mod, #[v.declName])
  { s with imported := s.imported.insert v.key rows }

def addBuiltin (attr : KeyedDeclsAttribute γ) (key : Key) (declName : Name) (value : γ) : IO Unit :=
  attr.tableRef.modify fun m => m.insert { key, declName, value, isBuiltin := true }

def mkStateOfTable (table : Table γ) : ExtensionState γ := {
  table
  declNames := table.fold (init := {}) fun s _ es => es.foldl (init := s) fun s e => s.insert e.declName
}

def ExtensionState.erase (s : ExtensionState γ) (attrName : Name) (declName : Name) : CoreM (ExtensionState γ) := do
  unless s.declNames.contains declName do
    throwError "Cannot erase attribute `{attrName}`: `{.ofConstName declName}` does not have this attribute"
  return { s with erased := s.erased.insert declName, declNames := s.declNames.erase declName }

/--
A keyed attribute table as the usage writers read it: its import index and the module's own entries (`init` registers
each table it builds, with closures it builds itself).
-/
structure UsageTable where
  /-- The table's extension name, which `keyed` questions name (C1 row 28). -/
  name : Name
  /-- Per key, each imported module with entries under it, in import order, with its declarations in its entry order
  (`ExtensionState.imported`). -/
  imported : Environment → Key → Array (Nat × Array Name)
  /-- The module's own exported global entries, in its entry order. -/
  own : Environment → Array OLeanEntry

private builtin_initialize usageTablesRef : IO.Ref (Array UsageTable) ← IO.mkRef #[]

/-- The keyed attribute tables `init` built in this process. -/
def usageTables : IO (Array UsageTable) := usageTablesRef.get

/-- Mints this module's toolchain mark (`toolchainMark`), once, while the toolchain initializes. Named, so that the
sealed-data census and `Lean.sealedDataReaders` list it by a stable name (LINUX-2693). -/
private def mintMark : IO (Option ToolchainMark) := mintToolchainMark

/-- This module's toolchain mark (`ToolchainMark`), minted while the toolchain initializes: `init` builds the import
callback, the indexer and the readers of every table it registers, a library's included, so it passes it. -/
@[builtin_init mintMark] private opaque toolchainMark : Option ToolchainMark

/-- The answer to a `keyed` question of `table` and `key` in `env` (C1 row 28), from the import index of the table of
`tables` (`usageTables`) of that name: the imported modules with entries under the key, in import order, each with its
declarations; `none` when none of `tables` is `table`. `moduleName i` names imported module `i`. -/
def UsageTable.answer? (tables : Array UsageTable) (env : Environment) (moduleName : Nat → Name) (table key : Name) :
    Option ModuleUsage.Digest := do
  let t ← tables.find? (·.name == table)
  return ModuleUsage.Answer.ordered <| (t.imported env key).map fun (m, ds) =>
    (moduleName m, ModuleUsage.Answer.keyedItem ds)

/-- The `keyed` rows (C2 section 28) of table `table` from its entries `entries` in a module's entry order: per key, the
declarations under it in that order (`ModuleUsage.Answer.keyedItem`), sorted by key. -/
def UsageTable.rowsOf (table : Name) (entries : Array OLeanEntry) : Array (Name × Name × ModuleUsage.Digest) :=
  (ModuleUsage.groupByKey (entries.map fun e => (e.key, e.declName)) Name.quickLt).map fun (k, ds) =>
    (table, k, ModuleUsage.Answer.keyedItem ds)

/-- The module's `keyed` rows of every table of `tables`, from its own exported global entries, sorted by table and
key. -/
def UsageTable.ownRows (tables : Array UsageTable) (env : Environment) : Array (Name × Name × ModuleUsage.Digest) :=
  (tables.foldl (init := #[]) fun rows t => rows ++ UsageTable.rowsOf t.name (t.own env)).qsort fun a b =>
    ModuleUsage.namePairLt (a.1, a.2.1) (b.1, b.2.1)

/-- safety: requires that `mkConst df.valueTypeName _` and `γ` are definitionally equal. -/
protected unsafe def init {γ} (df : Def γ) (attrDeclName : Name := by exact decl_name%) : IO (KeyedDeclsAttribute γ) := do
  let tableRef ← IO.mkRef ({} : Table γ)
  -- the import callback evaluates each entry's declaration, which `find?` and the interpreter record, and reads nothing
  -- else (`recordedImport`)
  let ext : Extension γ ← registerScopedEnvExtensionWithPolicy (mark? := toolchainMark)
      (usagePolicy := { «scoped» := true, recordedImport := true }) {
    name         := attrDeclName
    mkInitial    := return mkStateOfTable (← tableRef.get)
    ofOLeanEntry := fun _ entry => do
      let ctx ← read
      match ctx.env.evalConstCheck γ ctx.opts df.valueTypeName entry.declName with
      | Except.ok f     => return { toOLeanEntry := entry, value := f, isBuiltin := false }
      | Except.error ex => throw (IO.userError ex)
    addEntry     := fun s e => s.insert e
    toOLeanEntry := (·.toOLeanEntry)
  }
  ext.registerImportIndexer (mark? := toolchainMark) fun s mod e => s.index mod e
  usageTablesRef.modify (·.push {
    name := attrDeclName
    imported := fun env key => (ext.getStateRaw env).imported.findD key #[]
    own := fun env => ext.ownGlobalEntriesRaw env })
  unless df.builtinName.isAnonymous do
    registerBuiltinAttribute {
      ref   := attrDeclName
      name  := df.builtinName
      descr := "(builtin) " ++ df.descr
      add   := fun declName stx kind => do
        unless kind == AttributeKind.global do throwAttrMustBeGlobal df.builtinName kind
        let key ← df.evalKey true stx
        let decl ← getConstInfo declName
        let throwUnexpectedType :=
          throwAttrDeclNotOfExpectedType df.builtinName declName decl.type (mkConst df.valueTypeName)
        match decl.type with
        | Expr.const c _ =>
          if c != df.valueTypeName then throwUnexpectedType
          else
            /- builtin_initialize @addBuiltin $(mkConst valueTypeName) $(mkConst attrDeclName) $(key) $(declName) $(mkConst declName) -/
            let val := mkAppN (mkConst ``addBuiltin) #[mkConst df.valueTypeName, mkConst attrDeclName, toExpr key, toExpr declName, mkConst declName]
            declareBuiltin declName val
            df.onAdded true declName key
        | _ => throwUnexpectedType
      applicationTime := AttributeApplicationTime.afterCompilation
    }
  registerBuiltinAttribute {
    ref             := attrDeclName
    name            := df.name
    descr           := df.descr
    erase           := fun declName => do
      let s := ext.getState (← getEnv)
      let s ← s.erase df.name declName
      modifyEnv fun env => ext.modifyState env fun _ => s
    add             := fun declName stx attrKind => do
      ensureAttrDeclIsMeta attrDeclName declName attrKind
      let key ← df.evalKey false stx
      match IR.getSorryDep (← getEnv) declName with
      | none =>
        let val ← evalConstCheck γ df.valueTypeName declName
        ext.add { key := key, declName := declName, value := val, isBuiltin := true } attrKind
        df.onAdded false declName key
      | _ =>
        -- If the declaration contains `sorry`, we skip `evalConstCheck` to avoid unnecessary bizarre error message
        pure ()
    applicationTime := AttributeApplicationTime.afterCompilation
  }
  pure { defn := df, tableRef := tableRef, ext := ext }

/-- Retrieve entries tagged with `[attr key]` or `[builtinAttr key]`. Records the `keyed` question of the table and
`key` (C1 row 28). -/
def getEntries {γ} (attr : KeyedDeclsAttribute γ) (env : Environment) (key : Name) : List (AttributeEntry γ) :=
  if attr.ext.refused then EnvExtension.refuseDescriptor attr.ext.ext.name [] else
  let s := attr.ext.getStateRaw env
  -- usage selector: loaded
  let attrs := noteUsageKeyed attr.ext.ext.name key (s.table.findD key [])
  if s.erased.isEmpty then
    attrs
  else
    attrs.filter fun attr => !s.erased.contains attr.declName

/-- Retrieve values tagged with `[attr key]` or `[builtinAttr key]`. -/
def getValues {γ} (attr : KeyedDeclsAttribute γ) (env : Environment) (key : Name) : List γ :=
  (getEntries attr env key).map AttributeEntry.value

end KeyedDeclsAttribute

end Lean
