/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Data.NameMap.Basic
public import Lean.Declaration
public import Init.System.IO
import Init.Meta.Defs
import Lean.Util.FoldConsts
public section
namespace Lean

-- The recorders below that are new in this fork take any `Type u`, so that a generic function that wraps a value of
-- its own type parameter in one keeps the universe parameters it has without them (`ImportedConsts.foldlM`'s `σ`).
universe u

/-!
Process state the usage data reads (`runFrontend`, `ModuleUsage.writeUsage`). The references are private, and the
public functions only switch recording on, add to what is recorded, or read it, so code that a module runs while
it is elaborated cannot clear or switch off what its usage data will say.
-/

/-- Whether this process records usage: switched on by `runFrontend` when it will write an `.olean` and its
`.usage` (`--usage`), never off. Off in the language server, which writes neither. -/
private builtin_initialize usageRecordingRef : IO.Ref Bool ← IO.mkRef false
/-- Constants of every declaration given to `addDecl` in this process, including those elaborated in an
environment that is then discarded (`example`, `#eval`, `#guard`), and the names `recordUsedName` adds. -/
private builtin_initialize usedByChecksRef : IO.Ref NameSet ← IO.mkRef {}
/-- The keys looked up in the specialization cache while recording is on (`recordSpecLookup`), the latest first.
A `List`: the value of a persistent reference is never exclusive, so an `Array` push would copy every key recorded
before it. -/
private builtin_initialize specLookupsRef : IO.Ref (List Expr) ← IO.mkRef []

/-- Switches on the recording of resolved names (`noteResolved`), in `src/library/usage_digest.cpp`. -/
@[extern "lean_usage_enable_resolved"]
private opaque enableResolvedRecording : BaseIO Unit

/-- Switches usage recording on for the rest of the process. -/
def enableUsageRecording : BaseIO Unit := do
  usageRecordingRef.set true
  enableResolvedRecording

/-- Whether usage recording is on. -/
def usageRecordingEnabled : BaseIO Bool :=
  usageRecordingRef.get

/--
Runs `record a`, a recorder's update of the state that usage recording keeps, without counting what it allocates in
this thread's heartbeats (`IO.getNumHeartbeats`), as the imported-constant lookup caches do
(`src/library/const_cache.cpp`): a compile counts heartbeats against `maxHeartbeats`, and recording must not change
what it elaborates. Not inlined, with the record's work in the function `record`: inlined, the compiler hoisted the pure
part of a record (`declConstVals` in `recordDeclConsts`) above the counter read, where its allocations counted. Pass a
closed `record`, which the compiler allocates once, and its data as `a`.
-/
@[noinline] def recordUncounted {α : Type} (record : α → BaseIO Unit) (a : α) : BaseIO Unit := do
  let heartbeats ← IO.getNumHeartbeats
  record a
  IO.setNumHeartbeats heartbeats

/--
Records `n` as used when recording is on: names that reach the current module's compiled code or elaboration
without occurring in any of its terms, namely a specialization the specialization cache returns (possibly another
module's), the replacement of a `@[csimp]` theorem, and every declaration the IR interpreter resolves (called from
`src/library/ir_interpreter.cpp`, possibly on several threads).
-/
@[export lean_usage_record_used]
def recordUsedName (n : Name) : BaseIO Unit := do
  if (← usageRecordingRef.get) then recordUncounted (fun n => usedByChecksRef.modify (·.insert n)) n

/-- The names recorded as used so far. -/
def usedNames : BaseIO NameSet :=
  usedByChecksRef.get

/--
Records a lookup of `key` in the specialization cache when recording is on: whether an imported module provides
the key, and which one, decides whether the module's compile reuses another module's specialization or makes its
own, so the module's usage data records the key (`ModuleUsage.writeUsage`).
-/
def recordSpecLookup (key : Expr) : BaseIO Unit := do
  if (← usageRecordingRef.get) then recordUncounted (fun key => specLookupsRef.modify (key :: ·)) key

/-- The specialization-cache keys looked up so far (`recordSpecLookup`), in the order looked up. -/
def lookedUpSpecKeys : BaseIO (Array Expr) := do
  return (← specLookupsRef.get).toArray.reverse

/--
Returns `x`, recording `n` when usage recording is on as a name whose defining module was looked up
(`Environment.getModuleIdxFor?`, which wraps its answer in it), hits and misses alike. The names are kept in
`src/library/usage_digest.cpp`, where code can only add to them; the recording, which no result depends on, cannot be
optimized away.
-/
@[never_extract, extern "lean_usage_note_resolved"]
def noteResolved {α : Type} (n : @& Name) (x : α) : α := x

/-- Returns `x`, recording when usage recording is on that the defining module of every name was read at once
(`Environment.const2ModIdx`). -/
@[never_extract, extern "lean_usage_note_all_resolved"]
def noteAllResolved {α : Type} (x : α) : α := x

/-- The names recorded by `noteResolved` so far, in no particular order. -/
@[extern "lean_usage_resolved_names"]
opaque resolvedNames : BaseIO (Array Name)

/-- Whether `noteAllResolved` recorded a read. -/
@[extern "lean_usage_all_resolved"]
opaque allResolved : BaseIO Bool

-- The `never_extract` hooks below are public: importers inline their wrappers, and a private declaration's tags
-- are not exported, so an importer would extract `usageReadsEnabledNative ()` as a closed term computed once.
@[never_extract, extern "lean_usage_reads_enabled"]
def usageReadsEnabledNative (_ : Unit) : Bool := false

/-- Whether imported-read recording is on; always false in stage0, which has no imported-read
hooks or extension metadata. -/
@[inline, never_extract]
def usageReadsEnabled (_ : Unit) : Bool :=
  !Internal.isStage0 () && usageReadsEnabledNative ()

@[extern "lean_usage_enable_reads"]
private def enableUsageReadsNative : BaseIO Unit := pure ()

/-- Starts imported-read recording, before the imports load (`Elab.processHeaderCore`), so that the reads import-time
hooks make are recorded. Never switches it off. -/
@[inline] def enableUsageReads : BaseIO Unit :=
  unless Internal.isStage0 () do enableUsageReadsNative

@[never_extract, extern "lean_usage_note_found"]
def noteFoundNative {α : Type u} (n : @& Name) (x : α) : α := x

/-- Marks a declaration's kernel data as read, independently of term uses. -/
@[inline, never_extract]
def noteFound {α : Type u} (n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteFoundNative n x

@[never_extract, extern "lean_usage_note_found_all"]
def noteFoundAllNative {α : Type u} (x : α) : α := x

/-- Marks an all-at-once read of imported kernel data. -/
@[inline, never_extract]
def noteFoundAll {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteFoundAllNative x

/-- The `noteUsageState` kind of public access to a persistent extension's `EnvExtension` wrapper
(`EnvExtension.getState`, `modifyState`), which hands out every module's entries: every persistent extension
records it. -/
def usageStateWrapper : UInt8 := 1

/-- The `noteUsageState` kind of a public read of a persistent extension's state (`getState`). -/
def usageStatePublic : UInt8 := 2

/-- The `noteUsageState` kind of the extension's exporter reading its state. -/
def usageStateExporter : UInt8 := 4

/-- Not a `noteUsageState` kind: the registration bit that selects a persistent extension for the
all-extension-entries accessor (`ModuleData.entries`), set for an extension whose module arrays need a record of
their own there (`ImportReadPolicy.moduleEntries`). -/
def usageEntriesMember : UInt8 := 8

@[never_extract, extern "lean_usage_note_decl"]
def noteUsageDeclNative {α : Type u} (ext n : @& Name) (x : α) : α := x

/-- Records a declaration-extension lookup, using K1 for the own-digest tables. -/
@[inline, never_extract]
def noteUsageDecl {α : Type u} (ext n : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageDeclNative ext n x

@[never_extract, extern "lean_usage_note_module"]
def noteUsageModuleNative {α : Type u} (ext mod : @& Name) (x : α) : α := x

/-- Records a per-module extension read, keyed by module name, not environment-local index. -/
@[inline, never_extract]
def noteUsageModule {α : Type u} (ext mod : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageModuleNative ext mod x

@[never_extract, extern "lean_usage_note_headers"]
def noteUsageHeadersNative {α : Type u} (modules : @& Array Name) (x : α) : α := x

/-- Records the modules whose ordered header data an imported module-data view exposes. -/
@[inline, never_extract]
def noteUsageHeaders {α : Type u} (modules : @& Array Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageHeadersNative modules x

@[never_extract, extern "lean_usage_note_state"]
def noteUsageStateNative {α : Type u} (extIdx : @& Nat) (ext : @& Name) (kind : UInt8)
    (x : α) : α := x

/-- Records a read of an extension's imported state when the read policy its registration gave it holds `kind`
(`registerPersistentEnvExtension`). -/
@[inline, never_extract]
def noteUsageState {α : Type u} (extIdx : @& Nat) (ext : @& Name) (kind : UInt8) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageStateNative extIdx ext kind x

@[never_extract, extern "lean_usage_note_scope"]
def noteUsageScopeNative {α : Type u} (ext ns : @& Name) (x : α) : α := x

/-- Records a read of one namespace's entries of an extension: a scoped extension's activation, or a query of
one namespace of a `namespaceKeyed` extension. -/
@[inline, never_extract]
def noteUsageScope {α : Type u} (ext ns : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageScopeNative ext ns x

@[never_extract, extern "lean_usage_note_instance"]
def noteUsageInstanceNative {α : Type u} (cls : @& Name) (x : α) : α := x

/-- Records the class whose instances synthesis reads. -/
@[inline, never_extract]
def noteUsageInstance {α : Type u} (cls : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageInstanceNative cls x

@[never_extract, extern "lean_usage_note_instance_global"]
def noteUsageInstanceGlobalNative {α : Type u} (cls : @& Name) (x : α) : α := x

/-- Records a class whose global instances reached code in their order: a caller of `getInstances` or of
`mkGeneratorNode?` received the candidate array, a search outside `SynthInstance.main` made a generator node, or the
candidates were traced. The mark is a name hash in static storage, so that it takes nothing from Lean's heap and keeps
none of its objects: it moves neither a heartbeat nor an address of the compile. -/
@[inline, never_extract]
def noteUsageInstanceGlobal {α : Type u} (cls : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageInstanceGlobalNative cls x

@[never_extract, extern "lean_usage_note_instance_tried"]
def noteUsageInstanceTriedNative {α : Type u} (inst : @& Name) (x : α) : α := x

/-- Records a global instance, by its constant, that instance synthesis tried: the global instances of its class reached
the search in their order. The usage writer maps each to its class. Kept as `noteUsageInstanceGlobal` keeps its marks. -/
@[inline, never_extract]
def noteUsageInstanceTried {α : Type u} (inst : @& Name) (x : α) : α :=
  if Internal.isStage0 () then x else noteUsageInstanceTriedNative inst x

@[never_extract, extern "lean_usage_synth_main_enter"]
def noteSynthMainEnterNative {α : Type u} (ctx : α) : α := ctx

/-- Registers `ctx`, the context of a `SynthInstance.main` search, on this thread until `noteSynthMainExit`: the
search's generator nodes hand their global candidates to `generate` alone (`synthMainHolds`). The registry is a
fixed array in thread-local storage and holds no reference: `ctx` stays alive while its search runs. -/
@[inline, never_extract]
def noteSynthMainEnter {α : Type u} (ctx : α) : α :=
  if Internal.isStage0 () then ctx else noteSynthMainEnterNative ctx

@[never_extract, extern "lean_usage_synth_main_exit"]
def noteSynthMainExitNative {α : Type u} (x : α) : α := x

/-- Ends the innermost `SynthInstance.main` search of this thread (`noteSynthMainEnter`). -/
@[inline, never_extract]
def noteSynthMainExit {α : Type u} (x : α) : α :=
  if Internal.isStage0 () then x else noteSynthMainExitNative x

@[never_extract, extern "lean_usage_synth_main_holds"]
def synthMainHoldsNative {α : Type u} (ctx : @& α) : Bool := false

/-- Whether `ctx` is the context of a `SynthInstance.main` search running on this thread (`noteSynthMainEnter`). -/
@[inline, never_extract]
def synthMainHolds {α : Type u} (ctx : @& α) : Bool :=
  if Internal.isStage0 () then false else synthMainHoldsNative ctx

@[extern "lean_usage_found_names"]
private def foundNamesNative : BaseIO (Array Name) := pure #[]
@[inline] def foundNames : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else foundNamesNative
@[extern "lean_usage_found_all"]
private def foundAllNative : BaseIO Bool := pure false
@[inline] def foundAll : BaseIO Bool :=
  if Internal.isStage0 () then pure false else foundAllNative
@[extern "lean_usage_read_decls"]
private def usageReadDeclsNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadDecls : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadDeclsNative
@[extern "lean_usage_read_modules"]
private def usageReadModulesNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadModules : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadModulesNative
@[extern "lean_usage_read_bookkeeping"]
private def usageReadBookkeepingNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadBookkeeping : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadBookkeepingNative
@[extern "lean_usage_read_states"]
private def usageReadStatesNative : BaseIO (Array Name) := pure #[]
@[inline] def usageReadStates : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageReadStatesNative
@[extern "lean_usage_read_scopes"]
private def usageReadScopesNative : BaseIO (Array (Name × Name)) := pure #[]
@[inline] def usageReadScopes : BaseIO (Array (Name × Name)) :=
  if Internal.isStage0 () then pure #[] else usageReadScopesNative
@[extern "lean_usage_read_instances"]
private def usageReadInstancesNative : BaseIO (Array Name) := pure #[]
@[inline] def usageReadInstances : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageReadInstancesNative
@[extern "lean_usage_instance_global_class"]
private def usageInstanceGlobalClassNative (cls : @& Name) : BaseIO Bool := pure true
/-- Whether `noteUsageInstanceGlobal` marked `cls`, or a class with the same hash. -/
@[inline] def usageInstanceGlobalClass (cls : Name) : BaseIO Bool :=
  if Internal.isStage0 () then pure true else usageInstanceGlobalClassNative cls
@[extern "lean_usage_instance_tried"]
private def usageInstanceTriedNative (inst : @& Name) : BaseIO Bool := pure true
/-- Whether `noteUsageInstanceTried` marked `inst`, or an instance with the same hash. -/
@[inline] def usageInstanceTried (inst : Name) : BaseIO Bool :=
  if Internal.isStage0 () then pure true else usageInstanceTriedNative inst
@[extern "lean_usage_instance_tried_count"]
private def usageInstanceTriedCountNative : BaseIO Nat := pure 0
/-- How many distinct hashes `noteUsageInstanceTried` marked. -/
@[inline] def usageInstanceTriedCount : BaseIO Nat :=
  if Internal.isStage0 () then pure 0 else usageInstanceTriedCountNative
@[extern "lean_usage_instance_order_saturated"]
private def usageInstanceOrderSaturatedNative : BaseIO Bool := pure true
/-- Whether a mark found its static set full and was dropped: the writer then counts every class read as ordered. -/
@[inline] def usageInstanceOrderSaturated : BaseIO Bool :=
  if Internal.isStage0 () then pure true else usageInstanceOrderSaturatedNative
@[extern "lean_usage_read_headers"]
private def usageReadHeadersNative : BaseIO (Array Name) := pure #[]
@[inline] def usageReadHeaders : BaseIO (Array Name) :=
  if Internal.isStage0 () then pure #[] else usageReadHeadersNative

/-- See `recordCompilerCode`. -/
private builtin_initialize compilerCodeRef : IO.Ref Bool ← IO.mkRef false

/--
Records that a compile in this process ran code or read state the module's used names do not cover: passes or
constant folders beyond the built-in ones (`Lean.Compiler.LCNF.PassManager.run`), an implementation of `compileDecls`
other than the compiler's own or reserved-name predicates other than those an environment starts with
(`Lean.runCompileDecls`), a predicate a plugin registers (`Lean.registerReservedNamePredicate`), or instance
resolution inside the compile (`recordIfCompiling`). The module's usage data then makes every
imported module with digests an extra use (`ModuleUsage.writeUsage`). Never cleared. Unlike the other recorders it
does not wait for `enableUsageRecording`: plugins are loaded before `runFrontend` switches recording on.
-/
def recordCompilerCode : BaseIO Unit :=
  compilerCodeRef.set true

/-- Whether `recordCompilerCode` ran in this process. -/
def compilerCodeSeen : BaseIO Bool :=
  compilerCodeRef.get

/-- Whether a plugin's initializers are running (`withPluginLoading`). -/
private builtin_initialize pluginLoadingRef : IO.Ref Bool ← IO.mkRef false

/-- Runs `act`, a plugin's initializers (`Lean.loadPlugin`), marked as such for `pluginLoading`. -/
def withPluginLoading (act : IO α) : IO α := do
  pluginLoadingRef.set true
  try act finally pluginLoadingRef.set false

/-- Whether a plugin's initializers are running: state they set up before an environment exists is part of every
environment created afterwards, unlike that of an imported module's initializers. -/
def pluginLoading : BaseIO Bool :=
  pluginLoadingRef.get

/-- The option `Lean.Compiler.LCNF.main` sets while it compiles. Not a registered option: only `main` sets it,
`PassManager.run` drops it from the options it stores for a postponed compile, and `recordIfCompiling` and
`recordHintsIfCompiling` read it. -/
def inCompileOption : Name := `_inCompile

/-- Records compiler code (`recordCompilerCode`) if `opts` are a compile's (`inCompileOption`). Instance resolution
calls it: it reads the instance table, its priorities and scoped activation, which no used name records. -/
def recordIfCompiling (opts : Options) : BaseIO Unit := do
  if opts.get inCompileOption false then recordCompilerCode

/-- The unification hints that matched inside a compile in this process (`recordHintsIfCompiling`). -/
private builtin_initialize compileHintsRef : IO.Ref NameSet ← IO.mkRef {}

/-- Records `hints`, the unification hints that match a query, if `opts` are a compile's (`inCompileOption`). A hint
from an imported module with digests makes every such module an extra use of the module (`ModuleUsage.writeUsage`):
the hint table is cross-module state no used name records. A toolchain hint is pinned by the Lean githash, and an
instance it resolves is recorded by `recordIfCompiling`. -/
def recordHintsIfCompiling (opts : Options) (hints : Array Name) : BaseIO Unit := do
  if opts.get inCompileOption false then compileHintsRef.modify fun s => hints.foldl (·.insert ·) s

/-- The unification hints recorded by `recordHintsIfCompiling`. -/
def compileHints : BaseIO NameSet :=
  compileHintsRef.get

/-- The constants of a declaration's type and value, with that type and value. -/
structure DeclConsts where
  type : Expr
  value? : Option Expr
  consts : NameSet

/-- Per name, the `DeclConsts` of the last axiom, definition, theorem or opaque given to `addDecl` under that
name, so that `ModuleUsage.refs` does not walk a kept constant's type and value again. -/
private builtin_initialize declConstsRef : IO.Ref (NameMap DeclConsts) ← IO.mkRef {}

/-- `(name, type, value?)` of each constant `decl` adds as given: those of axioms, definitions, theorems and
opaques. `none` for inductive and quotient declarations. -/
private def declConstVals : Declaration → Option (Array (Name × Expr × Option Expr))
  | .axiomDecl v => some #[(v.name, v.type, none)]
  | .defnDecl v => some #[(v.name, v.type, some v.value)]
  | .thmDecl v => some #[(v.name, v.type, some v.value)]
  | .opaqueDecl v => some #[(v.name, v.type, some v.value)]
  | .mutualDefnDecl vs => some (vs.toArray.map fun v => (v.name, v.type, some v.value))
  | _ => none

/-- The constants of `e`, as `Expr.foldConsts` visits them (its `const` names and the structure names of its `proj`
nodes), collected natively (`src/library/usage_digest.cpp`): each name object once, in no particular order. -/
@[extern "lean_usage_expr_consts"]
opaque exprConsts (e : @& Expr) : Array Name

/-- `recordDeclConsts`' record, run uncounted (`recordUncounted`). -/
private def recordDeclConstsCore (decl : Declaration) : BaseIO Unit := do
  let some vals := declConstVals decl | do
    let used := decl.foldExprM (m := Id) (fun s e => (exprConsts e).foldl (·.insert ·) s) ({} : NameSet)
    usedByChecksRef.modify fun acc => used.foldl (·.insert ·) acc
  -- one walk of type and value, so that a subterm they share is visited once
  let recs := vals.map fun (n, type, value?) =>
    let consts := (exprConsts (value?.elim type (.app type ·))).foldl (·.insert ·) ({} : NameSet)
    (n, ({ type, value?, consts } : DeclConsts))
  usedByChecksRef.modify fun acc => recs.foldl (fun acc (_, r) => r.consts.foldl (·.insert ·) acc) acc
  declConstsRef.modify fun m => recs.foldl (fun m (n, r) => m.insert n r) m

/-- When recording is on, records the constants of `decl` as used and, per constant it adds as given, its
`DeclConsts`, computed here from `decl` itself, uncounted (`recordUncounted`). -/
def recordDeclConsts (decl : Declaration) : BaseIO Unit := do
  if (← usageRecordingRef.get) then recordUncounted recordDeclConstsCore decl

/-- The `DeclConsts` recorded so far. -/
def recordedDeclConsts : BaseIO (NameMap DeclConsts) :=
  declConstsRef.get

end Lean
