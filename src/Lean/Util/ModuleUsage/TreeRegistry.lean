/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Environment
public import Lean.Util.ModuleUsage.Basic
import Lean.Util.UsedByChecks
public section

/-!
The indexed extensions of the usage data's index keys (LINUX-2693 Key 2): each extension a reader can read by key
(`Lean.noteTreeKeyed`) registers here how an exported entry is keyed (`ModuleUsage.TreeEntry`), so that the usage
writer can export each module's entries with their keys and digest a reader's selection of them.
-/

namespace Lean.ModuleUsage

set_option genSizeOf false in
set_option genInjectivity false in
/-- The keys of one exported entry of an indexed extension: `TreeEntry` without its digest. -/
structure TreeEntryKeys where
  bucket : UInt64
  path : Array UInt64
  names : Array UInt64
  tree : UInt64 := 0

set_option genSizeOf false in
set_option genInjectivity false in
/-- An indexed extension: its registered name, how its readers' queries select its entries (its kind, which also names
the finer usage key it belongs to, `TreeKind.key`), its tries (`TreeEntry.tree`), and the keys of an exported entry, or
`none` for an entry the index keys leave to another record (a scoped entry, which `extScopes` digests by namespace and
whose activation `readScopes` records). `classReads`: each reader by key also records the classes it looked up
(`Lean.noteUsageInstance`, `readInstances`), the record of the base, so that where its reads by key cannot stand (a
self-check miss, a recorder past its bound, code of the library that can see the keyed state) the usage writer leaves
the extension to those reads rather than reading it whole. `bucketOf`: the trie and bucket `keys` gives an entry,
computed without its key path, so that the usage writer keys only the toolchain's entries in the buckets a reader
queried (it derives them from `keys` unless a registration gives a cheaper function that agrees with it). Like the
types of `ModuleUsage.Basic`, it adds nothing to the global instance table or the simp set. -/
structure IndexedExtension where
  name : Name
  kind : TreeKind
  tries : Array UInt64 := #[0]
  keys : EnvExtensionEntry → Option TreeEntryKeys
  classReads : Bool := false
  bucketOf : EnvExtensionEntry → Option (UInt64 × UInt64) := fun x => (keys x).map fun k => (k.tree, k.bucket)

scoped instance : Inhabited IndexedExtension := ⟨{ name := .anonymous, kind := .strict, keys := fun _ => none }⟩

/-- The registered indexed extensions, in registration order. Private: code a module runs can only add to it. -/
private builtin_initialize indexedExtensionsRef : IO.Ref (Array IndexedExtension) ← IO.mkRef #[]

/-- Registers `e`; called where its extension is registered. Nothing in stage0, which records no usage: an
interpreted stage build never reads the reference. -/
def registerIndexedExtension (e : IndexedExtension) : IO Unit :=
  unless Internal.isStage0 () do indexedExtensionsRef.modify (·.push e)

/-- The registered indexed extensions by name. A name registered twice maps to `none`: the usage writer then exports no
keys for it and reads it whole, so no second registration can describe an extension's entries falsely. -/
def indexedExtensions : BaseIO (Std.HashMap Name (Option IndexedExtension)) := do
  if Internal.isStage0 () then return {}
  return (← indexedExtensionsRef.get).foldl (init := {}) fun m e =>
    m.insert e.name (if m.contains e.name then none else some e)

/-- The builtin simprocs: compiled into the toolchain, so a change to one is a change of toolchain. Closed once the
toolchain's registrations are sealed (`Lean.sealToolchainCode`), before a plugin or an imported module runs its
initializers, so neither can add to it. -/
private builtin_initialize toolchainSimprocsRef : IO.Ref NameSet ← IO.mkRef {}
/-- Whether code outside the toolchain registered a callback that runs where an indexed extension is read by key and
can look at its state (`noteLibraryObserver`). -/
private builtin_initialize libraryObserverRef : IO.Ref Bool ← IO.mkRef false

/-- Registers the builtin simproc `declName` (`Lean.Meta.Simp.registerBuiltinSimprocCore`), unless the toolchain's
registrations are sealed. -/
def registerToolchainSimproc (declName : Name) : IO Unit := do
  if Internal.isStage0 () || (← toolchainSealed) then return
  toolchainSimprocsRef.modify (·.insert declName)

/-- Notes a registration of a callback that can look at the state of an indexed extension where it is read by key (a
grind propagator or solver, `Lean.Meta.Grind.registerBuiltinUpwardPropagator`, `registerSolverExtension`): once the
toolchain's registrations are sealed, it comes from a plugin or a library, and the usage writer reads every keyed
extension whole. -/
def noteLibraryObserver : IO Unit := do
  if (← toolchainSealed) then libraryObserverRef.set true

/-- Whether `declName` is a builtin simproc (`registerToolchainSimproc`). -/
def isToolchainSimproc (declName : Name) : BaseIO Bool :=
  return (← toolchainSimprocsRef.get).contains declName

/-- Whether code outside the toolchain may run where keyed state is read and look at it: it registered such a callback
(`noteLibraryObserver`), or changed a table of builtin callbacks after the seal (`Lean.sealedStateChanged`), for
instance by replacing a builtin simproc's code. -/
def libraryObserver : BaseIO Bool := do
  return (← libraryObserverRef.get) || (← sealedStateChanged)
