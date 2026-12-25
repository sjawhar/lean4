/-
Copyright (c) 2025 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura, Sebastian Ullrich
-/
module

prelude
public import Lean.Environment
import all Lean.Environment  -- for the raw extension readers of the precise readers below

public section

/-! Further environment extension API; the primitives live in `Lean.Environment`. -/

namespace Lean

/-- Simple `PersistentEnvExtension` that implements `exportEntriesFn` using a list of entries. -/
@[expose] def SimplePersistentEnvExtension (α σ : Type) := PersistentEnvExtension α α (List α × σ)

@[specialize] def mkStateFromImportedEntries {α σ : Type} (addEntryFn : σ → α → σ) (initState : σ) (as : Array (Array α)) : σ :=
  as.foldl (fun r es => es.foldl (fun r e => addEntryFn r e) r) initState

structure SimplePersistentEnvExtensionDescr (α σ : Type) where
  name          : Name := by exact decl_name%
  addEntryFn    : σ → α → σ
  addImportedFn : Array (Array α) → σ
  toArrayFn     : List α → Array α := fun es => es.toArray
  exportEntriesFnEx? :
    Option (Environment → σ → List α → OLeanEntries (Array α)) := none
  asyncMode     : EnvExtension.AsyncMode := .mainOnly
  replay?       : Option ((newEntries : List α) → (newState : σ) → σ → List α × σ) := none
  /-- See `EnvExtension.logWrites`. -/
  logWrites     : Bool := false

/--
Returns a function suitable for `SimplePersistentEnvExtensionDescr.replay?` that replays all new
entries onto the state using `addEntryFn`. `p` should filter out entries that have already been
added to the state by a prior replay of the same realizable constant.
-/
def SimplePersistentEnvExtension.replayOfFilter (p : σ → α → Bool)
    (addEntryFn : σ → α → σ) : List α → σ → σ → List α × σ :=
  fun newEntries _ s =>
    let newEntries := newEntries.filter (p s)
    (newEntries, newEntries.foldl (init := s) addEntryFn)

/-- Registers a simple extension; `usagePolicy`, `entryKey?`, `exportStateImports` and `privateEntriesOf?` are as in
`registerPersistentEnvExtensionWithPolicy`, `privateEntriesOf?` taking the state with its local-entry list. The
default exporter reads only the local-entry list, so
`exportStateImports` has an effect only with a custom `exportEntriesFnEx?`, which must prove the
same before setting it to false. Its import callback is a pure function of the entries
(`SimplePersistentEnvExtensionDescr.addImportedFn`), so the extension is pure at import (`ImportReadPolicy.pureImport`)
unless `usagePolicy` says `pureImport := some false`, for a callback that panics or traces on an entry, say. Its
`replay?` is not pure unless `usagePolicy` says so (`ImportReadPolicy.pureReplay`): `replayOfFilter` filters on the
state, which holds the imported entries whenever `addImportedFn` uses them. -/
def registerSimplePersistentEnvExtensionWithPolicy {α σ : Type} [Inhabited σ]
    (descr : SimplePersistentEnvExtensionDescr α σ) (usagePolicy : ImportReadPolicy := {})
    (entryKey? : Option (α → Name) := none) (exportStateImports : Bool := true)
    (mark? : Option ToolchainMark := none)
    (privateEntriesOf? : Option (Environment → List α × σ → Name → Array α) := none) :
    IO (SimplePersistentEnvExtension α σ) :=
  registerPersistentEnvExtensionWithPolicy (mark? := mark?) (privateEntriesOf? := privateEntriesOf?)
      (usagePolicy := { usagePolicy with pureImport := some (usagePolicy.pureImport.getD true) })
      (entryKey? := entryKey?) (exportStateImports := descr.exportEntriesFnEx?.isSome && exportStateImports) {
    name            := descr.name,
    mkInitial       := pure ([], descr.addImportedFn #[]),
    addImportedFn   := fun as => pure ([], descr.addImportedFn as),
    addEntryFn      := fun s e => match s with
      | (entries, s) => (e::entries, descr.addEntryFn s e),
    exportEntriesFnEx env s := match descr.exportEntriesFnEx? with
      | some fn => fn env s.2 s.1.reverse
      | none    => .uniform (descr.toArrayFn s.1.reverse)
    statsFn := fun s => format "number of local entries: " ++ format s.1.length
    asyncMode := descr.asyncMode
    logWrites := descr.logWrites
    replay? := descr.replay?.map fun replay oldState newState _ (entries, s) =>
      let newEntries := takeNewEntries newState.1 oldState.1
      let (newEntries, s) := replay newEntries newState.2 s
      (newEntries ++ entries, s)
  }

/-- `registerSimplePersistentEnvExtensionWithPolicy` with the default read policy. Its signature is upstream's, so that
a caller's term does not change with this fork. -/
def registerSimplePersistentEnvExtension {α σ : Type} [Inhabited σ] (descr : SimplePersistentEnvExtensionDescr α σ) : IO (SimplePersistentEnvExtension α σ) :=
  registerSimplePersistentEnvExtensionWithPolicy descr

/-- Mints this module's toolchain mark (`toolchainMark`), once, while the toolchain initializes. Named, so that the
sealed-data census and `Lean.sealedDataReaders` list it by a stable name (LINUX-2693). -/
private def mintMark : IO (Option ToolchainMark) := mintToolchainMark

/-- This module's toolchain mark (`ToolchainMark`), minted while the toolchain initializes: the entry-array, tag and map
declaration helpers below build every function their relaxed read-policy flags vouch for, so they pass it, and a
workspace's extension registered through them keeps its precision (LINUX-2693). -/
@[builtin_init mintMark] private opaque toolchainMark : Option ToolchainMark

/--
Registers a simple extension whose state is its imported entries in import order, then its own: the helper builds the
push of a new entry and the concatenation of the imported modules' entries itself, so they are the toolchain's code,
as the tag, simp and label helpers' are. A registration through it keeps its relaxed flags in a workspace too (it
passes this module's mark, `ToolchainMark`): the import records nothing, for the concatenation neither throws, prints nor
reads anything else, and what it builds is observable only through the state, whose readers record the module arrays
they read (`stateImports`, `moduleEntries`). A registration that passes its own `addImportedFn`, even this same
concatenation, gets the strict policy, so that its import records a read of its entries (LINUX-2693). Not inlined and
not specialized: its body names this module's toolchain mark (`toolchainMark`), which a copy in other code would name
too.
-/
@[noinline, nospecialize]
def registerEntryArrayExtension {α : Type} (name : Name := by exact decl_name%)
    (asyncMode : EnvExtension.AsyncMode := .mainOnly) (logWrites : Bool := false) :
    IO (SimplePersistentEnvExtension α (Array α)) :=
  registerSimplePersistentEnvExtensionWithPolicy (mark? := toolchainMark) (usagePolicy := { pureImport := some true }) {
    name          := name,
    asyncMode     := asyncMode,
    logWrites     := logWrites,
    addEntryFn    := Array.push,
    addImportedFn := Array.flatten
  }

namespace SimplePersistentEnvExtension

instance {α σ : Type} [Inhabited σ] : Inhabited (SimplePersistentEnvExtension α σ) :=
  inferInstanceAs (Inhabited (PersistentEnvExtension α α (List α × σ)))

/-- Get the list of values used to update the state of the given
`SimplePersistentEnvExtension` in the current file. -/
@[noinline]
def getEntries {α σ : Type} [Inhabited σ] (ext : SimplePersistentEnvExtension α σ)
    (env : Environment) (asyncMode := ext.toEnvExtension.asyncMode) : List α :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name [] else
  (PersistentEnvExtension.getStateRaw (asyncMode := asyncMode) ext env).1

/-- Get the current state of the given `SimplePersistentEnvExtension`. -/
def getState {α σ : Type} [Inhabited σ] (ext : SimplePersistentEnvExtension α σ) (env : Environment)
    (asyncMode := ext.toEnvExtension.asyncMode) (asyncDecl : Name := .anonymous) : σ :=
  (PersistentEnvExtension.getState (asyncMode := asyncMode) (asyncDecl := asyncDecl) ext env).2

/-- `getState` under another name. Despite its name, the read records what
`getState` records. -/
def getStateRaw {α σ : Type} [Inhabited σ] (ext : SimplePersistentEnvExtension α σ)
    (env : Environment) (asyncMode := ext.toEnvExtension.asyncMode)
    (asyncDecl : Name := .anonymous) : σ :=
  ext.getState (asyncMode := asyncMode) (asyncDecl := asyncDecl) env

/-- Set the current state of the given `SimplePersistentEnvExtension`. This change is *not* persisted across files.
It replaces the state, keeping only the local-entry list, so it records no read. -/
@[noinline]
def setState {α σ : Type} (ext : SimplePersistentEnvExtension α σ) (env : Environment) (s : σ) : Environment :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name env else
  PersistentEnvExtension.modifyStateRaw ext env (fun ⟨entries, _⟩ => (entries, s))

/-- Modify the state of the given extension in the given environment by applying the given function. This change is
*not* persisted across files. `f` receives the current state, so this records a read of the extension's imported state
(`PersistentEnvExtension.modifyState`). -/
def modifyState {α σ : Type} (ext : SimplePersistentEnvExtension α σ) (env : Environment) (f : σ → σ) : Environment :=
  PersistentEnvExtension.modifyState ext env (fun ⟨entries, s⟩ => (entries, f s))

end SimplePersistentEnvExtension

/-- Environment extension for tagging declarations.
    Declarations must only be tagged in the module where they were declared. -/
@[expose] def TagDeclarationExtension := SimplePersistentEnvExtension Name NameSet

/-- The registration of `mkTagDeclarationExtension` and `mkTagDeclarationExtensionExportingPrivate`, with the mark that
they pass (`mark?`). It builds every function it registers itself, the exporter included, so the mark's relaxed flags
hold for it; it names no mark itself, so that only the two helpers pass this module's (LINUX-2693). -/
private def mkTagDeclarationExtensionCore (name : Name) (asyncMode : EnvExtension.AsyncMode)
    (logWrites : Bool) (exportPrivate : Bool) (mark? : Option ToolchainMark) : IO TagDeclarationExtension :=
  -- The exporter reads the local entries and the environment's own declarations, never the imported state. Both
  -- exporters' private level is the local-entry list sorted, so a key's entries there are its copies in that list.
  registerSimplePersistentEnvExtensionWithPolicy (mark? := mark?)
      (usagePolicy := { declKeyed := true, stateImports := false, pureReplay := true })
      (entryKey? := some id) (exportStateImports := false)
      (privateEntriesOf? := some fun _ ((entries, _) : List Name × NameSet) k =>
        entries.foldl (init := #[]) fun es e => if e == k then es.push e else es) {
    name          := name,
    logWrites     := logWrites,
    addImportedFn := fun _ => {},
    addEntryFn    := fun s n => s.insert n,
    toArrayFn     := fun es => es.toArray.qsort Name.quickLt
    exportEntriesFnEx? := if exportPrivate then none else some fun env _ entries =>
      let all := entries.toArray.qsort Name.quickLt
      let exported := all.filter ((env.setExporting true).contains (skipRealize := false))
      { exported, server := all, «private» := all }
    asyncMode
    replay?       := some <|
      SimplePersistentEnvExtension.replayOfFilter (!·.contains ·) (·.insert ·)
  }

/--
The tags of declarations that the exported environment does not contain, such as the private
auxiliary declarations of a module's proofs, are written only at the server and private levels, so
that they do not change the module's public `.olean`. The server level keeps them, as it keeps the
declaration ranges of private declarations. A tag that importers read for declarations they cannot
see uses `mkTagDeclarationExtensionExportingPrivate` instead. Not inlined and not specialized: its body names this
module's toolchain mark (`toolchainMark`), which a copy in other code would name too (LINUX-2693).
-/
@[noinline, nospecialize]
def mkTagDeclarationExtension (name : Name := by exact decl_name%)
  (asyncMode : EnvExtension.AsyncMode := .mainOnly)
  (logWrites : Bool := false) : IO TagDeclarationExtension :=
  mkTagDeclarationExtensionCore name asyncMode logWrites (exportPrivate := false) (mark? := toolchainMark)

/--
Like `mkTagDeclarationExtension`, but writes every tag at every `.olean` level, also the tags of
declarations that the exported environment does not contain: for a tag that importers read for such
declarations. Not inlined and not specialized, as `mkTagDeclarationExtension` is.
-/
@[noinline, nospecialize]
def mkTagDeclarationExtensionExportingPrivate (name : Name := by exact decl_name%)
  (asyncMode : EnvExtension.AsyncMode := .mainOnly)
  (logWrites : Bool := false) : IO TagDeclarationExtension :=
  mkTagDeclarationExtensionCore name asyncMode logWrites (exportPrivate := true) (mark? := toolchainMark)

namespace TagDeclarationExtension

instance : Inhabited TagDeclarationExtension :=
  inferInstanceAs (Inhabited (SimplePersistentEnvExtension Name NameSet))

@[noinline]
def tag (ext : TagDeclarationExtension) (env : Environment) (declName : Name) : Environment :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name env else
  if declName.isAnonymous then
    -- This case might happen on partial elaboration; ignore instead of triggering any panics below
    env
  else
    have : Inhabited Environment := ⟨env⟩
    assert! env.getModuleHandleFor? declName |>.isNone -- See comment at `TagDeclarationExtension`
    -- Only the state visible on this branch, as in `MapDeclarationExtension.insert`: a tag added on
    -- the still-running branch of `declName` is missed, which only costs a superfluous log entry.
    if (PersistentEnvExtension.getLocalState (asyncMode := .local) ext env).2.contains declName then
      env
    else
      ext.addEntry (asyncDecl := declName) (log := .decl declName) env declName

@[noinline]
def isTagged (ext : TagDeclarationExtension) (env : Environment) (declName : Name)
    (asyncMode := ext.toEnvExtension.asyncMode) : Bool :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name false else
  match env.getModuleHandleFor? declName with
  | some modIdx =>
    -- usage selector: loaded; class: exact
    noteUsageDecl ext.name declName <|
      (ext.getModuleEntriesRaw env modIdx).binSearchContains declName Name.quickLt
  | none        =>
    -- usage selector: loaded; class: exact
    noteUsageDecl ext.name declName <|
      (PersistentEnvExtension.getLocalState (asyncMode := asyncMode) (asyncDecl := declName) ext env).2.contains declName

end TagDeclarationExtension

/-- Environment extension for mapping declarations to values.
    Declarations must only be inserted into the mapping in the module where they were declared. -/

structure MapDeclarationExtension (α : Type) extends PersistentEnvExtension (Name × α) (Name × α) (NameMap α)
deriving Inhabited

/-- A `MapDeclarationExtension`. Not inlined and not specialized: its body names this module's toolchain mark
(`toolchainMark`), which a copy in other code would name too (LINUX-2693).

Its keyed reader (`PersistentEnvExtension.privateEntriesOf?`) exports a key's one entry alone, which gives that key's
entries of the whole export only for an exporter that maps each entry on its own, as the default one and every one
Lean's tree passes do; so only a registration made while the toolchain initializes (the condition of
`mintToolchainMark`), whose exporter is the toolchain's code, has one. -/
@[noinline, nospecialize]
def mkMapDeclarationExtension (name : Name := by exact decl_name%)
    (asyncMode : EnvExtension.AsyncMode := .async .mainEnv)
    (logWrites : Bool := false)
    (exportEntriesFn : Environment → NameMap α → OLeanEntries (Array (Name × α)) :=
      fun env s =>
        let all := s.toArray.filter (fun (n, _) => env.contains (skipRealize := false) n)
        -- Do not export info for private defs by default
        let exported := all.filter fun (n, _) =>
          (env.setExporting true).contains (skipRealize := false) n
        { exported, server := exported, «private» := all }) :
    IO (MapDeclarationExtension α) := do
  -- `find?` and `contains` binary-search the declaring module's array, so the helper sorts whatever the exporter
  -- returns: an exporter that filters or reorders cannot make a read find another declaration's entry or miss its
  -- own, and every function the policy's relaxed flags vouch for stays the helper's (LINUX-2693).
  let sort (a : Array (Name × α)) := a.qsort fun a b => Name.quickLt a.1 b.1
  let toolchainExporter := (← IO.initializing) && !(← pluginLoading)
  .mk <$> registerPersistentEnvExtensionWithPolicy (mark? := toolchainMark)
      (usagePolicy := { declKeyed := true, stateImports := false, pureImport := some true, pureReplay := true })
      (entryKey? := some Prod.fst)
      (privateEntriesOf? := if !toolchainExporter then none else some fun env (s : NameMap α) k =>
        match s.find? k with
        | none => #[]
        | some v => (sort (exportEntriesFn env (({} : NameMap α).insert k v)).«private»).filter (·.1 == k)) {
    name            := name,
    logWrites       := logWrites,
    mkInitial       := pure {}
    addImportedFn   := fun _ => pure {}
    addEntryFn      := fun s (n, v) => s.insert n v
    exportEntriesFnEx env s :=
      let e := exportEntriesFn env s
      { exported := sort e.exported, server := sort e.server, «private» := sort e.«private» }
    asyncMode
    replay?         := some fun _ newState newConsts s =>
      newConsts.foldl (init := s) fun s c =>
        if let some a := newState.find? c then
          s.insert c a
        else s
  }

namespace MapDeclarationExtension

/--
Adds the entry for `declName`. Entries are write-once: facts derived from an entry, such as cached
type class resolution results, assume it never changes. `allowOverwrite` permits replacing an
existing entry, which invalidates such facts; use it only where that is justified, and say why.
-/
@[noinline]
def insert (ext : MapDeclarationExtension α) (env : Environment) (declName : Name) (val : α)
    (allowOverwrite := false) : Environment :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name env else
  have : Inhabited Environment := ⟨env⟩
  if let some modIdx := env.getModuleHandleFor? declName then -- See comment at `MapDeclarationExtension`
    panic! s!"cannot insert `{declName}` into `{ext.name}`, it is not defined in the current module but in `{modIdx.module}`"
  -- Check only the state visible on this branch: writes often happen here while the branch
  -- elaborating `declName` (e.g. a theorem's proof) still runs, and waiting for it would stall the
  -- write. This still catches every double write whose first write is visible here, in particular
  -- all sequential ones; it misses only a first write made on that still-running branch.
  else if !allowOverwrite &&
      (ext.toPersistentEnvExtension.getLocalState (asyncMode := .local) env).contains declName then
    panic! s!"cannot insert `{declName}` into `{ext.name}`, it is already present; \
      declaration-keyed extension entries are write-once (pass `allowOverwrite := true` if this \
      update is intended)"
  else
    ext.addEntry (asyncDecl := declName) (log := .decl declName) env (declName, val)

@[noinline]
def find? [Inhabited α] (ext : MapDeclarationExtension α) (env : Environment) (declName : Name)
    (asyncMode := ext.toEnvExtension.asyncMode) (level := OLeanLevel.exported) : Option α :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name none else
  match env.getModuleHandleFor? declName with
  | some modIdx =>
    -- usage selector: loaded; class: exact
    match noteUsageDecl ext.name declName <|
        (ext.getModuleEntriesRaw (level := level) env modIdx).binSearch (declName, default) (fun a b => Name.quickLt a.1 b.1) with
    | some e => some e.2
    | none   => none
  | none =>
    -- usage selector: loaded; class: exact
    noteUsageDecl ext.name declName <|
      (ext.toPersistentEnvExtension.getLocalState (asyncMode := asyncMode) (asyncDecl := declName) env).find? declName

@[noinline]
def contains [Inhabited α] (ext : MapDeclarationExtension α) (env : Environment) (declName : Name)
    (asyncMode := ext.toEnvExtension.asyncMode) : Bool :=
  if ext.refused then EnvExtension.refuseDescriptor ext.name false else
  match env.getModuleHandleFor? declName with
  | some modIdx =>
    -- usage selector: loaded; class: exact
    noteUsageDecl ext.name declName <|
      (ext.getModuleEntriesRaw env modIdx).binSearchContains (declName, default) (fun a b => Name.quickLt a.1 b.1)
  | none        =>
    -- usage selector: loaded; class: exact
    noteUsageDecl ext.name declName <|
      (ext.toPersistentEnvExtension.getLocalState (asyncMode := asyncMode) (asyncDecl := declName) env).contains declName

end MapDeclarationExtension

/-! ## Keyed-entries extensions (LINUX-2693, PC-S3-entries) -/

/-- An entry of a keyed-entries extension: the key its registration's function gave the value when a command added it
(`KeyedEntriesExtension.add`), and the value. -/
abbrev KeyedEntry (α : Type) := Name × α

/--
An extension whose imported state is only its entries, each stored with the key its registration's function gave it
when a command added it; a key may hold entries of many modules (machcsl's ECI registries). The only read path is
`findEntries`, which records the `entry` question of the extension and the key (C1 row 4). The fields are private, so
no reader reaches the state (a raw read would bypass the key) or runs the key function: after the adding command only
stored keys are read, by the importer, the contribution writer and Lake (PC-S3-entries).
-/
structure KeyedEntriesExtension (α : Type) where private mk ::
  private ext : PersistentEnvExtension (KeyedEntry α) (KeyedEntry α) (Array (KeyedEntry α))
  private entryKey : α → Name

/-- The value `initialize` needs for its declaration (`Inhabited`), which the registration replaces before any read.
Its descriptor is no registered one, so a recording reader refuses it (`refuseDescriptor`). -/
def KeyedEntriesExtension.placeholder : KeyedEntriesExtension α := ⟨default, fun _ => .anonymous⟩

instance : Inhabited (KeyedEntriesExtension α) := ⟨KeyedEntriesExtension.placeholder⟩

/-- Registers a keyed-entries extension (`KeyedEntriesExtension`), whose `entryKey` gives each value its key when a
command adds it. The helper builds every function the read policy vouches for (an import that builds nothing from the
imported entries, which stay in the raw arrays; the export of the module's own entries in add order; the projection of
the stored key), so it passes this module's mark (`ToolchainMark`) and a workspace registration keeps its precision.
Not inlined and not specialized: its body names this module's toolchain mark (`toolchainMark`), which a copy in other
code would name too. -/
@[noinline, nospecialize]
def registerKeyedEntriesExtension {α : Type} (entryKey : α → Name) (name : Name := by exact decl_name%) :
    IO (KeyedEntriesExtension α) := do
  let ext ← registerPersistentEnvExtensionWithPolicy (mark? := toolchainMark)
    (usagePolicy := { keyedEntries := true, stateImports := false, pureImport := some true })
    (entryKey? := some Prod.fst) {
      name
      mkInitial := pure #[]
      addImportedFn := fun _ => pure #[]
      addEntryFn := fun s e => s.push e
      exportEntriesFnEx := fun _ s => .uniform s }
  return ⟨ext, entryKey⟩

namespace KeyedEntriesExtension

/-- Adds `a` under the key the registration's function gives it, computed here, in the adding command, and stored with
the entry. -/
@[noinline]
def add {α : Type} (ext : KeyedEntriesExtension α) (env : Environment) (a : α) : Environment :=
  if ext.ext.refused then EnvExtension.refuseDescriptor ext.ext.name env else
  ext.ext.addEntry env (ext.entryKey a, a)

/-- The entries stored under `key`, each with the module that added it: every closure module's, in import order and,
within a module, in add order (the array the import built for it), then the module's own, in add order (named
`env.mainModule`). Records the `entry` question of the extension and `key` with field `providers` (C1 row 4,
`noteUsageDeclProviders`), whose answer is those items over the closure: a module with no entry under `key` adds
nothing, and no entry at all answers `absent`; a key need not name a declaration. -/
@[noinline]
def findEntries {α : Type} (ext : KeyedEntriesExtension α) (env : Environment) (key : Name) : Array (Name × α) :=
  if ext.ext.refused then EnvExtension.refuseDescriptor ext.ext.name #[] else
  -- usage selector: loaded; class: exact
  noteUsageDeclProviders ext.ext.name key <| Id.run do
    let mut out := #[]
    for i in env.header.moduleIdxsRaw do
      for (k, a) in ext.ext.getModuleEntriesRaw env i do
        if k == key then out := out.push (i.module, a)
    for (k, a) in ext.ext.getStateRaw env do
      if k == key then out := out.push (env.mainModule, a)
    return out

end KeyedEntriesExtension
